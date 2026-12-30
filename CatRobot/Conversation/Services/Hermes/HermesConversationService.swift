import Foundation

struct HermesConversationTiming: Sendable {
    var pollInterval: Duration = .milliseconds(500)
    var turnDeadline: Duration = .seconds(90)
    var submitRetryDelay: Duration = .seconds(1)
}

/// 会話履歴の表示用の 1 行。
struct HermesTranscriptEntry: Equatable, Sendable {
    enum Speaker: Sendable { case user, cat }
    let speaker: Speaker
    let text: String
}

/// 通常会話の Hermes adapter。本文の正本はサーバーに置き、端末は識別子と表示用 cache だけを持つ。
actor HermesConversationService: ReplyGenerating, ConversationMemoryManaging, ModelAvailabilityChecking {
    nonisolated let supportsStableReplyPrefix = false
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
    private var prepared = false
    // Track the restored tip through the first submission, including the durable pre-POST save.
    private var hasUnsubmittedHistory = false
    private var needsFreshHistory = false
    private var state: ConversationMemoryState = .unprepared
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
    private var preparingHistory: UUID?
    private var historyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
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
    func prewarm() async {}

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
        guard refusalRevision(for: current) == nil else { throw ConversationServiceError.modelUnavailable(.hermesUnauthorized) }
        let prompt = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, prompt.count <= 4_000 else { throw ConversationServiceError.inputTooLong }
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
        guard refusalRevision(for: current) == nil else { throw ConversationServiceError.modelUnavailable(.hermesUnauthorized) }
        try checkPreparedHistory(for: selected)
        try Task.checkCancellation()
        let operation = HermesReplyOperation(client: client(current), connection: current, selection: selected,
                                             options: options)
        active = operation
        return HermesTurnStart(prompt: prompt, start: start, operation: operation)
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
        generation = Task { await self.generate(turn.prompt, key: self.makeIdempotencyKey(), operation: turn.operation,
                                                 startingAt: turn.start, into: sink) }
    }

    private func generate(_ prompt: String, key: UUID, operation: HermesReplyOperation,
                          startingAt start: Date, into sink: HermesReplySink) async {
        let deadline = start.addingTimeInterval(turnLimit)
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
                    try await self.performDevice(parts, perform: deviceActions, for: operation, startingAt: start)
                }, photo: { feedback in
                    // Hermes queues the runs of one session, so the photo is sent while the first run is still finishing.
                    try await self.answerPhoto(feedback, for: operation, startingAt: start, drafts: drafts, speculative: true)
                })
            }
        }
        defer {
            timer.cancel()
            if active === operation { releaseActiveTurn() }
        }
        do {
            try await cleanUpRuns(for: operation, startingAt: start)
            let persona = operation.isVoice ? HermesConversationInstructions.voiceDevicePersona
                                            : HermesConversationInstructions.devicePersona
            let input = HermesTurnLeg(input: prompt, image: nil, key: key,
                                      instructions: deviceActions == nil ? HermesConversationInstructions.persona : persona)
            var output = try await submitAndAwait(input, for: operation, startingAt: start, drafts: drafts, controls: true)
            var adoptedPhoto = false
            var replacesDrafts = false
            if let control = try HermesDeviceActions.parse(output) {
                guard let deviceActions else { throw ConversationServiceError.modelGenerationFailed }
                // A photo answer the confirmed directive does not keep is no longer heard.
                if control.actions.look != true { drafts.close() }
                // Only the parts the streamed directives did not already run are run now (per part: look, neck, face).
                let done = try await early.finish(keeping: control.actions)
                let pending = control.actions.subtracting(done)
                replacesDrafts = pending.volume != nil && drafts.hasEmitted
                let rest = pending.withoutVolume
                if control.actions.look == true {
                    var feedback: HermesDeviceFeedback?
                    if !rest.isEmpty { feedback = try await performDevice(rest, perform: deviceActions, for: operation, startingAt: start) }
                    if rest.look == true, let feedback {
                        output = try await answerPhoto(feedback, for: operation, startingAt: start, drafts: drafts)
                    } else {
                        guard let answer = try await early.answer() else { throw ConversationServiceError.modelGenerationFailed }
                        output = answer
                        adoptedPhoto = true
                    }
                    guard try HermesDeviceActions.parse(output) == nil else { throw ConversationServiceError.modelGenerationFailed }
                } else {
                    // Only the confirmed first run can change the volume. A camera run or an
                    // already-emitted draft may have spoken before we could check the result.
                    let allowed = operation.isVoice && !drafts.hasEmitted && done?.look != true
                    let apply = allowed && pending.volume != .invalid ? pending : rest
                    var feedback: HermesDeviceFeedback?
                    if !apply.isEmpty {
                        feedback = try await performDevice(apply, perform: deviceActions, for: operation, startingAt: start)
                    }
                    output = Self.speechAfterVolume(control.speech, request: pending.volume, result: feedback?.volume,
                                                    isVoice: operation.isVoice, allowed: allowed)
                }
            } else {
                // Streamed directives the confirmed reply does not keep are not continued (what already moved stays).
                drafts.close()
                await early.cancel()
            }
            // A photo run the confirmed reply did not use (its directive dropped the look) is stopped, not left running.
            scheduleStop(for: operation)
            guard await withinDeadline(start) else { throw ConversationServiceError.replyTimedOut }
            guard isCurrent(operation.selection), operation.claimAdoption() else { throw ConversationServiceError.cancelled }
            if adoptedPhoto, let key = operation.speculativePhotoID, var selected = record {
                selected.unadoptedPhotoIDs?.removeAll { $0 == key }
                if selected.unadoptedPhotoIDs?.isEmpty == true { selected.unadoptedPhotoIDs = nil }
                await enqueueSave(selected).value
                guard isCurrent(operation.selection), operation.claimAdoption() else { throw ConversationServiceError.cancelled }
            }
            sink.confirmed(Self.speechPrefix(output), replacesDrafts)
            setState(.ready)
            sink.finish(nil)
        } catch {
            drafts.close()
            await early.cancel()
            scheduleStop(for: operation)
            let onTime = await withinDeadline(start)
            if !onTime || error as? ConversationServiceError == .replyTimedOut {
                expire(operation, into: sink)
            }
            sink.finish(operation.isCancelled ? ConversationServiceError.cancelled : error)
        }
    }

    /// 受理が不明な POST だけ同じ入力とキーで再送し、受理された run の終端を待つ。
    /// keepsReceipt（早く送る写真の続き）は、取り消されても送信中の要求を受領まで続ける。受け付けた run は、その場で stop する。
    private func submitAndAwait(_ leg: HermesTurnLeg, for operation: HermesReplyOperation, startingAt start: Date,
                                drafts: HermesProvisionalSpeech, controls: Bool = false,
                                keepsReceipt: Bool = false) async throws -> String {
        let connection = operation.connection
        guard isCurrent(operation.selection), !operation.isCancelled else { throw ConversationServiceError.cancelled }
        try ensureNotRefused(connection)
        pendingSubmissions.insert(ObjectIdentifier(operation))
        await updateRecord(for: operation) { record in
            record.hasUncertainSubmission = true
            if isCurrent(operation.selection), operation.speculativePhotoID == leg.key {
                record.unadoptedPhotoIDs = (record.unadoptedPhotoIDs ?? []) + [leg.key]
            }
        }
        var hadUncertainAttempt = false
        let trace = ReplyTraceContext.current
        let traceTool: ReplyTraceTool? = controls ? nil : .look
        let accepted: HermesRunHandle
        do {
            while true {
                guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
                guard await withinDeadline(start) else { throw ConversationServiceError.replyTimedOut }
                guard isCurrent(operation.selection), !operation.isCancelled else { throw ConversationServiceError.cancelled }
                // A dismissed photo answer starts no new attempt (a request already on the wire still returns its receipt).
                try Task.checkCancellation()
                try operation.checkRefusal()
                try ensureNotRefused(connection)
                if !hadUncertainAttempt {
                    try checkPreparedHistory(for: operation.selection)
                    hasUnsubmittedHistory = false
                    needsFreshHistory = false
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
                        if error as? HermesClientError == .unauthorized { noteRefusal(of: operation) }
                        throw Self.present(error)
                    }
                    hadUncertainAttempt = true
                    guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
                    try Task.checkCancellation()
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
        return try await finalOutput(of: accepted.runID, for: operation, startingAt: start, drafts: drafts, controls: controls)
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
        try operation.checkRefusal()
        try ensureNotRefused(operation.connection)
        return try await operation.client.createRun(input: leg.input, sessionID: operation.sessionID, idempotencyKey: leg.key,
                                                    instructions: leg.instructions, options: operation.options,
                                                    image: leg.image, isolation: self)
    }

    /// run の終端まで poll し、完了した出力を返す。終端を見たら、その run は stop の対象と記録から外す。
    /// 並べて run の event stream を読み、終わりか承認の待ちを知ったら、poll の間隔を待たずに状態を読み直す。
    /// 確定した返事は GET の output だけ。stream の文字の差分は、確定前の本文として drafts に渡すだけ（返事にはしない）。
    /// stream の 401 は、照会の 401 と同じくこの接続の拒否として記録する。stream が使えなければ、今までの poll だけで進む。
    /// 抜けるときは stream を閉じ終えてから返す。
    private func finalOutput(of runID: String, for operation: HermesReplyOperation, startingAt start: Date,
                             drafts: HermesProvisionalSpeech, controls: Bool) async throws -> String {
        let wake = HermesPollWake()
        let leg = drafts.beginLeg(controls: controls)
        let trace = ReplyTraceContext.current
        let watcher = Task {
            guard !Task.isCancelled, !operation.isCancelled, refusalRevision(for: operation.connection) == nil else { return }
            let signal = await operation.client.awaitRunSignal(id: runID, onProgress: { progress in
                guard !operation.isCancelled else { return }
                drafts.receive(progress, leg: leg)
            }, onFirstLine: {
                trace?.mark(.hermesFirstEventLine, tool: controls ? nil : .look)
            }, isolation: self)
            if signal == .refused { noteRefusal(of: operation) }
            if signal != .unavailable { wake.fire() }
        }
        let watching = operation.addEventWatcher(watcher)
        let outcome: Result<String, Error>
        do { outcome = .success(try await pollUntilTerminal(runID, for: operation, startingAt: start, wake: wake)) }
        catch { outcome = .failure(error) }
        watcher.cancel()
        await watcher.value
        operation.removeEventWatcher(watching)
        try operation.checkRefusal()
        try ensureNotRefused(operation.connection)
        return try outcome.get()
    }

    private func pollUntilTerminal(_ runID: String, for operation: HermesReplyOperation, startingAt start: Date,
                                   wake: HermesPollWake) async throws -> String {
        let connection = operation.connection
        while await withinDeadline(start) {
            // 待ちの間に取り消されたら、次の照会を出さない。
            guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
            // The early photo leg is stopped on its own (its directive was dropped) while the turn continues.
            try Task.checkCancellation()
            try operation.checkRefusal()
            try ensureNotRefused(connection)
            let result: HermesRunState
            do {
                result = try await operation.client.run(id: runID)
            } catch HermesClientError.runNotFound {
                operation.markTerminal(runID)
                await settle(runID, for: operation)
                throw ConversationServiceError.modelGenerationFailed
            } catch {
                if error as? HermesClientError == .unauthorized { try throwRefusal(of: operation) }
                guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
                try await wake.pause(for: timing.pollInterval, clock: clock)
                continue
            }
            if result.status.isTerminal {
                operation.markTerminal(runID)
                await settle(runID, for: operation)
                guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
                guard result.status == .completed,
                      let output = result.output?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty else {
                    throw ConversationServiceError.modelGenerationFailed
                }
                return output
            }
            guard await withinDeadline(start) else { throw ConversationServiceError.replyTimedOut }
            guard !operation.isCancelled else { throw ConversationServiceError.cancelled }
            if result.status.rawValue == "waiting_for_approval" {
                await stop(operation)
                throw ConversationServiceError.modelGenerationFailed
            }
            try await wake.pause(for: timing.pollInterval, clock: clock)
        }
        throw ConversationServiceError.replyTimedOut
    }

    /// 音量を変えたと確認できるまでは、成功を前提にした返事を読まない。
    private static func speechAfterVolume(_ speech: String, request: VolumeRequest?, result: VolumeResult?,
                                          isVoice: Bool, allowed: Bool) -> String {
        guard let request else { return speech }
        guard isVoice else { return "音量を変えるときは、声で頼んでね。" }
        guard request != .invalid else { return "音量をどう変えるか、もう一度教えてくれる？" }
        guard allowed else { return "音量はそのままだよ。もう一度頼んでくれる？" }
        switch result {
        case .changed: return speech
        case .atLimit: return "もうこれ以上は変えられない音量だよ。"
        case .alreadyNear: return "もうそのくらいの音量だよ。"
        case .unavailable: return "音量リモコンがまだ使えないみたい。"
        case .unconfirmed, nil: return "音量が変わったか確認できなかったよ。"
        }
    }

    /// 返事が頼んだ動作を、そのターンのうちに 1 回だけ実行する。古いターン・取消・期限切れなら何も動かさない。
    private func performDevice(_ actions: HermesDeviceActions,
                               perform: @escaping @Sendable (HermesDeviceActions) async throws -> HermesDeviceFeedback,
                               for operation: HermesReplyOperation, startingAt start: Date) async throws -> HermesDeviceFeedback {
        guard await withinDeadline(start) else { throw ConversationServiceError.replyTimedOut }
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

    private func followUp(with feedback: HermesDeviceFeedback) -> HermesTurnLeg {
        let oversized = (feedback.jpeg?.count ?? 0) > Self.maximumImageBytes
        let message = oversized ? "画像が大きすぎるため送れませんでした。" : (feedback.cameraMessage ?? "画像を取得できませんでした。")
        let key = makeIdempotencyKey()
        return HermesTurnLeg(input: HermesDeviceResult.text(id: key, cameraMessage: message),
                             image: oversized ? nil : feedback.jpeg, key: key, instructions: HermesConversationInstructions.continuation)
    }

    /// 撮影の結果を同じ session の続きの run で送り、その返事を待つ。続きの key と画像は 1 ターンに 1 回だけ作る。
    private func answerPhoto(_ feedback: HermesDeviceFeedback, for operation: HermesReplyOperation, startingAt start: Date,
                             drafts: HermesProvisionalSpeech, speculative: Bool = false) async throws -> String {
        try Task.checkCancellation()
        let leg = followUp(with: feedback)
        if speculative { operation.speculativePhotoID = leg.key }
        return try await submitAndAwait(leg, for: operation, startingAt: start, drafts: drafts, keepsReceipt: speculative)
    }

    /// Hermes の API server は body を 10 MB までしか受けない。base64 で 4/3 倍になる分と本文の余裕を残す。
    private static let maximumImageBytes = 6_000_000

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
                if accepted != nil { $0.hasTurns = true }
            }
            if let accepted, !$0.unsettledRunIDs.contains(accepted) { $0.unsettledRunIDs.append(accepted) }
        }
    }

    private var turnLimit: TimeInterval {
        Double(timing.turnDeadline.components.seconds) + Double(timing.turnDeadline.components.attoseconds) / 1e18
    }

    private func withinDeadline(_ start: Date) async -> Bool {
        await clock.now().timeIntervalSince(start) < turnLimit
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
            try operation.checkRefusal()
            try ensureNotRefused(operation.connection)
            if try await operation.client.stop(id: id)?.isTerminal == true { await settle(id, for: operation) }
        } catch HermesClientError.runNotFound { await settle(id, for: operation) }
        catch HermesClientError.unauthorized { noteRefusal(of: operation) }
        catch { /* Unknown remains in the record; neither ACK nor a disconnect proves termination. */ }
    }

    private func cleanUpRuns(for operation: HermesReplyOperation, startingAt start: Date) async throws {
        let budget = turnLimit / 4
        let deadline = start.addingTimeInterval(budget)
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
        let remaining = wallDeadline - ContinuousClock.now
        let wallSeconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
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
                        terminal = try await operation.client.run(id: id, timeout: budget).status.isTerminal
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
            $0.unsettledRunIDs.removeAll { $0 == id }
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
        hasUnsubmittedHistory = false
        needsFreshHistory = false
        releaseHistoryPreparation()
        let requestedEpoch = epoch
        await loadRecord()
        let current = await connection()
        guard requestedEpoch == epoch else { return }
        let origin = current?.origin ?? record?.origin
        let sameOrigin = record?.origin == origin
        if !sameOrigin { originEpoch &+= 1 }
        let unsettled = sameOrigin ? record?.unsettledRunIDs ?? [] : []
        prepared = true
        pendingSubmissions.removeAll()
        unresolvedSubmission = false
        if let origin {
            await enqueueSave(HermesSessionRecord(origin: origin, sessionID: makeSessionID(), unsettledRunIDs: unsettled)).value
        }
        if requestedEpoch == epoch { setState(.ready) }
    }

    func prepareMemory() async throws {
        let requestedEpoch = epoch
        guard let current = await connection() else {
            if requestedEpoch == epoch { setState(.ready) }
            return
        }
        guard refusalRevision(for: current) == nil else { throw ConversationServiceError.modelUnavailable(.hermesUnauthorized) }
        guard let selection = await selectRecord(for: current, requestedEpoch: requestedEpoch) else { return }
        try await waitForHistory(in: selection)
        guard isCurrent(selection), !Task.isCancelled else { return }
        if case .restoreFailed = state { throw ConversationMemoryError.unavailable }
        guard !prepared else { return }

        // History rows have no identity shared with run results. Keep this client's submission
        // and adoption on one side of the snapshot.
        let preparation = UUID()
        preparingHistory = preparation
        defer { if preparingHistory == preparation { releaseHistoryPreparation() } }
        while let active, isCurrent(active.selection), isCurrent(selection), !Task.isCancelled {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        // Retry a superseded snapshot once while continuing to hold the preparation gate.
        for attempt in 0...1 {
            guard let selected = latestSelection(in: selection) else { return }
            try Task.checkCancellation()
            if case .restoreFailed = state { throw ConversationMemoryError.unavailable }
            let snapshot = selected.record
            if snapshot.hasTurns || snapshot.hasUncertainSubmission {
                do {
                    guard let result = try await readHistory(current, selected),
                          isCurrent(selected, tipRevision: result.tipRevision) else {
                        guard isCurrent(selection) else { return }
                        if attempt == 0 { continue }
                        throw ConversationMemoryError.unavailable
                    }
                    try Task.checkCancellation()
                    if case .restoreFailed = state { throw ConversationMemoryError.unavailable }
                    hasUnsubmittedHistory = true
                } catch is HermesClientError {
                    // An ordinary offline failure keeps the conversation usable.
                    guard isCurrent(selection) else { return }
                    try Task.checkCancellation()
                    if selected.tipRevision != tipRevision, attempt == 0 { continue }
                    if case .restoreFailed = state { throw ConversationMemoryError.unavailable }
                    guard !needsFreshHistory else { throw ConversationMemoryError.unavailable }
                }
            }
            prepared = true
            setState(.ready)
            return
        }
    }

    func transcript() async throws -> [HermesTranscriptEntry] {
        let requestedEpoch = epoch
        guard let current = await connection() else { throw ConversationServiceError.modelUnavailable(.hermesNotConfigured) }
        guard refusalRevision(for: current) == nil else { throw ConversationServiceError.modelUnavailable(.hermesUnauthorized) }
        guard let selected = await selectRecord(for: current, requestedEpoch: requestedEpoch), isCurrent(selected),
              selected.record.hasTurns || selected.record.hasUncertainSubmission else { return [] }
        guard let result = try await readHistory(current, selected, fromTranscript: true),
              isCurrent(selected, tipRevision: result.tipRevision) else { return [] }
        return Self.decodeHistory(result.history, unadoptedPhotoIDs: Set(record?.unadoptedPhotoIDs ?? []))
    }

    /// 前の会話を Hermes から読む（返事の準備と履歴画面で共通の規則）。世代が進んでいたら nil（結果を捨てる）。
    /// - 読めたら記録の session を Hermes の tip にそろえ、会話があれば受付済みとして残す（受付の分からない送信の後でも、失われたら明示できる）。
    /// - 404: 受付済みの session は失われた会話（restoreFailed）。受付の分からない送信だけなら、まだ始まっていない空の会話。
    /// - 401: この接続の拒否として記録する。
    /// それ以外の失敗は呼び出し側が決める（返事の準備はキャッシュを保ち、履歴画面は失敗を出す）。
    private func readHistory(_ current: HermesConnection, _ selected: HermesRecordSelection,
                             fromTranscript: Bool = false) async throws -> (history: HermesSessionHistory, tipRevision: UInt64)? {
        let snapshot = selected.record
        guard isCurrent(selected, tipRevision: selected.tipRevision) else { return nil }
        do {
            try ensureNotRefused(current)
            // 起動時は現行の session ID と会話の有無だけが必要。表示用の行は履歴画面で読む。
            let history = try await client(current).history(
                sessionID: snapshot.sessionID, limit: fromTranscript ? Self.transcriptRows + Self.transcriptContextRows : 1)
            guard isCurrent(selected, tipRevision: selected.tipRevision), var updated = record else { return nil }
            try Task.checkCancellation()
            if fromTranscript, updated.sessionID != history.sessionID,
               preparingHistory != nil || hasUnsubmittedHistory || needsFreshHistory {
                needsFreshHistory = true
                if prepared {
                    prepared = false
                    setState(.unprepared)
                }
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
            setState(.restoreFailed(.unavailable))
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
    func forgetConversation() async throws { throw ConversationMemoryError.unsupported }
    func retryMemoryOperation() async throws { prepared = false; setState(.unprepared); try await prepareMemory() }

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
        hasUnsubmittedHistory = false
        needsFreshHistory = false
        releaseHistoryPreparation()
        pendingSubmissions.removeAll()
        unresolvedSubmission = false
        if record != nil, let active {
            active.cancel()
            scheduleStop(for: active)
        }
        prepared = false
        setState(.unprepared)
        let value = HermesSessionRecord(origin: current.origin, sessionID: makeSessionID())
        let write = enqueueSave(value)
        let selected = HermesRecordSelection(record: value, epoch: epoch, originEpoch: originEpoch, tipRevision: tipRevision)
        await write.value
        return selected
    }

    private func waitForHistory(in selection: HermesRecordSelection, deadline: Date? = nil) async throws {
        while preparingHistory != nil, isCurrent(selection) {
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
                try await withCheckedThrowingContinuation { historyWaiters[id] = $0 }
            } onCancel: {
                Task { await self.finishHistoryWait(id, throwing: CancellationError()) }
            }
        }
    }

    private func finishHistoryWait(_ id: UUID, throwing error: Error) {
        historyWaiters.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func releaseHistoryPreparation() {
        preparingHistory = nil
        let waiters = historyWaiters.values
        historyWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func checkPreparedHistory(for selection: HermesRecordSelection) throws {
        if case .restoreFailed = state { throw ConversationMemoryError.unavailable }
        guard !needsFreshHistory || (prepared && tipRevision == selection.tipRevision) else {
            throw ConversationMemoryError.unavailable
        }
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
    private static func speechPrefix(_ text: String) -> String {
        guard text.count > 2_000 else { return text }
        let prefix = String(text.prefix(2_000))
        guard let end = prefix.lastIndex(where: { "。！？!?\n".contains($0) }) else { return prefix }
        return String(prefix[...end])
    }
    /// 履歴画面に出すのは最新の `transcriptRows` 行。その前の `transcriptContextRows` 行は、境界の状態を知るためだけに読む
    /// （写真の頼み・結果・答えのやり取りは、間に Hermes の tool の行が入っても、ページの境界をまたぐことがある）。
    private static let transcriptRows = 100
    private static let transcriptContextRows = 20

    /// Hermes の履歴を表示の行にする。利用者の発言と猫の最終の返事だけを、届いた文字のまま並べる。
    /// 制御の行は話していないので出さない（首・表情の返事は言葉の部分だけ、look の返事と見た結果の行は出さない）。
    private static func decodeHistory(_ history: HermesSessionHistory, unadoptedPhotoIDs: Set<UUID>) -> [HermesTranscriptEntry] {
        // 読んだ範囲の先頭では、直前の行が分からない（撮影の頼みが前のページにあることもある）。
        enum PhotoExchange { case unknown, ordinary, awaitingResult, awaitingAnswer, discardedAnswer }
        var unconsumed = unadoptedPhotoIDs
        var photo: PhotoExchange = .unknown
        let firstShown = max(0, history.messages.count - transcriptRows)
        var entries: [HermesTranscriptEntry] = []
        for (index, message) in history.messages.enumerated() {
            guard !message.hasToolCalls, message.displayKind != "hidden",
                  let text = message.content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            let entry: HermesTranscriptEntry?
            switch message.role {
            case "user":
                let key = HermesDeviceResult.id(in: text)
                if let key, unconsumed.remove(key) != nil {
                    photo = .discardedAnswer
                    entry = nil
                } else if (photo == .unknown || photo == .awaitingResult), key != nil {
                    photo = .awaitingAnswer
                    entry = nil
                } else {
                    photo = .ordinary
                    entry = HermesTranscriptEntry(speaker: .user, text: text)
                }
            case "assistant":
                let previous = photo
                photo = .ordinary
                if previous == .discardedAnswer { continue }
                do {
                    if let control = try HermesDeviceActions.parse(text) {
                        if previous == .awaitingAnswer {
                            entry = nil  // 写真の答えの位置の制御は、棄却して話していない。
                        } else if control.actions.look == true {
                            photo = .awaitingResult
                            entry = nil
                        } else if previous == .unknown {
                            entry = nil  // 直前が分からない先頭の首・表情は、写真の答えとして棄却したものかもしれない。
                        } else {
                            entry = HermesTranscriptEntry(speaker: .cat, text: control.speech)
                        }
                    } else {
                        entry = HermesTranscriptEntry(speaker: .cat, text: text)
                    }
                } catch {
                    entry = nil
                }
            default: continue
            }
            if index >= firstShown, let entry { entries.append(entry) }
        }
        return entries
    }
}

/// poll の待ちを、run の終わりの知らせで一度だけ早める。知らせが待ちより先（照会の途中）に来ても、次の待ちですぐ返る。
/// 待ちは時計の sleep と知らせの早い方。取消は sleep に伝え、その結果に従う（時計の取消の扱いは今までと同じ）。
private final class HermesPollWake: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var current: HermesFirstResult?

    func fire() {
        let waiting = lock.withLock { () -> HermesFirstResult? in
            defer { current = nil }
            if current == nil { pending = true }
            return current
        }
        if let waiting, !waiting.finish(.success(())) { lock.withLock { pending = true } }
    }

    func pause(for duration: Duration, clock: any HermesClock) async throws {
        let first = HermesFirstResult()
        let woken = lock.withLock { () -> Bool in
            if pending {
                pending = false
                return true
            }
            current = first
            return false
        }
        if woken { return }
        let sleeper = Task {
            do {
                try await clock.sleep(for: duration)
                first.finish(.success(()))
            } catch {
                first.finish(.failure(error))
            }
        }
        defer {
            sleeper.cancel()
            lock.withLock { if current === first { current = nil } }
        }
        try await withTaskCancellationHandler {
            try await first.value()
        } onCancel: {
            sleeper.cancel()
        }
    }
}

/// 最初に届いた結果だけを渡す。待つ側より先に届いた結果も取っておく。
private final class HermesFirstResult: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?

    /// 最初の結果なら true。
    @discardableResult
    func finish(_ outcome: Result<Void, Error>) -> Bool {
        let (accepted, waiting) = lock.withLock { () -> (Bool, CheckedContinuation<Void, Error>?) in
            guard result == nil else { return (false, nil) }
            result = outcome
            defer { waiter = nil }
            return (true, waiter)
        }
        waiting?.resume(with: outcome)
        return accepted
    }

    func value() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let ready = lock.withLock { () -> Result<Void, Error>? in
                if result == nil { waiter = continuation }
                return result
            }
            if let ready { continuation.resume(with: ready) }
        }
    }
}

/// 受け付けたターン（`beginTurn`）。active に置いた operation と、ターンの起点。
private struct HermesTurnStart {
    let prompt: String
    let start: Date
    let operation: HermesReplyOperation
}

/// 1 ターンの返事の出口。provisional は確定前の本文（区切りの番号と累積。nil なら出さない）、confirmed は確定した返事。
private struct HermesReplySink: Sendable {
    let provisional: (@Sendable (Int, String) -> Void)?
    let confirmed: @Sendable (String, Bool) -> Void
    let finish: @Sendable (Error?) -> Void
}

/// 確定前の返事の文字（run の event stream の差分）を、話してよい本文にして出す。制御の行・JSON・その途中は出さない。
/// run（leg）ごと、途中の解説や tool の後ごとに区切りを数え直し、区切りの番号と累積の本文を渡す。
/// 言葉を出すのは一番新しい leg だけ。前の leg（写真の続きと重なった最初の run）は、制御の指示を渡すだけで言葉は出さない。
/// event が欠けた leg と上限を超えた leg は、それ以降の差分を使わない（欠けた後ろを返事の先頭や JSON と取り違えない）。
/// 制御を頼める leg（最初の run）の検証済みの指示は、区切りごとに 1 回 onControl に渡す（同じ部品を二度動かさないのは受け手）。
/// 制御の返事の言葉は、動作のある接続のときだけ出す（look の返事の言葉は出さない）。確定した返事が決まったら close で止める。
private final class HermesProvisionalSpeech: @unchecked Sendable {
    /// 確定前の本文の上限。超えた分は出さない（確定した返事は別に 2,000 文字までの最後の文末で切る）。
    private static let limit = 2_000
    private struct Leg {
        let controls: Bool
        var text = ""
        var offered = false
        var lost = false
        var receivedDelta = false
    }
    private let trace = ReplyTraceContext.current
    private let emit: (@Sendable (Int, String) -> Void)?
    private let speaksControl: Bool
    private let lock = NSLock()
    private var control: (@Sendable (HermesDeviceActions) -> Void)?
    private var legs: [Leg] = []
    private var closed = false
    private var segment = 0
    private var emitted: String?
    private var emittedAny = false
    var hasEmitted: Bool { lock.withLock { emittedAny } }

    init(emit: (@Sendable (Int, String) -> Void)?, speaksControl: Bool) {
        self.emit = emit
        self.speaksControl = speaksControl
    }

    func onControl(_ handler: @escaping @Sendable (HermesDeviceActions) -> Void) {
        lock.withLock { control = handler }
    }

    /// 新しい leg の番号（1 から）。これからはこの leg の言葉だけを出す。
    func beginLeg(controls: Bool) -> Int {
        lock.withLock {
            legs.append(Leg(controls: controls))
            startSegment()
            return legs.count
        }
    }

    /// 確定した返事が決まった後の差分は、言葉にも指示にもしない。
    func close() { lock.withLock { closed = true } }

    func receive(_ progress: HermesRunProgress, leg: Int) {
        let (draft, directive): ((Int, String)?, (@Sendable (HermesDeviceActions) -> Void, HermesDeviceActions)?) = lock.withLock {
            let index = leg - 1
            guard !closed, legs.indices.contains(index), !legs[index].lost else { return (nil, nil) }
            let heard = leg == legs.count
            switch progress {
            case .segmentEnded:
                legs[index].text = ""
                legs[index].offered = false
                if heard { startSegment() }
                return (nil, nil)
            case .discontinuous:
                legs[index].lost = true
                return (nil, nil)
            case .text(let delta):
                if !legs[index].receivedDelta, !delta.isEmpty {
                    legs[index].receivedDelta = true
                    trace?.mark(.hermesFirstDelta, tool: legs[index].controls ? nil : .look)
                }
                // Past the limit the text has a hole, so later pieces are never joined across it.
                guard legs[index].text.count + delta.count <= Self.limit else {
                    legs[index].lost = true
                    return (nil, nil)
                }
                legs[index].text += delta
                let controls = legs[index].controls
                var directive: (@Sendable (HermesDeviceActions) -> Void, HermesDeviceActions)?
                let speech: String
                switch HermesDeviceActions.streamed(legs[index].text) {
                case .ordinary(let ordinary):
                    speech = ordinary
                case .control(let actions, let said):
                    if controls, !legs[index].offered, let control {
                        legs[index].offered = true
                        directive = (control, actions)
                    }
                    // A control in a leg that cannot ask for one (the photo answer) is rejected by the final parse too.
                    guard controls, speaksControl, actions.look != true, actions.volume == nil else { return (nil, directive) }
                    speech = said
                case .undecided, .invalid:
                    return (nil, nil)
                }
                guard heard, emit != nil, speech != emitted, speech.contains(where: ReplySentenceBuffer.isContent) else {
                    return (nil, directive)
                }
                emitted = speech
                emittedAny = true
                return ((segment, speech), directive)
            }
        }
        if let directive { directive.0(directive.1) }
        if let draft { emit?(draft.0, draft.1) }
    }

    private func startSegment() {
        segment += 1
        emitted = nil
    }
}

/// 1 ターンで早く始めた端末の動作。流れてきた検証済みの指示ごとに、まだ動かしていない部品（look・首・表情）だけを動かす。
/// 首・表情は指示された順に予約する。撮影は同じ指示の予約を終えたら開始し、後続の首・表情は撮影と並行できる。
/// 撮影はターンごとに 1 回。送信済みの写真が不要になった場合は、受付が戻った時点でその run を止める。
private final class HermesEarlyDevice: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    /// 動かし始めた部品（部品ごとに、最後に頼んだもの）。
    private var dispatched: HermesDeviceActions?
    /// 首・表情だけの動作（頼んだ順）。
    private var body: [Task<HermesDeviceFeedback, Error>] = []
    private var camera: Task<HermesDeviceFeedback, Error>?
    private var photo: Task<String, Error>?

    func offer(_ actions: HermesDeviceActions,
               device: @escaping @Sendable (HermesDeviceActions) async throws -> HermesDeviceFeedback,
               photo answer: @escaping @Sendable (HermesDeviceFeedback) async throws -> String) {
        lock.withLock {
            let rest = actions.withoutVolume.subtracting(dispatched)
            guard !closed, !rest.isEmpty else { return }
            dispatched = HermesDeviceActions(look: rest.look ?? dispatched?.look, moveHead: rest.moveHead ?? dispatched?.moveHead,
                                             express: rest.express ?? dispatched?.express)
            let motion = HermesDeviceActions(look: nil, moveHead: rest.moveHead, express: rest.express)
            if !motion.isEmpty {
                let previous = body.last
                body.append(Task {
                    _ = await previous?.result
                    return try await device(motion)
                })
            }
            if rest.look == true {
                let sameDirective = motion.isEmpty ? nil : body.last
                let capture = Task {
                    _ = try await sameDirective?.value
                    return try await device(HermesDeviceActions(look: true, moveHead: nil, express: nil))
                }
                camera = capture
                photo = Task { try await answer(try await capture.value) }
            }
        }
    }

    /// もう指示を受けず、動かし始めた部品を返す（無ければ nil）。待つのは首・表情だけ（撮影は photo の返事が待つ）。
    /// 確定した指示が撮影を求めなければ、撮影と続きの run を取り消す。
    func finish(keeping final: HermesDeviceActions) async throws -> HermesDeviceActions? {
        let (done, last, camera, photo) = lock.withLock {
            closed = true
            return (dispatched, body.last, self.camera, self.photo)
        }
        if final.look != true {
            photo?.cancel()
            camera?.cancel()
        }
        _ = try await last?.value
        return done
    }

    /// 早く撮影して送った続きの run の返事（無ければ nil）。
    func answer() async throws -> String? {
        guard let photo = lock.withLock({ self.photo }) else { return nil }
        return try await photo.value
    }

    /// ターンを抜けるとき。動作は取り消して待つ。撮影の続きは取り消すだけ（送信中の POST の受領は捨てない）。
    func cancel() async {
        let (moves, photo) = lock.withLock {
            closed = true
            return (body + (camera.map { [$0] } ?? []), self.photo)
        }
        photo?.cancel()
        for move in moves { move.cancel() }
        for move in moves { _ = await move.result }
    }
}

/// 別の Task で送る要求について、送り出すのと取り消されるののどちらが先かを 1 回だけ決める。
private final class HermesSendGate: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: Bool?

    /// 送り出してよければ true（もう取り消されない）。
    func commit() -> Bool {
        lock.withLock {
            if sent == nil { sent = true }
            return sent == true
        }
    }

    /// まだ送り出していなければ、もう送らない。
    func close() { lock.withLock { if sent == nil { sent = false } } }
}

/// 1 ターンの中の 1 回の run（発話か、端末の結果を渡す続き）。届いたか分からない送信は同じ key と同じ body で送り直す。
private struct HermesTurnLeg {
    let input: String
    let image: Data?
    let key: UUID
    let instructions: String
}

private struct HermesRecordSelection: Sendable {
    let record: HermesSessionRecord
    let epoch: UInt64
    let originEpoch: UInt64
    let tipRevision: UInt64
}

/// onTermination can run off the service actor. Its cancellation, live runs (each stop claimed once), watchers and refusal
/// are lock protected.
/// Adoption has one atomic decision before touching the stream (no stream callback runs under the lock).
private final class HermesReplyOperation: @unchecked Sendable {
    let isVoice = ReplyInputContext.isVoice
    let client: HermesRunClient
    let connection: HermesConnection
    let selection: HermesRecordSelection
    /// そのターンのモデルと effort（ターンの初めに固定）。
    let options: HermesRunOptions?
    private let lock = NSLock()
    private var cancelled = false
    /// 受け付けて、まだ終端も stop も見ていない run。写真の続きは前の run と重なることがある。
    private var liveRuns: [String] = []
    /// Accessed only on the conversation-service actor. A photo's idempotency key also identifies its history row.
    var speculativePhotoID: UUID?
    private var eventWatchers: [UUID: Task<Void, Never>] = [:]
    private var refused = false
    /// 首・表情と撮影は並んで動くことがある。
    private var deviceTasks: [UUID: Task<HermesDeviceFeedback, Error>] = [:]
    init(client: HermesRunClient, connection: HermesConnection, selection: HermesRecordSelection,
         options: HermesRunOptions? = nil) {
        self.client = client
        self.connection = connection
        self.selection = selection
        self.options = options
    }
    var sessionID: String { selection.record.sessionID }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() {
        let (devices, watchers) = lock.withLock {
            cancelled = true
            return (Array(deviceTasks.values), Array(eventWatchers.values))
        }
        for device in devices { device.cancel() }
        for watcher in watchers { watcher.cancel() }
    }

    /// run ごとの event stream の watcher。取り消し済みなら、登録したときに止める。
    func addEventWatcher(_ watcher: Task<Void, Never>) -> UUID {
        let token = UUID()
        let alreadyCancelled = lock.withLock {
            eventWatchers[token] = watcher
            return cancelled
        }
        if alreadyCancelled { watcher.cancel() }
        return token
    }

    func removeEventWatcher(_ token: UUID) { lock.withLock { eventWatchers[token] = nil } }

    // 手動の接続確認で次の会話を再開しても、401 を受けたこのターンは終了し、もう要求を送らない（遅れて届く受領の stop も）。
    func markRefused() { lock.withLock { refused = true } }
    func checkRefusal() throws {
        if lock.withLock({ refused }) { throw ConversationServiceError.modelUnavailable(.hermesUnauthorized) }
    }

    /// 中断をカメラにも届ける。HTTP の送信中は、遅れて返る run ID を受け取って停止できるようにしておく。
    func performDevice(_ action: @escaping @Sendable () async throws -> HermesDeviceFeedback) async throws -> HermesDeviceFeedback {
        let token = UUID()
        let task = try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            let task = Task {
                try Task.checkCancellation()
                return try await action()
            }
            deviceTasks[token] = task
            return task
        }
        defer { lock.withLock { deviceTasks[token] = nil } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// 同じターンの続きの run も受け付ける。前の run がまだ終わっていなくても、どちらも stop の対象に残す。
    func accept(_ id: String) { lock.withLock { if !liveRuns.contains(id) { liveRuns.append(id) } } }
    func markTerminal(_ id: String) { lock.withLock { liveRuns.removeAll { $0 == id } } }
    /// まだ終端も stop も見ていない run を全部（それぞれ 1 回だけ）。
    func claimStops() -> [String] {
        lock.withLock {
            defer { liveRuns.removeAll() }
            return liveRuns
        }
    }
    func claimAdoption() -> Bool { lock.withLock { !cancelled } }
}
