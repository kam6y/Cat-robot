import Foundation

protocol ModelAvailabilityChecking: Sendable {
    func availability() async -> ModelAvailability
    /// 利用者が明示的に確かめ直したとき（「もう一度確認」）だけ呼ぶ。拒否を覚えていない実装は何もしない。
    func recheckAvailability() async
}

extension ModelAvailabilityChecking {
    func recheckAvailability() async {}
}

/// 返事の途中経過（`ReplyGenerating.streamReplyDrafts`）。
/// - provisional: 確定前の本文。区切り（segment）ごとの累積で、後の版や確定した本文と食い違うことがある。完成した文は先に読んでよい。
/// - confirmed: 確定した本文。再生側は直近の区切りで読んだ文と先頭から照合する。最後の 1 件が返事の全体。
enum ReplyDraft: Sendable, Equatable {
    case provisional(segment: Int, text: String)
    case confirmed(String)
    /// The final answer replaces all provisional sentences that have not started playing.
    case replacement(String)
}

enum ReplyInputContext {
    @TaskLocal static var isVoice = false
    @TaskLocal static var submission: TypedSubmission?
}

/// Preserve a draft until its request leaves. The UI may see multiple changes in one run-loop pass.
final class TypedSubmission: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = false
    private let update: @MainActor @Sendable (Bool) -> Void

    init(update: @escaping @MainActor @Sendable (Bool) -> Void) { self.update = update }

    func markSent() {
        lock.withLock { sent = true }
        Task { @MainActor in refresh() }
    }

    func refused() {
        lock.withLock { sent = false }
        Task { @MainActor in refresh() }
    }

    @MainActor func refresh() { update(lock.withLock { sent }) }
}

protocol ReplyGenerating: Sendable {
    func streamReply(to utterance: String) async throws -> AsyncThrowingStream<String, Error>
    /// 確定前の本文も届ける返事。nil なら確定した本文だけで、呼び出し側は `streamReply` を使う。
    /// ほかの `ReplyGenerating` を包む型は、必ずこれも転送する（既定の nil のままだと、確定前の文が黙って消える）。
    func streamReplyDrafts(to utterance: String) async throws -> AsyncThrowingStream<ReplyDraft, Error>?
    func reset() async
}

extension ReplyGenerating {
    func streamReplyDrafts(to utterance: String) async throws -> AsyncThrowingStream<ReplyDraft, Error>? { nil }
}

protocol SpeechRecognizing: Sendable {
    func prepare() async throws
    func start() async throws -> AsyncThrowingStream<SpeechRecognitionEvent, Error>
    func stop() async
}

protocol SpeechSpeaking: Sendable {
    func prepare() async throws
    func speak(_ text: String) async throws -> AsyncThrowingStream<SpeechEvent, Error>
    func stop() async
}

protocol AudioSessionControlling: Sendable {
    var events: AsyncStream<AudioSessionEvent> { get }
    var outputVolume: Float { get async }
    func activate() async throws
    func deactivate() async
}
