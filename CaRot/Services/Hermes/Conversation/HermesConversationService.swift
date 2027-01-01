import Foundation

struct HermesConversationTiming: Sendable {
    var pollInterval: Duration = .milliseconds(500)
    var turnDeadline: Duration = .seconds(90)
    var submitRetryDelay: Duration = .seconds(1)
}

/// 通常会話の Hermes adapter。本文の正本はサーバーに置き、端末は識別子だけを持つ。
actor HermesConversationService: ReplyGenerating, ConversationMemoryManaging, ModelAvailabilityChecking {
    private let connection: @Sendable () async -> HermesConnection?
    /// その origin で run に付けるモデルと effort（設定「返答モデル」）。nil は Hermes の既定。
    private let runOptions: @Sendable (String) async -> HermesRunOptions?
    private let transport: any HermesTransport
    private let records: any HermesSessionRecordStore
    private let clock: any HermesClock
    private let timing: HermesConversationTiming
    private let makeSessionID: @Sendable () -> String
    private let makeIdempotencyKey: @Sendable () -> UUID
    /// 返事が頼んだ首・表情・カメラを端末で実行する。nil なら動作を頼ませない（persona もそう伝える）。
    private let deviceActions: (@Sendable (HermesDeviceActions) async throws -> HermesDeviceFeedback)?
    private var load: Task<HermesSessionRecord?, Never>?
    private var loaded = false
    private var record: HermesSessionRecord?
    private var save: Task<Void, Never>?
    private var historyGate = HermesHistoryPreparation()
    private var state: ConversationMemoryState = .unprepared
    private var recovery: HermesRunRecovery?
    private var checkingRecovery = false
    /// 401 を受けた接続（接続ごと）。どの要求の 401 でも記録し、明示の確認（recheckAvailability）でその接続を外すまで、その接続では何も送らない。
    /// 接続ごとに覚えるので、キーを替えた後に前のキーへ遅れて届いた 401 が今のキーの拒否を消すことはない。
    private var rejectedConnections: [(connection: HermesConnection, revision: UUID)] = []
    private var cleanup: CleanupRequest?
    private var stoppingRuns: [UInt64: Set<String>] = [:]
    // The durable flag is the union of in-flight POSTs and submissions whose outcome was lost.
    private var pendingSubmissions: Set<ObjectIdentifier> = []
    private var unresolvedSubmission = false
    private var active: HermesReplyOperation?
    private var generation: Task<Void, Never>?
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var starting: UUID?
    private var epoch: UInt64 = 0
    private var originEpoch: UInt64 = 0
    private var tipRevision: UInt64 = 0
    private var subscribers: [UUID: AsyncStream<ConversationMemoryState>.Continuation] = [:]

    init(connection: @escaping @Sendable () async -> HermesConnection?,
         runOptions: @escaping @Sendable (String) async -> HermesRunOptions? = { _ in nil },
         transport: any HermesTransport,
         records: any HermesSessionRecordStore,
         clock: any HermesClock = SystemHermesClock(),
         timing: HermesConversationTiming = HermesConversationTiming(),
         makeSessionID: @escaping @Sendable () -> String = { "catrobot-" + UUID().uuidString.lowercased() },
         makeIdempotencyKey: @escaping @Sendable () -> UUID = { UUID() },
         deviceActions: (@Sendable (HermesDeviceActions) async throws -> HermesDeviceFeedback)? = nil) {
        self.deviceActions = deviceActions
        self.connection = connection
        self.runOptions = runOptions
        self.transport = transport
        self.records = records
        self.clock = clock
        self.timing = timing
        self.makeSessionID = makeSessionID
        self.makeIdempotencyKey = makeIdempotencyKey
    }

    func availability() async -> ModelAvailability {
        guard let current = await connection() else { return .hermesNotConfigured }
        return refusalRevision(for: current) != nil ? .hermesUnauthorized : .available
    }

    /// 拒否されたキーを、利用者が確かめ直したときだけ同じ資格情報で 1 回確かめる（自動では送り直さない）。
    /// 確かな 401 と取り消された確認は拒否のまま。届かなかった確認は拒否の根拠にせず、次のターンの答えに任せる。
    /// 端末の記録・履歴・session は変えない。
    func recheckAvailability() async {
        guard let current = await connection(), let revision = refusalRevision(for: current) else { return }
        do {
            _ = try await client(current).capabilities()
        } catch HermesClientError.unauthorized {
            noteRefusal(of: current)
            return
        } catch {}
        guard !Task.isCancelled, refusalRevision(for: current) == revision else { return }
        rejectedConnections.removeAll { $0.connection == current }
    }

    /// 確定した返事だけを流す。確定前の文字は出さないが、早い動作と写真はどちらの出口でも同じに動く。
    func streamReply(to utterance: String) async throws -> AsyncThrowingStream<String, Error> {
        let turn = try await beginTurn(utterance)
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        continuation.onTermination = stopOnCancel(turn.operation)
        launch(turn, into: HermesReplySink(provisional: nil, confirmed: { text, _ in continuation.yield(text) },
                                           finish: { continuation.finish(throwing: $0) }))
        return stream
    }

    /// 確定前の本文（run の event stream の差分のうち話してよい部分）と、最後に確定した返事を流す。
    func streamReplyDrafts(to utterance: String) async throws -> AsyncThrowingStream<ReplyDraft, Error>? {
        let turn = try await beginTurn(utterance)
        // Each segment is cumulative. A new segment can supersede unread text; the final answer is always last.
        let (stream, continuation) = AsyncThrowingStream<ReplyDraft, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = stopOnCancel(turn.operation)
        launch(turn, into: HermesReplySink(provisional: { continuation.yield(.provisional(segment: $0, text: $1)) },
                                           confirmed: { continuation.yield($1 ? .replacement($0) : .confirmed($0)) },
                                           finish: { continuation.finish(throwing: $0) }))
        return stream
    }

    private func beginTurn(_ utterance: String) async throws -> HermesTurnStart {
        try Task.checkCancellation()
        let requestedEpoch = epoch
        if active?.isCancelled == true {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        try Task.checkCancellation()
        guard requestedEpoch == epoch else { throw ConversationServiceError.cancelled }
        guard starting == nil, active == nil else { throw ConversationServiceError.modelBusy }
        let reservation = UUID()
        starting = reservation
        defer { if starting == reservation { starting = nil } }
        let start = await clock.now()
        guard let current = await connection() else { throw ConversationServiceError.modelUnavailable(.hermesNotConfigured) }
        try ensureNotRefused(current)
        let prompt = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        try ConversationInput.validate(prompt)
        // ターンの初めに 1 回だけ読み、そのターンの再送では変えない（Hermes は body 全体で同じ送信かを判定する）。
        // 読むのはこの接続の origin の選択だけ（別の接続先で選んだモデルを送らない）。
        let options = await runOptions(current.origin)
        guard let selection = await selectRecord(for: current, requestedEpoch: requestedEpoch) else {
            throw ConversationServiceError.cancelled
        }
        let deadline = start.addingTimeInterval(turnLimit)
        try await waitForHistory(in: selection, deadline: deadline)
        guard starting == reservation, let selected = latestSelection(in: selection) else {
            throw ConversationServiceError.cancelled
        }
        try ensureNotRefused(current)
        try checkPreparedHistory(for: selected)
        try Task.checkCancellation()
        let operation = HermesReplyOperation(start: start, client: client(current), connection: current,
                                             selection: selected, options: options)
        active = operation
        return HermesTurnStart(prompt: prompt, operation: operation)
    }

    private nonisolated func stopOnCancel<Element: Sendable>(_ operation: HermesReplyOperation)
        -> @Sendable (AsyncThrowingStream<Element, Error>.Continuation.Termination) -> Void {
        { [weak self] termination in
            if case .cancelled = termination {
                operation.cancel()
                Task { await self?.scheduleStop(for: operation) }
            }
        }
    }

    private func launch(_ turn: HermesTurnStart, into sink: HermesReplySink) {
        generation = Task { await self.generate(turn.prompt, key: self.makeIdempotencyKey(), operation: turn.operation, into: sink) }
    }

    private func generate(_ prompt: String, key: UUID, operation: HermesReplyOperation, into sink: HermesReplySink) async {
        let deadline = operation.start.addingTimeInterval(turnLimit)
        let timer = Task { [weak self, clock] in
            do { try await clock.sleepUntilTurnDeadline(deadline) } catch { return }
            await self?.expire(operation, into: sink)
        }
        let drafts = HermesProvisionalSpeech(emit: sink.provisional, speaksControl: deviceActions != nil)
        let early = HermesEarlyDevice()
        if let deviceActions {
            drafts.onControl { [weak self, weak drafts] actions in
                guard let self, let drafts else { return }
                early.offer(actions, device: { parts in
                    try await self.performDevice(parts, perform: deviceActions, for: operation)
                }, photo: { feedback in
                    // Hermes queues the runs of one session, so the photo is sent while the first run is still finishing.
                    try await self.answerPhoto(feedback, for: operation, drafts: drafts, speculative: true)
                })
            }
        }
        defer {
            timer.cancel()
            if active === operation { releaseActiveTurn() }
        }
        do {
            try await cleanUpRuns(for: operation)
            let persona = operation.isVoice ? HermesConversationInstructions.voiceDevicePersona
                                            : HermesConversationInstructions.devicePersona
            let input = HermesTurnLeg(input: prompt, image: nil, key: key,
                                      instructions: deviceActions == nil ? HermesConversationInstructions.persona : persona)
            let output = try await submitAndAwait(input, for: operation, drafts: drafts, controls: true)
            let reply: HermesConfirmedReply
            if let control = try HermesDeviceActions.parse(output) {
                reply = try await carryOut(control.actions, saying: control.speech, for: operation, drafts: drafts, early: early)
            } else {
                // Streamed directives the confirmed reply does not keep are not continued (what already moved stays).
                drafts.close()
                await early.cancel()
                reply = HermesConfirmedReply(text: output)
            }
            // A photo run the confirmed reply did not use (its directive dropped the look) is stopped, not left running.
            scheduleStop(for: operation)
            guard await withinDeadline(operation) else { throw ConversationServiceError.replyTimedOut }
            guard isCurrent(operation.selection), !operation.isCancelled else { throw ConversationServiceError.cancelled }
            if reply.adoptsEarlyPhoto, let key = operation.speculativePhotoID, var selected = record {
                selected.unadoptedPhotoIDs?.removeAll { $0 == key }
                if selected.unadoptedPhotoIDs?.isEmpty == true { selected.unadoptedPhotoIDs = nil }
                await enqueueSave(selected).value
                guard isCurrent(operation.selection), !operation.isCancelled else { throw ConversationServiceError.cancelled }
            }
            sink.confirmed(reply.speechPrefix, reply.replacesDrafts)
            setState(.ready)
            sink.finish(nil)
        } catch {
            drafts.close()
            await early.cancel()
            scheduleStop(for: operation)
            let onTime = await withinDeadline(operation)
            if !onTime || error as? ConversationServiceError == .replyTimedOut {
                expire(operation, into: sink)
            }
            if let unknown = error as? HermesUnknownRun, !operation.isCancelled, onTime, isCurrent(operation.selection) {
                if !state.blocksConversation {
                    pauseForRecovery(HermesRunRecovery(run: unknown.run, connection: operation.connection, epoch: epoch))
                }
                sink.finish(ConversationMemoryError.unavailable)
                return
            }
            sink.finish(operation.isCancelled ? ConversationServiceError.cancelled : error)
        }
    }

    /// 確定した返事の制御を実行し、読み上げる本文に変える。早く始めた動作は二度動かさない。
    private func carryOut(_ actions: HermesDeviceActions, saying speech: String, for operation: HermesReplyOperation,
                          drafts: HermesProvisionalSpeech, early: HermesEarlyDevice) async throws -> HermesConfirmedReply {
        guard let deviceActions else { throw ConversationServiceError.modelGenerationFailed }
        // A photo answer the confirmed directive does not keep is no longer heard.
        if actions.look != true { drafts.close() }
        // Only the parts the streamed directives did not already run are run now (per part: look, neck, face).
        let done = try await early.finish(keeping: actions)
        let pending = actions.subtracting(done)
        let replacesDrafts = pending.volume != nil && drafts.hasEmitted
        let rest = pending.withoutVolume
        if actions.look == true {
            let answer: String?
            let adoptsEarlyPhoto = rest.look != true
            if adoptsEarlyPhoto {
                if !rest.isEmpty { _ = try await performDevice(rest, perform: deviceActions, for: operation) }
                answer = try await early.answer()
            } else {
                let feedback = try await performDevice(rest, perform: deviceActions, for: operation)
                answer = try await answerPhoto(feedback, for: operation, drafts: drafts)
            }
            guard let answer, try HermesDeviceActions.parse(answer) == nil else { throw ConversationServiceError.modelGenerationFailed }
            return HermesConfirmedReply(text: answer, adoptsEarlyPhoto: adoptsEarlyPhoto, replacesDrafts: replacesDrafts)
        }
        // Only the confirmed first run can change the volume. A camera run or an
        // already-emitted draft may have spoken before we could check the result.
        let allowed = operation.isVoice && !drafts.hasEmitted && done?.look != true
        let apply = allowed && pending.volume != .invalid ? pending : rest
        var feedback: HermesDeviceFeedback?
        if !apply.isEmpty {
            feedback = try await performDevice(apply, perform: deviceActions, for: operation)
        }
        let text = HermesConfirmedReply.speechAfterVolume(speech, request: pending.volume, result: feedback?.volume,
                                                          isVoice: operation.isVoice, allowed: allowed)
        return HermesConfirmedReply(text: text, replacesDrafts: replacesDrafts)
    }

    /// 受理が不明な POST だけ同じ入力とキーで再送し、受理された run の終端を待つ。
    /// keepsReceipt（早く送る写真の続き）は、取り消されても送信中の要求を受領まで続ける。受け付けた run は、その場で stop する。
    private func submitAndAwait(_ leg: HermesTurnLeg, for operation: HermesReplyOperation,
                                drafts: HermesProvisionalSpeech, controls: Bool = false,
                                keepsReceipt: Bool = false) async throws -> String {
        guard isCurrent(operation.selection), !operation.isCancelled else { throw ConversationServiceError.cancelled }
        try ensureNotRefused(operation.connection)
        pendingSubmissions.insert(ObjectIdentifier(operation))
        await updateRecord(for: operation) { record in
            record.hasUncertainSubmission = true
            if isCurrent(operation.selection), operation.speculativePhotoID == leg.key {
                record.unadoptedPhotoIDs = (record.unadoptedPhotoIDs ?? []) + [leg.key]
            }
        }
        var outage = HermesTransportOutage()
        var hadUncertainAttempt = false
        let trace = ReplyTraceContext.current
        let traceTool: ReplyTraceTool? = controls ? nil : .look
        let accepted: HermesRunHandle
        do {
            while true {
                guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
                guard await withinDeadline(operation) else { throw ConversationServiceError.replyTimedOut }
                guard isCurrent(operation.selection), !operation.isCancelled else { throw ConversationServiceError.cancelled }
                // A dismissed photo answer starts no new attempt (a request already on the wire still returns its receipt).
                try Task.checkCancellation()
                try ensureNotRefused(operation)
                if !hadUncertainAttempt {
                    try checkPreparedHistory(for: operation.selection)
                    historyGate.submitting()
                }
                do {
                    if !hadUncertainAttempt { trace?.mark(.hermesPostStarted, tool: traceTool) }
                    accepted = try await createRun(leg, for: operation, keepingReceipt: keepsReceipt)
                    trace?.mark(.hermesRunAccepted, tool: traceTool)
                    break
                } catch let decided as ConversationServiceError {
                    // Decided before the request left (the turn ended or was refused): nothing is uncertain.
                    throw decided
                } catch {
                    if Self.isDefiniteRefusal(error) {
                        if controls, !hadUncertainAttempt { ReplyInputContext.submission?.refused() }
                        if error as? HermesClientError == .unauthorized { noteRefusal(of: operation) }
                        throw Self.present(error)
                    }
                    hadUncertainAttempt = true
                    guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
                    try Task.checkCancellation()
                    if outage.exhausted(after: error, at: await clock.now()) { throw ConversationServiceError.modelUnreachable }
                    try await clock.sleep(for: timing.submitRetryDelay)
                }
            }
        } catch {
            await finishSubmission(for: operation, accepted: nil, uncertain: hadUncertainAttempt)
            throw error
        }
        await finishSubmission(for: operation, accepted: accepted.runID, uncertain: false)
        // Publish the id after the durable save so a late acceptance can still be stopped.
        operation.accept(accepted.runID)
        guard !operation.isCancelled, !Task.isCancelled else {
            // An ended turn or a dismissed photo answer stops the run its receipt names.
            scheduleStop(for: operation)
            throw ConversationServiceError.cancelled
        }
        return try await finalOutput(of: accepted.runID, for: operation, drafts: drafts, controls: controls)
    }

    /// keepingReceipt は、要求を呼び出し元とは別の Task で送る（送り出した後は、呼び出し元の取り消しで要求を切らない）。
    /// 送り出す前に呼び出し元が取り消されたら、何も送らない（gate で、送り出すか取り消すかを 1 回だけ決める）。
    /// gate を開けてから transport に渡すまで、この actor の上で止まらずに進む。
    private func createRun(_ leg: HermesTurnLeg, for operation: HermesReplyOperation,
                           keepingReceipt: Bool) async throws -> HermesRunHandle {
        guard keepingReceipt else { return try await send(leg, for: operation) }
        let gate = HermesSendGate()
        let request = Task {
            guard gate.commit() else { throw ConversationServiceError.cancelled }
            return try await self.send(leg, for: operation)
        }
        return try await withTaskCancellationHandler {
            try await request.value
        } onCancel: {
            gate.close()
        }
    }

    private func send(_ leg: HermesTurnLeg, for operation: HermesReplyOperation) async throws -> HermesRunHandle {
        guard isCurrent(operation.selection), !operation.isCancelled else { throw ConversationServiceError.cancelled }
        try ensureNotRefused(operation)
        return try await operation.client.createRun(input: leg.input, sessionID: operation.sessionID, idempotencyKey: leg.key,
                                                    instructions: leg.instructions, options: operation.options,
                                                    image: leg.image, onSubmit: { ReplyInputContext.submission?.markSent() },
                                                    isolation: self)
    }

    /// run の終端まで poll し、完了した出力を返す。終端を見たら、その run は stop の対象と記録から外す。
    /// 並べて run の event stream を読み、終わりか承認の待ちを知ったら、poll の間隔を待たずに状態を読み直す。
    /// 確定した返事は GET の output だけ。stream の文字の差分は、確定前の本文として drafts に渡すだけ（返事にはしない）。
    /// stream の 401 は、照会の 401 と同じくこの接続の拒否として記録する。stream が使えなければ、今までの poll だけで進む。
    /// 抜けるときは stream を閉じ終えてから返す。
    private func finalOutput(of runID: String, for operation: HermesReplyOperation,
                             drafts: HermesProvisionalSpeech, controls: Bool) async throws -> String {
        let wake = HermesPollWake()
        let leg = drafts.beginLeg(controls: controls)
        let trace = ReplyTraceContext.current
        let watcher = Task {
            guard !Task.isCancelled, !operation.isCancelled, refusalRevision(for: operation.connection) == nil else { return }
            let signal = await operation.client.awaitRunSignal(id: runID, onProgress: { progress in
                guard !operation.isCancelled else { return }
                wake.recordProgress()
                drafts.receive(progress, leg: leg)
            }, onFirstLine: {
                trace?.mark(.hermesFirstEventLine, tool: controls ? nil : .look)
            }, isolation: self)
            if signal == .refused { noteRefusal(of: operation) }
            if signal != .unavailable { wake.fire() }
        }
        let watching = operation.addEventWatcher(watcher)
        let outcome: Result<String, Error>
        do { outcome = .success(try await pollUntilTerminal(runID, for: operation, wake: wake)) }
        catch { outcome = .failure(error) }
        watcher.cancel()
        await watcher.value
        operation.removeEventWatcher(watching)
        try ensureNotRefused(operation)
        return try outcome.get()
    }

    private func pollUntilTerminal(_ runID: String, for operation: HermesReplyOperation,
                                   wake: HermesPollWake) async throws -> String {
        var outage = HermesTransportOutage()
        while await withinDeadline(operation) {
            // 待ちの間に取り消されたら、次の照会を出さない。
            guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
            // The early photo leg is stopped on its own (its directive was dropped) while the turn continues.
            try Task.checkCancellation()
            try ensureNotRefused(operation)
            let result: HermesRunState
            do {
                result = try await operation.client.run(id: runID)
                outage = HermesTransportOutage()
            } catch HermesClientError.runNotFound {
                operation.stopTracking(runID)
                await settle(runID, for: operation)
                throw ConversationServiceError.modelGenerationFailed
            } catch {
                if error as? HermesClientError == .unauthorized { try throwRefusal(of: operation) }
                guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
                try Task.checkCancellation()
                let now = await clock.now()
                if wake.takeProgress() { outage = HermesTransportOutage() }
                if outage.exhausted(after: error, at: now) {
                    // Leave this receipt alone. An unused, parallel photo is still cancelled on exit.
                    operation.stopTracking(runID)
                    throw ConversationServiceError.modelUnreachable
                }
                try await wake.pause(for: timing.pollInterval, clock: clock)
                continue
            }
            if result.status.isTerminal {
                operation.stopTracking(runID)
                await settle(runID, for: operation)
                guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
                guard result.status == .completed,
                      let output = result.output?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty else {
                    throw ConversationServiceError.modelGenerationFailed
                }
                return output
            }
            guard await withinDeadline(operation) else { throw ConversationServiceError.replyTimedOut }
            guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
            if result.status == .unknown {
                operation.stopTracking(runID)
                throw HermesUnknownRun(run: result)
            }
            if result.status.rawValue == "waiting_for_approval" {
                await stop(operation)
                throw ConversationServiceError.modelGenerationFailed
            }
            try await wake.pause(for: timing.pollInterval, clock: clock)
        }
        throw ConversationServiceError.replyTimedOut
    }

    /// 返事が頼んだ動作を、そのターンのうちに 1 回だけ実行する。古いターン・取消・期限切れなら何も動かさない。
    private func performDevice(_ actions: HermesDeviceActions,
                               perform: @escaping @Sendable (HermesDeviceActions) async throws -> HermesDeviceFeedback,
                               for operation: HermesReplyOperation) async throws -> HermesDeviceFeedback {
        guard await withinDeadline(operation) else { throw ConversationServiceError.replyTimedOut }
        guard isCurrent(operation.selection), !operation.isCancelled else { throw ConversationServiceError.cancelled }
        try Task.checkCancellation()
        do {
            return try await operation.performDevice { try await perform(actions) }
        } catch is CancellationError {
            throw ConversationServiceError.cancelled
        } catch {
            return HermesDeviceFeedback(cameraMessage: "今はカメラの画像を取得できません。")
        }
    }

    /// 撮影の結果を同じ session の続きの run で送り、その返事を待つ。続きの key と画像は 1 ターンに 1 回だけ作る。
    private func answerPhoto(_ feedback: HermesDeviceFeedback, for operation: HermesReplyOperation,
                             drafts: HermesProvisionalSpeech, speculative: Bool = false) async throws -> String {
        try Task.checkCancellation()
        let leg = HermesTurnLeg.followUp(with: feedback, key: makeIdempotencyKey())
        if speculative { operation.speculativePhotoID = leg.key }
        return try await submitAndAwait(leg, for: operation, drafts: drafts, keepsReceipt: speculative)
    }

    private func expire(_ operation: HermesReplyOperation, into sink: HermesReplySink) {
        guard active === operation else { return }
        let error: ConversationServiceError = operation.isCancelled ? .cancelled : .replyTimedOut
        operation.cancel()
        sink.finish(error)
        generation?.cancel()
        releaseActiveTurn()
        scheduleStop(for: operation)
    }

    private func releaseActiveTurn() {
        active = nil
        generation = nil
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func finishSubmission(for operation: HermesReplyOperation,
                                  accepted: String?, uncertain: Bool) async {
        guard isCurrent(operation.selection) || accepted != nil else { return }
        await updateRecord(for: operation) {
            if isCurrent(operation.selection) {
                pendingSubmissions.remove(ObjectIdentifier(operation))
                unresolvedSubmission = unresolvedSubmission || uncertain
                $0.hasUncertainSubmission = unresolvedSubmission || !pendingSubmissions.isEmpty
                if let accepted {
                    $0.hasTurns = true
                    if $0.currentRunIDs == nil { $0.currentRunIDs = [] }
                    $0.currentRunIDs?.insert(accepted)
                }
            }
            if let accepted, !$0.unsettledRunIDs.contains(accepted) { $0.unsettledRunIDs.append(accepted) }
        }
    }

    private var turnLimit: TimeInterval { timing.turnDeadline.timeInterval }

    private func withinDeadline(_ operation: HermesReplyOperation) async -> Bool {
        await clock.now().timeIntervalSince(operation.start) < turnLimit
    }

    /// 終端を見ていない run（写真の続きが前の run と重なっていれば両方）に、1 回ずつ stop を送る。
    private func scheduleStop(for operation: HermesReplyOperation) {
        for id in claimStops(for: operation) {
            // A single request with its own budget survives cancellation of the reply worker.
            let request = Task { await self.sendStop(id, for: operation) }
            let budget = operation.client.maximumRequestDuration
            Task {
                let timer = Task {
                    do { try await Task.sleep(for: .seconds(budget)) } catch { return }
                    request.cancel()
                }
                await request.value
                timer.cancel()
            }
        }
    }

    private func stop(_ operation: HermesReplyOperation) async {
        for id in claimStops(for: operation) { await sendStop(id, for: operation) }
    }

    private func claimStops(for operation: HermesReplyOperation) -> [String] {
        operation.claimStops().filter { stoppingRuns[operation.selection.originEpoch, default: []].insert($0).inserted }
    }

    private func sendStop(_ id: String, for operation: HermesReplyOperation) async {
        let lifetime = operation.selection.originEpoch
        defer {
            stoppingRuns[lifetime]?.remove(id)
            if stoppingRuns[lifetime]?.isEmpty == true { stoppingRuns.removeValue(forKey: lifetime) }
        }
        guard originEpoch != lifetime || record?.unsettledRunIDs.contains(id) == true else { return }
        do {
            try ensureNotRefused(operation)
            if try await operation.client.stop(id: id)?.isTerminal == true { await settle(id, for: operation) }
        } catch HermesClientError.runNotFound { await settle(id, for: operation) }
        catch HermesClientError.unauthorized { noteRefusal(of: operation) }
        catch { /* Unknown remains in the record; neither ACK nor a disconnect proves termination. */ }
    }

    private func cleanUpRuns(for operation: HermesReplyOperation) async throws {
        let budget = turnLimit / 4
        let deadline = operation.start.addingTimeInterval(budget)
        let wallDeadline = ContinuousClock.now.advanced(by: .seconds(budget))
        for id in operation.selection.record.unsettledRunIDs {
            guard stoppingRuns[operation.selection.originEpoch]?.contains(id) != true,
                  record?.unsettledRunIDs.contains(id) == true else { continue }
            guard let stopped = try await cleanUpRun(id, for: operation, stop: true,
                                                     deadline: deadline, wallDeadline: wallDeadline) else { return }
            if !stopped {
                guard try await cleanUpRun(id, for: operation, stop: false,
                                           deadline: deadline, wallDeadline: wallDeadline) != nil else { return }
            }
        }
    }

    // nil ends cleanup for this turn. A timed-out request keeps the single slot until it returns.
    private func cleanUpRun(_ id: String, for operation: HermesReplyOperation, stop: Bool,
                            deadline: Date, wallDeadline: ContinuousClock.Instant) async throws -> Bool? {
        let logicalSeconds = deadline.timeIntervalSince(await clock.now())
        let wallSeconds = (wallDeadline - ContinuousClock.now).timeInterval
        let budget = min(logicalSeconds, wallSeconds, operation.client.maximumRequestDuration)
        guard budget > 0, cleanup == nil, !operation.isCancelled, isCurrent(operation.selection) else { return nil }
        try ensureNotRefused(operation.connection)

        return try await withCheckedThrowingContinuation { continuation in
            let token = UUID()
            let expiry = ContinuousClock.now.advanced(by: .seconds(budget))
            let request = Task { [weak self] in
                let result: Result<Bool, Error>
                do {
                    guard try await self?.canStartCleanup(operation) == true else {
                        await self?.finishCleanup(.success(false), id: id, operation: operation)
                        return
                    }
                    let terminal: Bool
                    if stop {
                        terminal = try await operation.client.stop(id: id, timeout: budget)?.isTerminal == true
                    } else {
                        let run = try await operation.client.run(id: id, timeout: budget)
                        // A new conversation on this origin may still own receipts for its predecessor.
                        let bound = operation.selection.record.currentRunIDs?.contains(id) == true
                        if run.status == .unknown, bound || run.sessionID == operation.sessionID {
                            throw HermesUnknownRun(run: run)
                        }
                        terminal = run.status.isTerminal
                    }
                    result = .success(terminal)
                } catch HermesClientError.runNotFound {
                    result = .success(true)
                } catch {
                    result = .failure(error)
                }
                await self?.finishCleanup(result, id: id, operation: operation)
            }
            let timer = Task { [weak self] in
                do { try await Task.sleep(until: expiry, clock: .continuous) } catch { return }
                await self?.expireCleanup(token)
            }
            cleanup = CleanupRequest(token: token, request: request, timer: timer, waiter: continuation)
        }
    }

    private func canStartCleanup(_ operation: HermesReplyOperation) throws -> Bool {
        try Task.checkCancellation()
        guard isCurrent(operation.selection), !operation.isCancelled else { return false }
        try ensureNotRefused(operation.connection)
        return true
    }

    private struct CleanupRequest {
        let token: UUID
        let request: Task<Void, Never>
        let timer: Task<Void, Never>
        var waiter: CheckedContinuation<Bool?, Error>?
    }

    private func expireCleanup(_ token: UUID) {
        guard cleanup?.token == token else { return }
        cleanup?.request.cancel()
        cleanup?.waiter?.resume(returning: nil)
        cleanup?.waiter = nil
    }

    private func finishCleanup(_ result: Result<Bool, Error>, id: String, operation: HermesReplyOperation) async {
        let outcome: Result<Bool?, Error>
        switch result {
        case .success(let terminal):
            if terminal { await settle(id, for: operation) }
            outcome = .success(terminal)
        case .failure(let error) where error as? HermesClientError == .unauthorized:
            noteRefusal(of: operation)
            outcome = .failure(ConversationServiceError.modelUnavailable(.hermesUnauthorized))
        case .failure(let error as ConversationServiceError):
            outcome = .failure(error)
        case .failure(let unknown as HermesUnknownRun):
            outcome = .failure(unknown)
        case .failure:
            outcome = .success(false)
        }
        cleanup?.timer.cancel()
        let waiter = cleanup?.waiter
        cleanup = nil
        waiter?.resume(with: outcome)
    }

    private func refusalRevision(for connection: HermesConnection) -> UUID? {
        rejectedConnections.first { $0.connection == connection }?.revision
    }

    /// An actual 401 refreshes only the refusal for the connection that sent the request.
    private func noteRefusal(of refused: HermesConnection) {
        rejectedConnections.removeAll { $0.connection == refused }
        rejectedConnections.append((refused, UUID()))
    }

    private func ensureNotRefused(_ connection: HermesConnection) throws {
        if refusalRevision(for: connection) != nil {
            throw ConversationServiceError.modelUnavailable(.hermesUnauthorized)
        }
    }

    /// ターンの要求を出す直前と、応答を使う前の確認。ターン自身が受けた 401 を先に見る。
    private func ensureNotRefused(_ operation: HermesReplyOperation) throws {
        try operation.checkRefusal()
        try ensureNotRefused(operation.connection)
    }

    /// ターンの要求が受けた 401。ターンも覚える（手動の確かめ直しが接続の拒否を消しても、このターンはもう何も送らない）。
    private func noteRefusal(of operation: HermesReplyOperation) {
        operation.markRefused()
        noteRefusal(of: operation.connection)
    }

    private func throwRefusal(of operation: HermesReplyOperation) throws -> Never {
        noteRefusal(of: operation)
        throw ConversationServiceError.modelUnavailable(.hermesUnauthorized)
    }

    private func settle(_ id: String, for operation: HermesReplyOperation) async {
        await updateRecord(for: operation) {
            $0.settle(id)
        }
    }

    func reset() async {
        active?.cancel()
        if let active { scheduleStop(for: active) }
        releaseActiveTurn()
        let reservation = UUID()
        starting = reservation
        defer { if starting == reservation { starting = nil } }
        epoch &+= 1
        historyGate.reset()
        // A preparation arriving before the new record exists must wait for it, not read the old conversation.
        let preparation = historyGate.begin(resetting: true)
        defer { historyGate.finish(preparation) }
        let requestedEpoch = epoch
        await loadRecord()
        let current = await connection()
        guard requestedEpoch == epoch else { return }
        let origin = current?.origin ?? record?.origin
        let sameOrigin = record?.origin == origin
        if !sameOrigin { originEpoch &+= 1 }
        let unsettled = sameOrigin ? record?.unsettledRunIDs ?? [] : []
        historyGate.prepared = true
        pendingSubmissions.removeAll()
        unresolvedSubmission = false
        if let origin {
            await enqueueSave(HermesSessionRecord(origin: origin, sessionID: makeSessionID(), unsettledRunIDs: unsettled)).value
        }
        if requestedEpoch == epoch { setState(.ready) }
    }

    func selectChangedConnection() async -> Bool {
        let requestedEpoch = epoch
        guard let record, let current = await connection(), record.origin != current.origin,
              let selected = await selectRecord(for: current, requestedEpoch: requestedEpoch) else { return false }
        return isCurrent(selected)
    }

    func prepareMemory() async throws {
        let requestedEpoch = epoch
        guard let current = await connection() else {
            if requestedEpoch == epoch { setState(.ready) }
            return
        }
        try ensureNotRefused(current)
        guard let selection = await selectRecord(for: current, requestedEpoch: requestedEpoch) else { return }
        try await waitForHistory(in: selection)
        guard isCurrent(selection), !Task.isCancelled else { return }
        if state.blocksConversation { throw ConversationMemoryError.unavailable }
        guard !historyGate.prepared else { return }

        // History rows have no identity shared with run results. Keep this client's submission
        // and adoption on one side of the snapshot.
        let preparation = historyGate.begin()
        defer { historyGate.finish(preparation) }
        while let active, isCurrent(active.selection), isCurrent(selection), !Task.isCancelled {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        // Retry a superseded snapshot once while continuing to hold the preparation gate.
        for attempt in 0...1 {
            guard let selected = latestSelection(in: selection) else { return }
            try Task.checkCancellation()
            if state.blocksConversation { throw ConversationMemoryError.unavailable }
            let snapshot = selected.record
            if snapshot.hasTurns || snapshot.hasUncertainSubmission {
                do {
                    guard let result = try await readHistory(current, selected),
                          isCurrent(selected, tipRevision: result.tipRevision) else {
                        guard isCurrent(selection) else { return }
                        if attempt == 0 { continue }
                        try Task.checkCancellation()
                        try requireHistoryRefresh()
                    }
                    try Task.checkCancellation()
                    if state.blocksConversation { throw ConversationMemoryError.unavailable }
                    historyGate.hasUnsubmittedHistory = true
                } catch is HermesClientError {
                    // An ordinary offline failure keeps the conversation usable.
                    guard isCurrent(selection) else { return }
                    try Task.checkCancellation()
                    if selected.tipRevision != tipRevision, attempt == 0 { continue }
                    if state.blocksConversation { throw ConversationMemoryError.unavailable }
                    if historyGate.needsFreshHistory { try requireHistoryRefresh() }
                }
            }
            historyGate.prepared = true
            setState(.ready)
            return
        }
    }

    func transcript() async throws -> [HermesTranscriptEntry] {
        // The outgoing record remains in memory until the new conversation has been selected.
        guard !historyGate.isResetting else { return [] }
        let requestedEpoch = epoch
        guard let current = await connection() else { throw ConversationServiceError.modelUnavailable(.hermesNotConfigured) }
        try ensureNotRefused(current)
        guard let selected = await selectRecord(for: current, requestedEpoch: requestedEpoch), isCurrent(selected),
              selected.record.hasTurns || selected.record.hasUncertainSubmission else { return [] }
        guard let result = try await readHistory(current, selected, fromTranscript: true),
              isCurrent(selected, tipRevision: result.tipRevision) else { return [] }
        return result.history.transcript(unadoptedPhotoIDs: Set(record?.unadoptedPhotoIDs ?? []))
    }

    /// 前の会話を Hermes から読む（返事の準備と履歴画面で共通の規則）。世代が進んでいたら nil（結果を捨てる）。
    /// - 読めたら記録の session を Hermes の tip にそろえ、会話があれば受付済みとして残す（受付の分からない送信の後でも、失われたら明示できる）。
    /// - 404: 受付済みの session は失われた会話（restoreFailed）。受付の分からない送信だけなら、まだ始まっていない空の会話。
    /// - 401: この接続の拒否として記録する。
    /// それ以外の失敗は呼び出し側が決める（返事の準備は会話を続け、履歴画面は失敗を出す）。
    private func readHistory(_ current: HermesConnection, _ selected: HermesRecordSelection,
                             fromTranscript: Bool = false) async throws -> (history: HermesSessionHistory, tipRevision: UInt64)? {
        let snapshot = selected.record
        guard isCurrent(selected, tipRevision: selected.tipRevision) else { return nil }
        do {
            try ensureNotRefused(current)
            // 起動時は現行の session ID と会話の有無だけが必要。表示用の行は履歴画面で読む。
            let history = try await client(current).history(
                sessionID: snapshot.sessionID, limit: fromTranscript ? HermesSessionHistory.transcriptLimit : 1)
            guard isCurrent(selected, tipRevision: selected.tipRevision), var updated = record else { return nil }
            try Task.checkCancellation()
            if fromTranscript, updated.sessionID != history.sessionID,
               historyGate.invalidateIfNeeded() {
                setState(.unprepared)
            }
            updated.sessionID = history.sessionID
            if !history.messages.isEmpty { updated.hasTurns = true }
            let write = enqueueSave(updated)
            let adoptedTipRevision = tipRevision
            await write.value
            return isCurrent(selected, tipRevision: adoptedTipRevision) ? (history, adoptedTipRevision) : nil
        } catch HermesClientError.sessionNotFound {
            guard isCurrent(selected, tipRevision: selected.tipRevision) else { return nil }
            // A successful prior turn (including one that finished during a retry) makes a 404 a lost session.
            guard snapshot.hasTurns else {
                return (HermesSessionHistory(sessionID: snapshot.sessionID, messages: []), tipRevision)
            }
            setState(.restoreFailed)
            throw ConversationMemoryError.unavailable
        } catch HermesClientError.unauthorized {
            noteRefusal(of: current)
            guard isCurrent(selected, tipRevision: selected.tipRevision) else { return nil }
            throw ConversationServiceError.modelUnavailable(.hermesUnauthorized)
        } catch {
            guard isCurrent(selected, tipRevision: selected.tipRevision) else { return nil }
            throw error
        }
    }

    func memoryState() -> ConversationMemoryState { state }

    func retryMemoryOperation() async throws {
        if let recovery {
            try await checkRecovery(recovery, confirmed: false)
        } else {
            try await refreshMemory()
        }
    }

    func resolveInterruptedRun(_ id: UUID) async throws {
        guard let recovery, recovery.id == id, recovery.execution != nil else { return }
        try await checkRecovery(recovery, confirmed: true)
    }

    private func pauseForRecovery(_ pending: HermesRunRecovery) {
        historyGate.prepared = false
        recovery = pending
        setState(pending.state)
    }

    private func refreshMemory() async throws {
        historyGate.prepared = false
        setState(.unprepared)
        try await prepareMemory()
    }

    private func invalidateConfirmation() {
        recovery?.execution = nil
        setState(.interrupted(resolutionID: nil))
    }

    private func checkRecovery(_ pending: HermesRunRecovery, confirmed: Bool) async throws {
        guard !checkingRecovery else { return }
        checkingRecovery = true
        defer { checkingRecovery = false }
        let current = pending.connection
        let api = client(current)
        let revision = tipRevision
        func validate() async throws {
            let latest = await connection()
            try Task.checkCancellation()
            guard epoch == pending.epoch, recovery?.id == pending.id,
                  record?.unsettledRunIDs.contains(pending.runID) == true else { throw CancellationError() }
            guard latest == current, revision == tipRevision else {
                invalidateConfirmation()
                throw ConversationMemoryError.unavailable
            }
            try ensureNotRefused(current)
        }
        do {
            if !confirmed, await connection() != current {
                guard epoch == pending.epoch, recovery?.id == pending.id else { return }
                try await refreshMemory()
                return
            }
            try await validate()
            var status = try await api.recoveryStatus(id: pending.runID)
            try await validate()
            if confirmed, status?.status == .unknown, status?.sessionID == pending.sessionID,
               let execution = pending.execution, status?.execution == execution {
                // Consume the approval before suspension. Even a lost receipt only prompts a read.
                invalidateConfirmation()
                do {
                    try await api.resolveUnknown(id: pending.runID, execution: execution, isolation: self)
                } catch HermesClientError.unauthorized { throw HermesClientError.unauthorized }
                catch { try Task.checkCancellation() }
                try await validate()
                status = try await api.recoveryStatus(id: pending.runID)
                try await validate()
            }
            if let status, !status.status.isTerminal {
                pauseForRecovery(HermesRunRecovery(run: status, connection: current, epoch: epoch))
                return
            }
            guard var updated = record else { return }
            updated.settle(pending.runID)
            await enqueueSave(updated).value
            guard epoch == pending.epoch, recovery?.id == pending.id else { return }
            try await refreshMemory()
        } catch HermesClientError.unauthorized {
            noteRefusal(of: current)
            if recovery?.id == pending.id {
                invalidateConfirmation()
            }
            throw ConversationServiceError.modelUnavailable(.hermesUnauthorized)
        }
    }

    func memoryUpdates() -> AsyncStream<ConversationMemoryState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ConversationMemoryState>.makeStream()
        subscribers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        return stream
    }
    private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }
    private func setState(_ value: ConversationMemoryState) {
        if recovery?.state != value { recovery = nil }
        state = value
        for continuation in subscribers.values { continuation.yield(value) }
    }

    private func client(_ current: HermesConnection) -> HermesRunClient {
        HermesRunClient(endpoint: current.endpoint, credential: current.credential, transport: transport, clock: clock)
    }
    private func loadRecord() async {
        if load == nil { load = Task { await records.load() } }
        let value = await load?.value
        if !loaded {
            record = value
            unresolvedSubmission = value?.hasUncertainSubmission ?? false
            loaded = true
        }
    }
    private func selectRecord(for current: HermesConnection, requestedEpoch: UInt64) async -> HermesRecordSelection? {
        await loadRecord()
        guard requestedEpoch == epoch, !Task.isCancelled else { return nil }
        if let record, record.origin == current.origin {
            return HermesRecordSelection(record: record, epoch: epoch, originEpoch: originEpoch, tipRevision: tipRevision)
        }
        epoch &+= 1
        originEpoch &+= 1
        historyGate.reset()
        pendingSubmissions.removeAll()
        unresolvedSubmission = false
        if record != nil, let active {
            active.cancel()
            scheduleStop(for: active)
        }
        setState(.unprepared)
        let value = HermesSessionRecord(origin: current.origin, sessionID: makeSessionID())
        let write = enqueueSave(value)
        let selected = HermesRecordSelection(record: value, epoch: epoch, originEpoch: originEpoch, tipRevision: tipRevision)
        await write.value
        return selected
    }

    private func waitForHistory(in selection: HermesRecordSelection, deadline: Date? = nil) async throws {
        while historyGate.isPreparing, isCurrent(selection) {
            try Task.checkCancellation()
            let id = UUID()
            let timer = deadline.map { deadline in
                Task { [weak self, clock] in
                    do { try await clock.sleepUntilTurnDeadline(deadline) } catch { return }
                    await self?.finishHistoryWait(id, throwing: ConversationServiceError.replyTimedOut)
                }
            }
            defer { timer?.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { historyGate.waiters[id] = $0 }
            } onCancel: {
                Task { await self.finishHistoryWait(id, throwing: CancellationError()) }
            }
        }
    }

    private func finishHistoryWait(_ id: UUID, throwing error: Error) {
        historyGate.waiters.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func checkPreparedHistory(for selection: HermesRecordSelection) throws {
        if state.blocksConversation { throw ConversationMemoryError.unavailable }
        guard !historyGate.needsFreshHistory || (historyGate.prepared && tipRevision == selection.tipRevision) else {
            if isCurrent(selection) { try requireHistoryRefresh() }
            throw ConversationMemoryError.unavailable
        }
    }

    private func requireHistoryRefresh() throws -> Never {
        historyGate.requireRefresh()
        if !state.blocksConversation { setState(.refreshFailed) }
        throw ConversationMemoryError.unavailable
    }

    private func latestSelection(in selection: HermesRecordSelection) -> HermesRecordSelection? {
        guard isCurrent(selection), let record else { return nil }
        return HermesRecordSelection(record: record, epoch: epoch, originEpoch: originEpoch, tipRevision: tipRevision)
    }

    // Conversation ownership survives compaction. History also checks the tip revision it read.
    private func isCurrent(_ selected: HermesRecordSelection, tipRevision expectedTip: UInt64? = nil) -> Bool {
        epoch == selected.epoch && record?.origin == selected.record.origin
            && (expectedTip == nil || tipRevision == expectedTip)
    }

    // Run IDs survive a reset on the same origin. An origin replacement starts a new lifetime,
    // including a later return to the same origin.
    private func updateRecord(for operation: HermesReplyOperation, _ change: (inout HermesSessionRecord) -> Void) async {
        guard originEpoch == operation.selection.originEpoch,
              var value = record, value.origin == operation.selection.record.origin else { return }
        change(&value)
        await enqueueSave(value).value
    }

    private func enqueueSave(_ value: HermesSessionRecord) -> Task<Void, Never> {
        if record?.sessionID != value.sessionID { tipRevision &+= 1 }
        record = value
        let previous = save
        let store = records
        let write = Task { await previous?.value; await store.save(value) }
        save = write
        return write
    }
    private static func isDefiniteRefusal(_ error: Error) -> Bool {
        if error as? HermesClientError == .unauthorized { return true }
        if case HermesClientError.httpStatus(let code) = error { return (400..<500).contains(code) || code == 503 }
        return false
    }
    private static func present(_ error: Error) -> ConversationServiceError {
        if error as? HermesClientError == .unauthorized { return .modelUnavailable(.hermesUnauthorized) }
        if case HermesClientError.httpStatus(let code) = error, code == 429 || code == 503 { return .modelUnreachable }
        return .modelGenerationFailed
    }
}
