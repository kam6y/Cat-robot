import XCTest
@testable import CatRobot

@MainActor
final class SpeechSentenceChannelTests: XCTestCase {
    func testBackpressurePreservesAllSentencesAndDrainsBeforeEnd() async throws {
        let channel = SpeechSentenceChannel(capacity: 2)
        let producer = Task {
            for ordinal in 0..<20 { try await channel.send(.init(ordinal: ordinal, original: "文\(ordinal)。")) }
            await channel.finish()
        }
        var ordinals: [Int] = []
        while let sentence = try await channel.next() { ordinals.append(sentence.ordinal) }
        try await producer.value
        XCTAssertEqual(ordinals, Array(0..<20))
    }
    func testCancellationAndFailureUnblockBothSides() async throws {
        let full = SpeechSentenceChannel(capacity: 1)
        try await full.send(.init(ordinal: 0, original: "一。"))
        let sender = Task { try await full.send(.init(ordinal: 1, original: "二。")) }
        sender.cancel()
        do { try await sender.value; XCTFail("cancelled send succeeded") } catch {}
        await full.finish(throwing: ConversationServiceError.modelGenerationFailed)
        do { _ = try await full.next(); XCTFail("buffer must be discarded on failure") } catch {}
        let empty = SpeechSentenceChannel(capacity: 1)
        let receiver = Task { try await empty.next() }
        receiver.cancel()
        do { _ = try await receiver.value; XCTFail("cancelled receive succeeded") } catch {}
        let another = Task { try await empty.next() }
        await empty.finish(throwing: ConversationServiceError.modelGenerationFailed)
        do { _ = try await another.value; XCTFail("closed channel succeeded") } catch {}
    }
}
