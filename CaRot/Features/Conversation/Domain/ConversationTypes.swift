import Foundation

enum ConversationPhase: Equatable, Sendable {
    case idle
    case preparing
    case listening
    case thinking
    case speaking
    case paused
    case failed(ConversationServiceError)
}

struct SpeechRecognitionEvent: Equatable, Sendable {
    var text: String
    var isFinal: Bool
    var audioTurnEnd: AudioTurnEndSignal? = nil

    static func audioEnded(_ signal: AudioTurnEndSignal) -> Self {
        .init(text: "", isFinal: false, audioTurnEnd: signal)
    }

    static func provisional(_ text: String) -> Self {
        .init(text: text, isFinal: false)
    }

    static func finalized(_ text: String) -> Self {
        .init(text: text, isFinal: true)
    }
}

enum SpeechEvent: Equatable, Sendable {
    case started
    case willSpeak(range: Range<Int>)
    case finished
    case cancelled
}

/// 返答に使う Hermes の利用可否。
enum ModelAvailability: Equatable, Sendable {
    case available
    /// Hermes の接続先か API キーが設定されていない。
    case hermesNotConfigured
    /// Hermes が API キーを受け付けなかった（401）。
    case hermesUnauthorized
}

enum ConversationServiceError: Error, Equatable, Sendable {
    case microphoneDenied
    case speechAssetsUnavailable
    case speechLocaleUnsupported
    case speechUnrecognized
    case speechCaptureFailed
    case speechEndpointingFailed
    case speechCaptureAlreadyRunning
    case speechVoiceUnavailable
    case speechSynthesisFailed
    case audioSessionFailed
    case modelUnavailable(ModelAvailability)
    case inputTooLong
    case modelBusy
    case modelGenerationFailed
    /// 通信断・タイムアウト・レート制限（通信到達不能）。
    case modelUnreachable
    /// 返事が期限までに届かなかった（受付の分からない送信のまま、または受け付けられた run が終わらないまま）。
    /// installed Hermes で終わらない run が同じ会話の後続を止める場合を含む。
    case replyTimedOut
    case cancelled
}

extension ConversationServiceError {
    /// Keeps a known service error and reports cancellation as such; anything else becomes `fallback`.
    init(_ error: any Error, otherwise fallback: Self) {
        if let known = error as? Self { self = known }
        else { self = error is CancellationError ? .cancelled : fallback }
    }
}

enum AudioSessionEvent: Equatable, Sendable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case routeChanged
    case outputVolumeChanged
}

enum ConversationInput {
    static func validate(_ trimmedText: String) throws {
        guard !trimmedText.isEmpty, trimmedText.count <= 4_000 else {
            throw ConversationServiceError.inputTooLong
        }
    }
}
