import Foundation

@MainActor
final class SentenceReplyPlayback {
    static let preparationStableDelay: Duration = .milliseconds(75)
    private struct Failure: Error { let error: Error; let outcome: ReplyTraceOutcome }
    private let reply: any ReplyGenerating
    private let speaker: any SentenceSpeechSpeaking
    private let prepareFirstSentence: Bool
    init(reply: any ReplyGenerating, speaker: any SentenceSpeechSpeaking, prepareFirstSentence: Bool = true) {
        self.reply = reply; self.speaker = speaker
        self.prepareFirstSentence = prepareFirstSentence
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
    /// Confirmed snapshots keep the stable-prefix rules. Once a provisional draft arrives, its complete sentences are spoken
    /// early and the confirmed reply is reconciled after the stream ends (only the sentences not already heard).
    private func enqueue(_ snapshots: AsyncThrowingStream<ReplyDraft, Error>, _ channel: SpeechSentenceChannel, _ trace: ReplyTrace?) async throws {
        var buffer = ReplySentenceStreamBuffer()
        var final = ""
        var pending: Task<Void, Never>?
        var candidateKey: String?
        var early = ProvisionalReplySpeech()
        var heardDraft = false
        var replacingDrafts = false
        do {
            for try await draft in snapshots {
                try Task.checkCancellation()
                let snapshot: String
                switch draft {
                case .provisional(let segment, let text):
                    heardDraft = true
                    try await commit(early.receive(segment: segment, text: text), to: channel, trace: trace, provisional: true)
                    continue
                case .confirmed(let text), .replacement(let text):
                    if case .replacement = draft { replacingDrafts = true }
                    final = text
                    guard !heardDraft else { continue }
                    snapshot = text
                }
                if reply.supportsStableReplyPrefix {
                    let sentences = try buffer.receive(snapshot)
                    if buffer.preparationCandidate != nil {
                        trace?.mark(.firstCandidate, part: .first, sentenceOrdinal: 0)
                    }
                    let candidate = prepareFirstSentence ? buffer.preparationCandidate : nil
                    let key = candidate?.original.trimmingCharacters(in: .whitespacesAndNewlines)
                    if key != candidateKey {
                        pending?.cancel()
                        await pending?.value
                        pending = nil
                        candidateKey = key
                        if let candidate {
                            pending = Task {
                                do {
                                    try await Task.sleep(for: Self.preparationStableDelay)
                                    try Task.checkCancellation()
                                    await channel.offerPreparation(candidate)
                                } catch {}
                            }
                        }
                    }
                    try await commit(sentences, to: channel, trace: trace)
                }
            }
            pending?.cancel()
            await pending?.value
            try Task.checkCancellation()
            if heardDraft {
                try await commit(early.reconcile(final, replacingDrafts: replacingDrafts), to: channel, trace: trace)
            } else {
                try await commit(buffer.receive(final, final: true), to: channel, trace: trace)
            }
            await channel.finish()
        } catch {
            pending?.cancel()
            await pending?.value
            throw error
        }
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
