import Foundation
import Observation

struct ConversationOperationOwnership {
    private(set) var activeID: UInt64?
    private var counter: UInt64 = 0

    mutating func begin() -> UInt64 {
        counter &+= 1
        activeID = counter
        return counter
    }

    @discardableResult
    mutating func finish(_ id: UInt64) -> Bool {
        guard activeID == id else { return false }
        activeID = nil
        return true
    }

    mutating func invalidate() {
        activeID = nil
    }
}

@MainActor
@Observable
final class ConversationViewModel {

    private struct DetachedLifecycleTasks: Sendable {
        let preflight: Task<Void, Never>?
        let turn: Task<Void, Never>?
        let capture: Task<Void, Never>?
        let closing: Task<Void, Never>?
    }

    private typealias FailureOrigin = ConversationFailurePlayback.Origin
    private typealias FailureOutcome = ConversationFailurePlayback.Outcome
    private let failurePlayback = ConversationFailurePlayback()

    private let dependencies: ConversationDependencies
    private let replyPlayback: ReplyPlaybackCoordinator
    private let voiceLatency: VoiceTurnLatencyRecorder
    @ObservationIgnored private var playbackMouthSequence = SpeechMouthPoseSequence()
    private(set) var viewState: ConversationViewState = .idle

    @ObservationIgnored private var engagement = EngagementWindow()
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    @ObservationIgnored private var captureCounter: UInt64 = 0
    @ObservationIgnored private var turnCounter: UInt64 = 0
    @ObservationIgnored private var actionIntentCounter: UInt64 = 0
    @ObservationIgnored private var microphonePermissionOwnership = ConversationOperationOwnership()
    @ObservationIgnored private var deferredMicrophonePermissionAwaitID: UInt64?
    @ObservationIgnored private var microphonePermissionCompletionWaiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var preflightOwnership = ConversationOperationOwnership()
    @ObservationIgnored private var transitionOwnership = ConversationOperationOwnership()
    @ObservationIgnored private var failureOwnership = ConversationOperationOwnership()
    @ObservationIgnored private var activeCaptureID: UInt64?
    @ObservationIgnored private var activeTurnID: UInt64?
    @ObservationIgnored private var captureIsClosing = false
    @ObservationIgnored private var closingTailSegments: [String] = []
    @ObservationIgnored private var segmenter = UtteranceSegmenter()
    @ObservationIgnored private var latestCaptureActivityAt: TimeInterval?
    @ObservationIgnored private var wantsListening = false
    @ObservationIgnored private var microphoneWasAllowed = false
    @ObservationIgnored private var isShutdown = false
    @ObservationIgnored private var isShuttingDown = false
    @ObservationIgnored private var preflightTask: Task<Void, Never>?
    @ObservationIgnored private var captureTask: Task<Void, Never>?
    @ObservationIgnored private var segmentationTask: Task<Void, Never>?
    @ObservationIgnored private var closingTask: Task<Void, Never>?
    @ObservationIgnored private var turnTask: Task<Void, Never>?
    @ObservationIgnored private var lifecycleTransitionTask: Task<Void, Never>?
    @ObservationIgnored private var failureCleanupTask: Task<Void, Never>?
    @ObservationIgnored private var audioEventTask: Task<Void, Never>?
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?

    @ObservationIgnored private var memoryEventTask: Task<Void, Never>?
    @ObservationIgnored private var memoryActionInProgress = false
    @ObservationIgnored private var noticeExpiryTask: Task<Void, Never>?
    @ObservationIgnored var onAddressedActivity: @MainActor () -> Void = {}
    @ObservationIgnored var onPhaseChange: @MainActor (ConversationPhase) -> Void = { _ in }
    @ObservationIgnored var onPendingSpeechChange: @MainActor () -> Void = {}
    private static let noticeLifetime: Duration = .seconds(5)

    init(dependencies: ConversationDependencies) {
        self.dependencies = dependencies
        self.replyPlayback = ReplyPlaybackCoordinator(reply: dependencies.reply, speaker: dependencies.speaker, motion: dependencies.replyTurnObserver)
        self.voiceLatency = VoiceTurnLatencyRecorder(latency: dependencies.latency, traceSink: dependencies.replyTraceSink, now: dependencies.now)
        announcePhase(.idle)
    }

    /// The head and the expression follow the phase; look only observes turns.
    private func announcePhase(_ phase: ConversationPhase) {
        dependencies.motion.setConversationPhase(phase)
        dependencies.faceExpressions.setConversationPhase(phase)
    }

    /// Clears what the current turn put on screen and, when a reason is given, stops the head.
    /// Order is fixed: head, then expression, then look. Runs synchronously before any suspension.
    private func resetTurnPresentation(stopping reason: MotionCancellationReason?) {
        if let reason { dependencies.motion.stopAll(reason: reason) }
        dependencies.faceExpressions.reset()
        dependencies.look.reset()
    }

    var hasPendingSpeech: Bool { segmenter.hasActivity || captureIsClosing }

    var isAwaitingMicrophonePermission: Bool {
        microphonePermissionOwnership.activeID != nil
    }

    /// rechecksAvailability は「もう一度確認」の操作だけが true にする（使えなかった会話モデルを開始の中で 1 回確かめ直す）。
    func startConversation(rechecksAvailability: Bool = false) async {
        guard !isShutdown, !isShuttingDown, !memoryActionInProgress,
              !viewState.memoryState.blocksConversation else { return }
        ensureMemoryEventConsumer()
        ensureAudioEventConsumer()

        if let failureCleanupTask {
            guard await awaitTaskKeepingIntent(failureCleanupTask, checkpoint: .waitingForFailureCleanup) else { return }
        }

        if let lifecycleTransitionTask {
            guard await awaitTaskKeepingIntent(lifecycleTransitionTask) else { return }
        }
        guard !isShutdown, !isShuttingDown else { return }

        if let preflightTask {
            await dependencies.lifecycleCheckpoint(.joiningExistingPreflight)
            await preflightTask.value
            return
        }
        switch viewState.phase {
        case .listening, .thinking, .speaking:
            return
        case .idle, .preparing, .paused, .failed:
            break
        }

        viewState.isAwaitingTapToResume = false
        wantsListening = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        transition(to: .preparing)
        let preflightID = preflightOwnership.begin()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.dependencies.lifecycleCheckpoint(.preflightWillStart)
            await self.performVoicePreflight(generation: generation, rechecksAvailability: rechecksAvailability)
            await self.dependencies.lifecycleCheckpoint(.preflightWillFinish)
            if self.preflightOwnership.finish(preflightID) {
                self.preflightTask = nil
            }
        }
        preflightTask = task
        await task.value
    }

    func toggleListening() async {
        switch viewState.phase {
        case .idle, .paused, .failed:
            await startConversation()
        case .preparing, .listening, .thinking, .speaking:
            resetTurnPresentation(stopping: .userStop)
            await pauseConversation(awaitsTapResume: true)
        }
    }

    func retryRecovery() async {
        var rechecksAvailability = false
        if case .failed(.modelUnavailable) = viewState.phase { rechecksAvailability = true }
        viewState.errorMessage = nil
        viewState.recoveries = []
        switch viewState.phase {
        case .failed, .paused, .idle:
            await startConversation(rechecksAvailability: rechecksAvailability)
        default:
            break
        }
    }

    func clearCaptionForStandby() {
        viewState.caption = ""
    }

    func showTypedInput() {
        viewState.showsTypedInput = true
    }

    func hideTypedInput() {
        viewState.showsTypedInput = false
    }

    @ObservationIgnored private var editRevision = 0
    func updateTypedText(_ text: String) {
        editRevision &+= 1
        viewState.typedText = text
    }

    func submitTypedText(_ text: String) async {
        let submitted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !submitted.isEmpty,
              !isShutdown,
              !isShuttingDown,
              !memoryActionInProgress,
              viewState.allowsTypedSubmission else { return }

        if viewState.isSpeakingFailureGuidance, let failureCleanupTask {
            // 失敗の案内を読み上げている間の文字入力は、受理した時点で置き換えが確定する。
            // 最初の await より前に、古い所有者の無効化とこの要求の意図の採取を同時に済ませる。
            // awaitTaskKeepingIntent は使わない（呼び出し時に新しい意図を採るため、stop 中に来た一時停止などを追い越してしまう）。
            actionIntentCounter &+= 1
            let intent = actionIntentCounter
            lifecycleGeneration &+= 1
            let generation = lifecycleGeneration
            activeTurnID = nil
            failurePlayback.cancelSpeech()
            await dependencies.speaker.stop()
            guard actionIntentCounter == intent else { return }
            await failureCleanupTask.value
            await Task.yield()
            guard actionIntentCounter == intent, lifecycleGeneration == generation else { return }
            if let lifecycleTransitionTask {
                await lifecycleTransitionTask.value
                await Task.yield()
                guard actionIntentCounter == intent, lifecycleGeneration == generation else { return }
            }
            // 受理済みの置き換えは phase（.speaking のまま）を見ない。
            guard !isShutdown, !isShuttingDown, !memoryActionInProgress, !viewState.isSleeping,
                  !viewState.memoryState.blocksConversation else { return }
        } else {
            if let failureCleanupTask {
                guard await awaitTaskKeepingIntent(failureCleanupTask),
                      !isShutdown,
                      !isShuttingDown else { return }
            }

            if let lifecycleTransitionTask {
                guard await awaitTaskKeepingIntent(lifecycleTransitionTask),
                      !isShutdown,
                      !isShuttingDown else { return }
            }

            guard viewState.allowsTypedSubmission, !memoryActionInProgress else { return }
        }
        onAddressedActivity()
        ensureMemoryEventConsumer()

        voiceLatency.cancel(reason: .typedReplacement)
        ensureAudioEventConsumer()
        let shouldResumeVoice = wantsListening
            && microphoneWasAllowed
            && activeCaptureID != nil
        // 音声の会話中（聞き取り・確認待ちなど）に来た文字入力は、音声側が有効化した audio session を引き継ぐ。
        // 失敗の操作はこれを「有効化を試みた」と扱い、案内の準備を省いて 1 回だけ解除する。
        let inheritsAudioSession = wantsListening && microphoneWasAllowed
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        wantsListening = false
        engagement.clear()
        turnCounter &+= 1
        let turnID = turnCounter
        activeTurnID = turnID
        transition(to: .preparing)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performTypedTurn(
                text,
                shouldResumeVoice: shouldResumeVoice,
                inheritsAudioSession: inheritsAudioSession,
                generation: generation,
                turnID: turnID
            )
        }
        turnTask = task
        await task.value
        if activeTurnID == turnID {
            activeTurnID = nil
            turnTask = nil
        }
    }

    func sceneBecameInactive() async {
        await pauseConversation()
    }

    func deferMicrophonePermissionCompletion() {
        guard let activeID = microphonePermissionOwnership.activeID else { return }
        deferredMicrophonePermissionAwaitID = activeID
    }

    func releaseMicrophonePermissionCompletion() {
        deferredMicrophonePermissionAwaitID = nil
        let waiter = microphonePermissionCompletionWaiter
        microphonePermissionCompletionWaiter = nil
        waiter?.resume()
    }

    func invalidateForSceneInactivity() {
        viewState.isAwaitingTapToResume = false
        resetTurnPresentation(stopping: nil)
        actionIntentCounter &+= 1
        lifecycleGeneration &+= 1
        wantsListening = false
        voiceLatency.cancel(reason: .lifecycle)
        microphonePermissionOwnership.invalidate()
        releaseMicrophonePermissionCompletion()
    }

    func handleAudioSessionEvent(_ event: AudioSessionEvent) async {
        switch event {
        case .interruptionBegan, .routeChanged:
            resetTurnPresentation(stopping: .playbackFailed)
            await pauseConversation(awaitsTapResume: true)
        case .interruptionEnded:
            // システムから再開を勧められても、聞き取りの再開は猫のタップを待つ。
            break
        case .outputVolumeChanged:
            guard !isShutdown, !isShuttingDown, !Task.isCancelled else { return }
            let volume = await dependencies.audioSession.outputVolume
            guard !isShutdown, !isShuttingDown, !Task.isCancelled else { return }
            let isMuted = volume == 0
            if viewState.isAudioOutputMuted != isMuted {
                viewState.isAudioOutputMuted = isMuted
            }
        }
    }

    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        guard !isShutdown else { return }
        isShuttingDown = true
        viewState.isAwaitingTapToResume = false
        resetTurnPresentation(stopping: nil)
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performShutdown()
        }
        shutdownTask = task
        await task.value
    }

    private func performShutdown() async {
        dependencies.motion.setControlMode(.background)
        noticeExpiryTask?.cancel()
        noticeExpiryTask = nil
        voiceLatency.cancel(reason: .shutdown)
        await pauseConversation(force: true)

        let eventTask = audioEventTask
        audioEventTask = nil
        eventTask?.cancel()
        await eventTask?.value
        let memoryEvents = memoryEventTask
        memoryEventTask = nil
        memoryEvents?.cancel()
        await memoryEvents?.value
        await dependencies.serviceTeardown()
        isShutdown = true
        isShuttingDown = false
    }

    func flushSegmentation(at timestamp: TimeInterval) async {
        if let closingTask {
            await closingTask.value
            return
        }
        guard let captureID = activeCaptureID,
              !captureIsClosing else {
            return
        }
        guard let utterance = segmenter.utteranceIfReady(at: timestamp) else {
            synchronizeCaptureTimingWithSegmenter()
            return
        }
        beginClosingCapture(
            utterance: utterance,
            generation: lifecycleGeneration,
            captureID: captureID,
            boundaryAt: timestamp
        )
        await closingTask?.value
    }

    private func ensureMemoryEventConsumer() {
        guard memoryEventTask == nil, !isShutdown else { return }
        let manager = dependencies.memory
        memoryEventTask = Task { @MainActor [weak self] in
            for await state in await manager.memoryUpdates() {
                guard !Task.isCancelled else { return }
                guard let self else { return }
                self.viewState.memoryState = state
            }
        }
    }

    /// 古い会話の復旧待ちが startConversation を止める前に、接続先と画面の状態をそろえる。
    func applyConnectionChange() async {
        guard await dependencies.memory.selectChangedConnection() else { return }
        clearNotice()
        viewState.caption = ""
        viewState.provisionalTranscript = ""
        viewState.memoryState = await dependencies.memory.memoryState()
    }

    /// 会話を新しく始め直す（Hermes では新しい session に替わる）。進行中のターンは取り消すが、
    /// 前の会話を Hermes から消したり、前の run を止めたと扱ったりはしない。
    func startNewConversation() async {
        guard !memoryActionInProgress, !isShutdown, !isShuttingDown else { return }
        memoryActionInProgress = true
        defer { memoryActionInProgress = false }
        resetTurnPresentation(stopping: .newConversation)
        clearNotice()
        await pauseConversation(force: true)
        await dependencies.reply.reset()
        viewState.caption = ""
        viewState.provisionalTranscript = ""
        showNotice("新しい会話を始めました")
        viewState.memoryState = await dependencies.memory.memoryState()
        transition(to: .paused)
    }

    /// 通知は数秒で消す。次に話しかけた時点（transition で thinking に入る）でも消す。
    private func showNotice(_ text: String) {
        noticeExpiryTask?.cancel()
        viewState.memoryNotice = text
        let delay = dependencies.noticeDelay
        noticeExpiryTask = Task { @MainActor [weak self] in
            await delay(Self.noticeLifetime)
            guard !Task.isCancelled, let self, self.viewState.memoryNotice == text else { return }
            self.viewState.memoryNotice = nil
            self.noticeExpiryTask = nil
        }
    }

    private func clearNotice() {
        noticeExpiryTask?.cancel()
        noticeExpiryTask = nil
        viewState.memoryNotice = nil
    }

    func retryMemoryOperation(confirming id: UUID? = nil) async {
        guard !memoryActionInProgress, !isShutdown, !isShuttingDown else { return }
        memoryActionInProgress = true
        defer { memoryActionInProgress = false }
        if let failureCleanupTask { await failureCleanupTask.value }
        guard !Task.isCancelled, !isShutdown, !isShuttingDown else { return }
        let wasBlocked = viewState.memoryState.blocksConversation
        do {
            if let id {
                guard !viewState.isSleeping, viewState.memoryState == .interrupted(resolutionID: id) else { return }
                try await dependencies.memory.resolveInterruptedRun(id)
            } else {
                if case .interrupted = viewState.memoryState,
                   await dependencies.modelAvailability.availability() == .hermesUnauthorized {
                    await dependencies.modelAvailability.recheckAvailability()
                    try Task.checkCancellation()
                }
                try await dependencies.memory.retryMemoryOperation()
            }
        } catch is CancellationError { return }
        catch ConversationServiceError.modelUnavailable(.hermesUnauthorized) {
            showNotice("Hermesの設定で接続先とAPIキーを確認してください")
        } catch {
            if await dependencies.memory.memoryState() != .restoreFailed {
                showNotice("状態を確認できませんでした。接続を確認して再試行してください")
            }
        }
        viewState.memoryState = await dependencies.memory.memoryState()
        if wasBlocked && viewState.memoryState == .ready && viewState.phase == .paused {
            viewState.isAwaitingTapToResume = true
        }
    }

    private func ensureAudioEventConsumer() {
        guard audioEventTask == nil, !isShutdown else { return }
        let events = dependencies.audioSession.events
        audioEventTask = Task { @MainActor [weak self] in
            await self?.handleAudioSessionEvent(.outputVolumeChanged)
            for await event in events {
                guard let self else { return }
                await self.handleAudioSessionEvent(event)
            }
        }
    }

    private func prepareReply(owner: ConversationTurnOwner) async throws -> Bool {
        let state = try await dependencies.prepareReply()
        guard isActiveOwner(owner), !Task.isCancelled else { return false }
        viewState.memoryState = state
        return true
    }

    private func performVoicePreflight(generation: UInt64, rechecksAvailability: Bool) async {
        var audioActivationAttempted = false
        var recognizerPreparationAttempted = false
        let owner = ConversationTurnOwner.lifecycle(generation: generation)
        if rechecksAvailability {
            // マイクの許可より前に確かめる（文字だけで話す人も同じ操作で戻れる）。待つ間に場面が変われば、ここで止める。
            await dependencies.modelAvailability.recheckAvailability()
            guard isCurrent(generation) else { return }
        }
        do {
            let permissionAwaitID = microphonePermissionOwnership.begin()
            let allowed = await dependencies.microphonePermission.requestAccess()
            await waitForMicrophonePermissionCompletionIfDeferred(permissionAwaitID)
            microphonePermissionOwnership.finish(permissionAwaitID)
            guard isCurrent(generation) else { return }
            guard allowed else {
                microphoneWasAllowed = false
                // マイク拒否は声なし（spokenGuidance が nil）。音声出力の準備もしない。
                await finishFailure(.publish(.microphoneDenied),
                                    origin: .preflight(audioActivationAttempted: false, recognizerAttempted: false),
                                    owner: owner)
                return
            }
            microphoneWasAllowed = true

            guard try await prepareReply(owner: owner) else { return }
            audioActivationAttempted = true
            try await dependencies.audioSession.activate()
            guard isCurrent(generation) else { return }
            recognizerPreparationAttempted = true
            try await dependencies.recognizer.prepare()
            guard isCurrent(generation) else { return }
            try await startCapture(generation: generation, recognizerIsPrepared: true)
        } catch {
            guard isCurrent(generation), !Task.isCancelled else { return }
            // 開始前の失敗は、audio session と認識をどこまで試みたかを失敗の操作に渡す（試みた以上は止めて解除する）。
            let origin = FailureOrigin.preflight(audioActivationAttempted: audioActivationAttempted,
                                                 recognizerAttempted: recognizerPreparationAttempted)
            if error is ConversationMemoryError {
                let state = await dependencies.memory.memoryState()
                guard isCurrent(generation) else { return }
                await finishFailure(.memoryPaused(state), origin: origin, owner: owner)
                return
            }
            await finishFailure(.publish(Self.serviceError(from: error)), origin: origin, owner: owner)
        }
    }

    private func performTypedTurn(
        _ draft: String,
        shouldResumeVoice: Bool,
        inheritsAudioSession: Bool,
        generation: UInt64,
        turnID: UInt64
    ) async {
        let oldCapture = captureTask
        let oldClosing = closingTask
        let hadCapture = activeCaptureID != nil
            || oldCapture != nil
            || oldClosing != nil
        if hadCapture {
            cancelSegmentationFlush()
            activeCaptureID = nil
            captureTask = nil
            closingTask = nil
            resetCaptureBuffer()
            if let oldClosing {
                await oldClosing.value
            } else {
                await dependencies.recognizer.stop()
                await oldCapture?.value
            }
        }
        let owner = ConversationTurnOwner.turn(generation: generation, turnID: turnID)
        guard isActiveOwner(owner),
              !Task.isCancelled else { return }
        viewState.provisionalTranscript = ""
        let submitted = draft.trimmingCharacters(in: .whitespacesAndNewlines)

        // 開始前の失敗は、audio session をどこまで試みたかを失敗の操作に渡す（試みた以上は解除する）。
        // 音声から引き継いだ audio session は最初から「試みた」扱い。
        var audioActivationAttempted = inheritsAudioSession
        do {
            try ConversationInput.validate(submitted)
            guard try await prepareReply(owner: owner) else { return }
            audioActivationAttempted = true
            try await dependencies.audioSession.activate()
            guard isActiveOwner(owner),
                  !Task.isCancelled else { return }
            // A retry without editing must also invalidate the previous attempt's callbacks.
            editRevision &+= 1
            let revision = editRevision
            let matches = viewState.typedText == draft
            let submission = TypedSubmission { [weak self] sent in
                guard let self, matches, self.editRevision == revision else { return }
                self.viewState.typedText = sent ? "" : draft
            }
            defer { submission.refresh() }
            await ReplyInputContext.$submission.withValue(submission) {
                await generateReply(to: submitted, source: .typed(resumeVoice: shouldResumeVoice),
                                    generation: generation, turnID: turnID)
            }
        } catch {
            guard isActiveOwner(owner), !Task.isCancelled else { return }
            let origin = FailureOrigin.preflight(audioActivationAttempted: audioActivationAttempted,
                                                 recognizerAttempted: false)
            if error is ConversationMemoryError {
                let state = await dependencies.memory.memoryState()
                guard isActiveOwner(owner), !Task.isCancelled else { return }
                await finishFailure(.memoryPaused(state), origin: origin, owner: owner)
                return
            }
            await finishFailure(
                .publish(Self.serviceError(from: error), includesTypedFallback: true),
                origin: origin,
                owner: owner
            )
        }
    }

    private func finishTypedReply(resumeVoice: Bool, generation: UInt64, owner: ConversationTurnOwner) async {
        if resumeVoice {
            engagement.arm(at: dependencies.now())
            wantsListening = true
            do {
                try await startCapture(generation: generation, recognizerIsPrepared: false)
            } catch {
                guard isActiveOwner(owner), !Task.isCancelled else { return }
                wantsListening = false
                await dependencies.recognizer.stop()
                await finishFailure(
                    .publish(Self.serviceError(from: error)),
                    origin: .turn(stopRecognizer: false),
                    owner: owner
                )
            }
        } else {
            await dependencies.audioSession.deactivate()
            guard isActiveOwner(owner), !Task.isCancelled else { return }
            transition(to: .paused)
        }
    }

    private func applyPlaybackUpdate(_ update: ReplyPlaybackUpdate) {
        switch update {
        case .caption(let text): viewState.caption = text
        case .speechStarted:
            transition(to: .speaking)
            viewState.mouthPose = .small
        case .sentenceStarted:
            viewState.mouthPose = playbackMouthSequence.nextWordPose()
        case .sentenceFinished:
            viewState.mouthPose = .closed
        case .speechFinished:
            transition(to: .thinking)
            viewState.mouthPose = .closed
        }
    }

    private func startCapture(
        generation: UInt64,
        recognizerIsPrepared: Bool
    ) async throws {
        guard isCurrent(generation) else { return }
        if !recognizerIsPrepared {
            try await dependencies.recognizer.prepare()
            guard isCurrent(generation) else { return }
        }

        let stream = try await dependencies.recognizer.start()
        guard isCurrent(generation) else {
            await dependencies.recognizer.stop()
            return
        }

        captureCounter &+= 1
        let captureID = captureCounter
        activeCaptureID = captureID
        resetCaptureBuffer()
        transition(to: .listening)
        viewState.provisionalTranscript = ""

        captureTask = Task { @MainActor [weak self] in
            do {
                for try await event in stream {
                    guard !Task.isCancelled else { return }
                    self?.receiveRecognition(
                        event,
                        generation: generation,
                        captureID: captureID
                    )
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.captureFailed(
                    error,
                    generation: generation,
                    captureID: captureID
                )
            }
        }
    }

    private func receiveRecognition(
        _ event: SpeechRecognitionEvent,
        generation: UInt64,
        captureID: UInt64
    ) {
        guard isCurrent(generation), activeCaptureID == captureID else { return }
        if let signal = event.audioTurnEnd {
            let timestamp = dependencies.now()
            guard !captureIsClosing, signal.isValid(at: timestamp),
                  let prefix = segmenter.closeForAudioEndpoint() else { return }
            beginClosingCapture(utterance: prefix, generation: generation, captureID: captureID,
                                boundaryAt: timestamp, silenceIntervalUsed: 0)
            onPendingSpeechChange()
            return
        }
        let text = event.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if captureIsClosing {
            if !text.isEmpty {
                voiceLatency.noteASRActivity(generation: generation, captureID: captureID)
                if event.isFinal {
                    closingTailSegments.append(text)
                }
            }
            return
        }
        guard !text.isEmpty else {
            if event.isFinal {
                presentUnrecognizedSpeechWhileListening()
            }
            return
        }

        let timestamp = dependencies.now()
        segmenter.receive(event, at: timestamp)
        latestCaptureActivityAt = timestamp
        viewState.provisionalTranscript = text

        if let utterance = segmenter.utteranceIfReady(at: timestamp) {
            beginClosingCapture(
                utterance: utterance,
                generation: generation,
                captureID: captureID,
                boundaryAt: timestamp
            )
        } else if segmenter.hasActivity {
            scheduleSegmentationFlush(
                generation: generation,
                captureID: captureID,
                at: timestamp
            )
        } else {
            synchronizeCaptureTimingWithSegmenter()
            return
        }
        onPendingSpeechChange()
    }

    private func resetCaptureBuffer() {
        captureIsClosing = false
        closingTailSegments.removeAll(keepingCapacity: true)
        segmenter = UtteranceSegmenter()
        latestCaptureActivityAt = nil
    }

    private func cancelSegmentationFlush() {
        segmentationTask?.cancel()
        segmentationTask = nil
    }

    private func synchronizeCaptureTimingWithSegmenter() {
        guard !segmenter.hasActivity else { return }
        cancelSegmentationFlush()
        latestCaptureActivityAt = nil
        onPendingSpeechChange()
    }

    private func presentUnrecognizedSpeechWhileListening() {
        cancelSegmentationFlush()
        segmenter = UtteranceSegmenter()
        latestCaptureActivityAt = nil
        viewState.provisionalTranscript = ""
        let presentation = ConversationErrorPresentation(.speechUnrecognized)
        viewState.errorMessage = presentation.message
        viewState.recoveries = presentation.recoveries
        onPendingSpeechChange()
    }

    private func scheduleSegmentationFlush(
        generation: UInt64,
        captureID: UInt64,
        at timestamp: TimeInterval
    ) {
        segmentationTask?.cancel()
        let delay = segmenter.flushDelay(at: timestamp)
        segmentationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self,
                  self.isCurrent(generation),
                  self.activeCaptureID == captureID else { return }
            await self.flushSegmentation(at: self.dependencies.now())
        }
    }

    private func beginClosingCapture(
        utterance: String,
        generation: UInt64,
        captureID: UInt64,
        boundaryAt: TimeInterval,
        silenceIntervalUsed: TimeInterval? = nil
    ) {
        guard isCurrent(generation),
              activeCaptureID == captureID,
              !captureIsClosing else { return }

        dependencies.motion.utteranceConfirmed()
        captureIsClosing = true
        cancelSegmentationFlush()
        turnCounter &+= 1
        let turnID = turnCounter
        activeTurnID = turnID
        voiceLatency.begin(
            generation: generation,
            captureID: captureID,
            turnID: turnID,
            boundaryAt: boundaryAt,
            lastASRActivityAt: latestCaptureActivityAt,
            segmentationInterval: silenceIntervalUsed ?? segmenter.silenceInterval
        )
        let consumer = captureTask
        closingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.dependencies.recognizer.stop()
            await consumer?.value
            await self.finishClosingCapture(
                utterance: utterance,
                generation: generation,
                captureID: captureID,
                turnID: turnID
            )
        }
    }

    private func finishClosingCapture(
        utterance: String,
        generation: UInt64,
        captureID: UInt64,
        turnID: UInt64
    ) async {
        guard isCurrent(generation),
              activeCaptureID == captureID,
              activeTurnID == turnID else { return }
        voiceLatency.trace?.mark(.captureClosed)
        let completedUtterance = ([utterance] + closingTailSegments).joined()
        activeCaptureID = nil
        captureTask = nil
        closingTask = nil
        captureIsClosing = false
        closingTailSegments.removeAll(keepingCapacity: true)
        latestCaptureActivityAt = nil
        viewState.provisionalTranscript = ""

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performTurn(
                completedUtterance,
                generation: generation,
                turnID: turnID
            )
        }
        turnTask = task
        await task.value
        if activeTurnID == turnID {
            turnTask = nil
        }
    }

    private func performTurn(
        _ utterance: String,
        generation: UInt64,
        turnID: UInt64
    ) async {
        guard isCurrent(generation, turnID: turnID) else { return }
        let timestamp = dependencies.now()
        let route = dependencies.addresseePolicy.route(
            utterance, at: timestamp, engagement: engagement,
            wakePhrase: dependencies.wakePhrase(), isFacingScreen: dependencies.isFacingScreen()
        )
        switch route {
        case .wakeOnly:
            clearNotice()
            onAddressedActivity()
            await acknowledgeWakePhrase(generation: generation, turnID: turnID)
        case .accept(let accepted):
            onAddressedActivity()
            await generateReply(to: accepted, source: .voice, generation: generation, turnID: turnID)
        case .ignore:
            voiceLatency.cancel(reason: .noResponse, ifOwnedBy: .turn(generation: generation, turnID: turnID))
            await resumeCapture(generation: generation, turnID: turnID)
        }
    }

    /// 入力の種類は聞き取りの再開とは独立。聞き取り中に送った文字も音声専用の操作を許可しない。
    private enum ReplySource {
        case voice
        case typed(resumeVoice: Bool)

        var isVoice: Bool {
            if case .voice = self { return true }
            return false
        }
    }

    private func generateReply(
        to prompt: String,
        source: ReplySource,
        generation: UInt64,
        turnID: UInt64
    ) async {
        let owner = ConversationTurnOwner.turn(generation: generation, turnID: turnID)
        // 文字入力では聞き取りを止めた後も、このターンが返事を所有する。
        func ownsReply(_ model: ConversationViewModel) -> Bool {
            switch source {
            case .voice: model.isCurrent(generation, turnID: turnID)
            case .typed: model.isActiveOwner(owner)
            }
        }
        let trace = source.isVoice ? voiceLatency.trace : ReplyTrace(sink: dependencies.replyTraceSink, now: dependencies.now)
        transition(to: .thinking)
        playbackMouthSequence = SpeechMouthPoseSequence()
        do {
            _ = try await replyPlayback.run(prompt: prompt, trace: trace, isVoice: source.isVoice) { [weak self] update in
                guard let self, ownsReply(self), !Task.isCancelled else { return }
                self.applyPlaybackUpdate(update)
                if source.isVoice {
                    self.voiceLatency.record(update, generation: generation, turnID: turnID)
                }
            }
        } catch {
            guard ownsReply(self), !Task.isCancelled else { return }
            if error is ConversationMemoryError {
                let state = await dependencies.memory.memoryState()
                guard ownsReply(self), !Task.isCancelled else { return }
                await finishFailure(.memoryPaused(state), origin: .turn(stopRecognizer: false), owner: owner)
                return
            }
            await finishReplyFailure(error, owner: owner)
            return
        }
        guard ownsReply(self), !Task.isCancelled else { return }
        switch source {
        case .voice:
            engagement.arm(at: dependencies.now())
            await resumeCapture(generation: generation, turnID: turnID)
        case .typed(let resumeVoice):
            await finishTypedReply(resumeVoice: resumeVoice, generation: generation, owner: owner)
        }
    }

    private func acknowledgeWakePhrase(generation: UInt64, turnID: UInt64) async {
        let question = "なあに？"
        transition(to: .speaking, caption: question)
        voiceLatency.recordFirstCaption(generation: generation, turnID: turnID)
        do {
            let stream = try await dependencies.speaker.speak(question)
            var finishedNormally = false
            var mouthSequence = SpeechMouthPoseSequence()
            for try await event in stream {
                guard isCurrent(generation, turnID: turnID), !Task.isCancelled else { return }
                switch event {
                case .started:
                    voiceLatency.recordSpeechStarted(generation: generation, turnID: turnID)
                    viewState.mouthPose = .small
                case .willSpeak:
                    viewState.mouthPose = mouthSequence.nextWordPose()
                case .finished:
                    finishedNormally = true
                    viewState.mouthPose = .closed
                case .cancelled:
                    throw ConversationServiceError.speechSynthesisFailed
                }
            }
            guard isCurrent(generation, turnID: turnID),
                  !Task.isCancelled else { return }
            guard finishedNormally else {
                throw ConversationServiceError.speechSynthesisFailed
            }

            voiceLatency.trace?.finish(.success)
            engagement.arm(at: dependencies.now())
            await resumeCapture(generation: generation, turnID: turnID)
        } catch {
            guard isCurrent(generation, turnID: turnID), !Task.isCancelled else { return }
            await finishFailure(
                .publish(Self.serviceError(from: error)),
                origin: .turn(stopRecognizer: false),
                owner: .turn(generation: generation, turnID: turnID)
            )
        }
    }

    private func resumeCapture(generation: UInt64, turnID: UInt64) async {
        guard isCurrent(generation, turnID: turnID), wantsListening else { return }
        // A conforming speaker may finish without reporting a start event.
        // Cancel any still-open measurement before releasing the turn token.
        voiceLatency.cancel(reason: .failure, ifOwnedBy: .turn(generation: generation, turnID: turnID))
        activeTurnID = nil
        do {
            try await startCapture(generation: generation, recognizerIsPrepared: false)
        } catch {
            guard isCurrent(generation), !Task.isCancelled else { return }
            await finishFailure(
                .publish(Self.serviceError(from: error)),
                origin: .turn(stopRecognizer: true),
                owner: .lifecycle(generation: generation)
            )
        }
    }

    private func captureFailed(
        _ error: any Error,
        generation: UInt64,
        captureID: UInt64
    ) async {
        guard isCurrent(generation),
              activeCaptureID == captureID,
              !captureIsClosing else { return }
        await finishFailure(
            .publish(Self.serviceError(from: error)),
            origin: .turn(stopRecognizer: true),
            owner: .capture(generation: generation, captureID: captureID)
        )
    }

    private func finishReplyFailure(_ error: any Error, owner: ConversationTurnOwner) async {
        let serviceError = Self.serviceError(from: error)
        // A typed reply still needs speech synthesis.
        let includesTypedFallback = serviceError != .speechSynthesisFailed && serviceError != .speechVoiceUnavailable
        await finishFailure(
            .publish(serviceError, includesTypedFallback: includesTypedFallback),
            origin: .turn(stopRecognizer: false),
            owner: owner
        )
    }

    /// 失敗終了の唯一の入口。音声ターン・聞き取り・文字入力・開始前（可否確認・記憶・認識の準備と開始）のすべてがここを通る。
    /// 同期部（所有者の確定、聞く意図の解除、pending / engagement の解除、segmentation の取消、failureID の確保）を済ませ、
    /// 後始末を 1 つの Task にして failureCleanupTask に登録してから待つ。最初の await より前に登録する。
    private func finishFailure(
        _ outcome: FailureOutcome,
        origin: FailureOrigin,
        owner: ConversationTurnOwner
    ) async {
        guard isActiveOwner(owner), !Task.isCancelled else { return }
        voiceLatency.cancel(reason: .failure, ifOwnedBy: owner)
        wantsListening = false
        engagement.clear()
        cancelSegmentationFlush()

        let failureID = failureOwnership.begin()
        let cleanup = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performFailureOperation(
                outcome,
                origin: origin,
                owner: owner,
                failureID: failureID
            )
        }
        failureCleanupTask = cleanup
        await cleanup.value
    }

    private func performFailureOperation(
        _ outcome: FailureOutcome,
        origin: FailureOrigin,
        owner: ConversationTurnOwner,
        failureID: UInt64
    ) async {
        // 所有の確認は activeID を読むだけ。finish は最後の後片付けの 1 か所だけで行う。
        func owned() -> Bool { failureOwnership.activeID == failureID && isActiveOwner(owner) }
        await replyPlayback.cancelAndWait()
        await failurePlayback.run(outcome, origin: origin, dependencies: dependencies, owned: owned,
            begin: { guidance in
                self.viewState.isSpeakingFailureGuidance = true
                self.transition(to: .speaking, caption: guidance)
            },
            mouth: { self.viewState.mouthPose = $0 },
            end: {
                self.viewState.mouthPose = .closed
                self.viewState.isSpeakingFailureGuidance = false
            })

        if owned() {
            if case .lifecycle = owner {
                preflightOwnership.invalidate()
                preflightTask = nil
            }
            if case .capture(_, let captureID) = owner,
               activeCaptureID == captureID {
                activeCaptureID = nil
                captureTask = nil
                resetCaptureBuffer()
                viewState.provisionalTranscript = ""
            }
            switch outcome {
            case .publish(let error, let includesTypedFallback):
                publish(error, includesTypedFallback: includesTypedFallback)
            case .memoryPaused(let state):
                viewState.memoryState = state
                transition(to: .paused)
            }
        }
        if failureOwnership.finish(failureID) {
            failureCleanupTask = nil
        }
    }

    private func pauseConversation(force: Bool = false, awaitsTapResume: Bool = false) async {
        viewState.isAwaitingTapToResume = awaitsTapResume
        actionIntentCounter &+= 1
        voiceLatency.cancel(reason: .lifecycle)
        microphonePermissionOwnership.invalidate()
        releaseMicrophonePermissionCompletion()
        if let failureCleanupTask {
            lifecycleGeneration &+= 1
            let transitionID = transitionOwnership.begin()
            invalidateForPause()
            failurePlayback.cancelSpeech()
            // The failure cleanup owns the audio teardown, so capture work is cancelled rather than stopped.
            let detached = detachInFlightTasks(cancelsCapture: true)

            let cleanup = Task { @MainActor [replyPlayback, dependencies] in
                // 案内の読み上げを止めてから待つ。後始末（deactivate）は失敗の操作だけが行う。
                await replyPlayback.cancelAndWait()
                await dependencies.speaker.stop()
                await failureCleanupTask.value
                await detached.preflight?.value
                await detached.capture?.value
                await detached.closing?.value
                await detached.turn?.value
            }
            lifecycleTransitionTask = cleanup
            await cleanup.value
            if transitionOwnership.finish(transitionID) {
                lifecycleTransitionTask = nil
            }
            return
        }
        if let lifecycleTransitionTask {
            lifecycleGeneration &+= 1
            invalidateForPause()
            await lifecycleTransitionTask.value
            return
        }
        if !force, viewState.phase == .paused {
            return
        }

        lifecycleGeneration &+= 1
        let transitionID = transitionOwnership.begin()
        invalidateForPause()
        let detached = detachInFlightTasks(cancelsCapture: false)

        let cleanup = Task { @MainActor [dependencies, replyPlayback] in
            await detached.preflight?.value
            await replyPlayback.cancelAndWait()
            await dependencies.speaker.stop()
            await dependencies.recognizer.stop()
            await detached.capture?.value
            await detached.closing?.value
            await detached.turn?.value
            await dependencies.audioSession.deactivate()
        }
        lifecycleTransitionTask = cleanup
        await cleanup.value
        if transitionOwnership.finish(transitionID) {
            lifecycleTransitionTask = nil
        }
    }

    /// The synchronous part of a pause once the generation has advanced:
    /// drop the listening intent and engagement, then show paused.
    private func invalidateForPause() {
        wantsListening = false
        engagement.clear()
        transition(to: .paused)
    }

    /// Detaches in-flight work from the view model. Preflight and turn are cancelled;
    /// capture and closing are cancelled only when `cancelsCapture`, otherwise the
    /// caller ends them by stopping the recognizer.
    private func detachInFlightTasks(cancelsCapture: Bool) -> DetachedLifecycleTasks {
        cancelSegmentationFlush()
        let preflight = preflightTask
        preflightTask = nil
        preflightOwnership.invalidate()
        preflight?.cancel()
        let turn = turnTask
        turnTask = nil
        turn?.cancel()
        let capture = captureTask
        captureTask = nil
        if cancelsCapture { capture?.cancel() }
        let closing = closingTask
        closingTask = nil
        if cancelsCapture { closing?.cancel() }
        activeCaptureID = nil
        activeTurnID = nil
        captureIsClosing = false
        closingTailSegments.removeAll(keepingCapacity: true)
        return DetachedLifecycleTasks(preflight: preflight, turn: turn, capture: capture, closing: closing)
    }

    /// Waits for `task`; false when a later start, typed or pause intent arrived meanwhile.
    /// The yield lets an already-enqueued later intent publish before this one decides it still owns the action.
    private func awaitTaskKeepingIntent(
        _ task: Task<Void, Never>,
        checkpoint: ConversationLifecycleCheckpoint? = nil
    ) async -> Bool {
        actionIntentCounter &+= 1
        let intent = actionIntentCounter
        if let checkpoint { await dependencies.lifecycleCheckpoint(checkpoint) }
        await task.value
        await Task.yield()
        return actionIntentCounter == intent
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        lifecycleGeneration == generation && wantsListening && !isShutdown
    }

    private func waitForMicrophonePermissionCompletionIfDeferred(_ id: UInt64) async {
        while deferredMicrophonePermissionAwaitID == id,
              microphonePermissionOwnership.activeID == id {
            await withCheckedContinuation { continuation in
                guard deferredMicrophonePermissionAwaitID == id,
                      microphonePermissionOwnership.activeID == id else {
                    continuation.resume()
                    return
                }
                microphonePermissionCompletionWaiter = continuation
            }
        }
    }

    private func isCurrent(_ generation: UInt64, turnID: UInt64) -> Bool {
        isCurrent(generation) && activeTurnID == turnID
    }

    /// Typed input and failure cleanup retain ownership after listening stops.
    private func isActiveOwner(_ owner: ConversationTurnOwner) -> Bool {
        guard !isShutdown, !isShuttingDown else { return false }
        return owner.isOwned(generation: lifecycleGeneration, turnID: activeTurnID, captureID: activeCaptureID)
    }

    private func transition(
        to phase: ConversationPhase,
        caption: String? = nil
    ) {
        announcePhase(phase)
        switch phase {
        case .thinking:
            clearNotice()   // 次に話しかけたら通知は役目を終える
        default:
            break
        }
        viewState.enter(phase, caption: caption)
        onPhaseChange(phase)
    }

    private func publish(
        _ error: ConversationServiceError,
        includesTypedFallback: Bool = false
    ) {
        viewState.isAwaitingTapToResume = false
        let presentation = ConversationErrorPresentation(error)
        var recoveries = presentation.recoveries
        if includesTypedFallback,
           !presentation.offersTypedInput {
            recoveries.append(.typedInput)
        }
        resetTurnPresentation(stopping: .playbackFailed)
        announcePhase(.failed(error))
        viewState.presentFailure(
            error: error,
            message: presentation.message,
            recoveries: recoveries
        )
        onPhaseChange(viewState.phase)
    }

    private static func serviceError(from error: any Error) -> ConversationServiceError {
        ConversationServiceError(error, otherwise: .modelGenerationFailed)
    }
}
