import Foundation

@MainActor
final class SentenceReplyPlayback {
    private struct Failure: Error { let error: Error; let outcome: ReplyTraceOutcome }
    private let reply: any ReplyGenerating
    private let speaker: any SentenceSpeechSpeaking
    init(reply: any ReplyGenerating, speaker: any SentenceSpeechSpeaking) {
        self.reply = reply; self.speaker = speaker
    }
    func run(prompt: String, trace: ReplyTrace?, onUpdate: @escaping @MainActor @Sendable (ReplyPlaybackUpdate) -> Void) async throws -> String {
        let channel = SpeechSentenceChannel()
        // Text accumulates within a segment. A newer segment or the final answer may supersede unread text.
        // Observe upstream failure independently of the bounded speech queue.
        let snapshots = AsyncThrowingStream<ReplyDraft, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        trace?.mark(.request)
        do {
            let final = try await withThrowingTaskGroup(of: String?.self) { group in
                group.addTask {
                    do {
                        let final = try await self.produce(prompt, snapshots.continuation, channel, trace, onUpdate)
                        snapshots.continuation.finish()
                        return final
                    } catch {
                        // A failed stream has no final tail to flush into speech.
                        snapshots.continuation.finish(throwing: error)
                        throw Failure(error: error, outcome: .generationFailure)
                    }
                }
                group.addTask {
                    do { try await self.enqueue(snapshots.stream, channel, trace); return nil }
                    catch { throw Failure(error: error, outcome: .generationFailure) }
                }
                group.addTask {
                    do { try await self.play(channel, trace, onUpdate); return nil }
                    catch { throw Failure(error: error, outcome: .speechFailure) }
                }
                do {
                    var final = ""
                    while let value = try await group.next() { if let value { final = value } }
                    try Task.checkCancellation()
                    return final
                } catch {
                    group.cancelAll()
                    await channel.finish(throwing: error)
                    await speaker.stop()
                    while await group.nextResult() != nil {}
                    throw error
                }
            }
            trace?.finish(.success)
            return final
        } catch {
            let failure = error as? Failure
            let underlying = failure?.error ?? error
            if Task.isCancelled || underlying is CancellationError || underlying as? ConversationServiceError == .cancelled {
                trace?.finish(.cancelled); throw ConversationServiceError.cancelled
            }
            trace?.finish(failure?.outcome ?? .generationFailure)
            if let memoryError = underlying as? ConversationMemoryError { throw memoryError }
            if let serviceError = underlying as? ConversationServiceError { throw serviceError }
            throw failure?.outcome == .speechFailure ? ConversationServiceError.speechSynthesisFailed : .modelGenerationFailed
        }
    }
    private func produce(_ prompt: String, _ snapshots: AsyncThrowingStream<ReplyDraft, Error>.Continuation,
                         _ channel: SpeechSentenceChannel, _ trace: ReplyTrace?,
                         _ onUpdate: @MainActor @Sendable (ReplyPlaybackUpdate) -> Void) async throws -> String {
        var final = ""
        func receive(_ draft: ReplyDraft) async throws {
            try Task.checkCancellation()
            let text: String
            switch draft {
            case .provisional(_, let value):
                guard value.count <= 2000 else { return }
                text = value
            case .confirmed(let value), .replacement(let value):
                if case .replacement = draft { await channel.discardDrafts() }
                guard value.count <= 2000 else { throw ConversationServiceError.inputTooLong }
                final = value
                text = value
            }
            show(text, trace, onUpdate)
            snapshots.yield(draft)
        }
        if let drafts = try await reply.streamReplyDrafts(to: prompt) {
            for try await draft in drafts { try await receive(draft) }
        } else {
            let stream = try await reply.streamReply(to: prompt)
            for try await snapshot in stream { try await receive(.confirmed(snapshot)) }
        }
        try Task.checkCancellation()
        guard !final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ConversationServiceError.modelGenerationFailed }
        trace?.mark(.streamFinished, outcome: .success)
        return final
    }
    private func show(_ text: String, _ trace: ReplyTrace?, _ onUpdate: @MainActor @Sendable (ReplyPlaybackUpdate) -> Void) {
        onUpdate(.caption(text))
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { trace?.mark(.firstCaption) }
    }
    /// Complete sentences of provisional drafts are spoken as they arrive. The confirmed reply is spoken after the stream ends,
    /// skipping the leading sentences already heard.
    private func enqueue(_ snapshots: AsyncThrowingStream<ReplyDraft, Error>, _ channel: SpeechSentenceChannel, _ trace: ReplyTrace?) async throws {
        var early = ProvisionalReplySpeech()
        var final = ""
        var replacingDrafts = false
        for try await draft in snapshots {
            try Task.checkCancellation()
            switch draft {
            case .provisional(let segment, let text):
                try await commit(early.receive(segment: segment, text: text), to: channel, trace: trace, provisional: true)
            case .confirmed(let text):
                final = text
            case .replacement(let text):
                final = text
                replacingDrafts = true
            }
        }
        try Task.checkCancellation()
        try await commit(early.reconcile(final, replacingDrafts: replacingDrafts), to: channel, trace: trace)
        await channel.finish()
    }
    private func commit(_ sentences: [SpeechSentence], to channel: SpeechSentenceChannel,
                        trace: ReplyTrace?, provisional: Bool = false) async throws {
        for var sentence in sentences {
            sentence.isProvisional = provisional
            trace?.mark(.firstSentence)
            trace?.mark(.speechEnqueued, part: sentence.ordinal == 0 ? .first : .remainder, sentenceOrdinal: sentence.ordinal)
            try await channel.send(sentence)
        }
    }
    private func play(_ channel: SpeechSentenceChannel, _ trace: ReplyTrace?,
                      _ onUpdate: @MainActor @Sendable (ReplyPlaybackUpdate) -> Void) async throws {
        let events = try await speaker.speakSentences(from: channel, prefetch: true)
        // The deduplication sets also answer "has anything started / finished yet".
        var startedOrdinals: Set<Int> = []
        var finishedOrdinals: Set<Int> = []
        for try await event in events {
            try Task.checkCancellation()
            let part: ReplySpeechPart = event.ordinal == 0 ? .first : .remainder
            switch event.event {
            case .started:
                guard !finishedOrdinals.contains(event.ordinal),
                      startedOrdinals.insert(event.ordinal).inserted else { continue }
                trace?.mark(.speechStarted, part: part, source: .started, sentenceOrdinal: event.ordinal)
                if startedOrdinals.count == 1 { onUpdate(.speechStarted(.full, .started)) }
                onUpdate(.sentenceStarted(ordinal: event.ordinal))
            case .finished:
                guard finishedOrdinals.insert(event.ordinal).inserted else { continue }
                trace?.mark(.speechFinished, part: part, sentenceOrdinal: event.ordinal)
                onUpdate(.sentenceFinished(ordinal: event.ordinal))
            case .cancelled: throw ConversationServiceError.speechSynthesisFailed
            case .willSpeak: break
            }
        }
        try Task.checkCancellation()
        guard !finishedOrdinals.isEmpty else { throw ConversationServiceError.speechSynthesisFailed }
        onUpdate(.speechFinished(.full))
    }
}
