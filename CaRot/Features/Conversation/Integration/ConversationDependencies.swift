import Foundation

enum ConversationLifecycleCheckpoint: Sendable {
    case waitingForFailureCleanup
    case preflightWillStart
    case preflightWillFinish
    case joiningExistingPreflight
}

struct ConversationDependencies: Sendable {
    let microphonePermission: any MicrophoneAuthorizing
    let modelAvailability: any ModelAvailabilityChecking
    let recognizer: any SpeechRecognizing
    let wakePhrase: @MainActor @Sendable () -> String
    let reply: any ReplyGenerating
    let speaker: any SentenceSpeechSpeaking
    let audioSession: any AudioSessionControlling
    let memory: any ConversationMemoryManaging
    let motion: any RobotMotionControlling
    let faceExpressions: any FaceExpressionControlling
    let look: any LookControlling
    let replyTurnObserver: any ReplyTurnObserving
    let replyTraceSink: any ReplyTraceSink
    let latency: any ConversationLatencyTracking
    let addresseePolicy: AddresseePolicy
    let isFacingScreen: @MainActor @Sendable () -> Bool
    let now: @Sendable () -> TimeInterval
    /// 「新しい会話を始めました」などの通知を消すまでの待ち。テストでは差し替える。
    let noticeDelay: @Sendable (Duration) async -> Void
    let lifecycleCheckpoint: @Sendable (ConversationLifecycleCheckpoint) async -> Void
    let serviceTeardown: @Sendable () async -> Void

    init(
        microphonePermission: any MicrophoneAuthorizing,
        modelAvailability: any ModelAvailabilityChecking,
        recognizer: any SpeechRecognizing,
        reply: any ReplyGenerating,
        speaker: any SentenceSpeechSpeaking,
        audioSession: any AudioSessionControlling,
        latency: any ConversationLatencyTracking,
        replyTraceSink: any ReplyTraceSink = NoopReplyTraceSink(),
        motion: any RobotMotionControlling = NoopRobotMotionController(),
        faceExpressions: any FaceExpressionControlling = NoopFaceExpressionController(),
        look: any LookControlling = NoopLookController(),
        replyTurnObserver: (any ReplyTurnObserving)? = nil,
        memory: any ConversationMemoryManaging,
        addresseePolicy: AddresseePolicy = AddresseePolicy(),
        wakePhrase: @escaping @MainActor @Sendable () -> String = { AddresseePolicy.defaultWakePhrase },
        isFacingScreen: @escaping @MainActor @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        },
        noticeDelay: @escaping @Sendable (Duration) async -> Void = { duration in
            try? await Task.sleep(for: duration)
        },
        lifecycleCheckpoint: @escaping @Sendable (ConversationLifecycleCheckpoint) async -> Void = { _ in },
        serviceTeardown: @escaping @Sendable () async -> Void = {}
    ) {
        self.microphonePermission = microphonePermission
        self.modelAvailability = modelAvailability
        self.recognizer = recognizer
        self.wakePhrase = wakePhrase
        self.reply = reply
        self.speaker = speaker
        self.audioSession = audioSession
        self.memory = memory
        self.latency = latency
        self.replyTraceSink = replyTraceSink
        self.motion = motion
        self.faceExpressions = faceExpressions
        self.look = look
        self.replyTurnObserver = replyTurnObserver ?? motion
        self.addresseePolicy = addresseePolicy
        self.isFacingScreen = isFacingScreen
        self.now = now
        self.noticeDelay = noticeDelay
        self.lifecycleCheckpoint = lifecycleCheckpoint
        self.serviceTeardown = serviceTeardown
    }
}

extension ConversationDependencies {
    /// Voice and text share this gate. Join both tasks before failure guidance may use the speaker.
    func prepareReply() async throws -> ConversationMemoryState {
        let availability = await modelAvailability.availability()
        try Task.checkCancellation()
        guard availability == .available else {
            throw ConversationServiceError.modelUnavailable(availability)
        }
        async let voice: Void = speaker.prepare()
        try await memory.prepareMemory()
        try Task.checkCancellation()
        try await voice
        try Task.checkCancellation()
        return await memory.memoryState()
    }
}
