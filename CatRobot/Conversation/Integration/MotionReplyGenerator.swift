import Foundation

/// Observes the final routed stream; memory and cached model sessions remain owned by the base service.
struct MotionReplyGenerator: ReplyGenerating {
    let base: any ReplyGenerating
    let motion: any ReplyTurnObserving
    var supportsStableReplyPrefix: Bool { base.supportsStableReplyPrefix }

    init(base: any ReplyGenerating, motion: any ReplyTurnObserving) {
        self.base = base
        self.motion = motion
    }
    func prewarm() async { await base.prewarm() }
    func reset() async { await base.reset() }

    func streamReply(to utterance: String) async throws -> AsyncThrowingStream<String, Error> {
        // Capture before the actor hop or relay task, and never substitute the coordinator's current turn.
        guard let turn = MotionTurnContext.current else { return try await base.streamReply(to: utterance) }
        do {
            return relay(try await base.streamReply(to: utterance), turn: turn)
        } catch {
            await motion.generationFinished(turn, outcome: .failed)
            throw error
        }
    }

    /// The base decides whether drafts exist. nil reports nothing: the caller then asks `streamReply`, which observes the turn.
    func streamReplyDrafts(to utterance: String) async throws -> AsyncThrowingStream<ReplyDraft, Error>? {
        guard let turn = MotionTurnContext.current else { return try await base.streamReplyDrafts(to: utterance) }
        do {
            guard let source = try await base.streamReplyDrafts(to: utterance) else { return nil }
            return relay(source, turn: turn)
        } catch {
            await motion.generationFinished(turn, outcome: .failed)
            throw error
        }
    }

    /// Each segment sends cumulative snapshots. An unread provisional segment can be superseded by the next segment or final answer.
    private func relay<Element: Sendable>(_ source: AsyncThrowingStream<Element, Error>,
                                          turn: MotionTurnID) -> AsyncThrowingStream<Element, Error> {
        let (stream, continuation) = AsyncThrowingStream<Element, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let worker = Task {
            do {
                for try await snapshot in source {
                    try Task.checkCancellation()
                    continuation.yield(snapshot)
                }
                try Task.checkCancellation()
                await motion.generationFinished(turn, outcome: .success)
                continuation.finish()
            } catch {
                await motion.generationFinished(turn, outcome: .failed)
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { termination in
            if case .cancelled = termination { worker.cancel() }
        }
        return stream
    }
}
