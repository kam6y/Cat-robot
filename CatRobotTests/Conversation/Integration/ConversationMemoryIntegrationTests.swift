import Foundation
import XCTest
@testable import CatRobot

actor FakeConversationMemoryManager: ConversationMemoryManaging {
    private var state: ConversationMemoryState
    private var listeners: [AsyncStream<ConversationMemoryState>.Continuation] = []
    private(set) var prepareCount = 0
    private let prepareGate: ConversationTestGate?
    init(state: ConversationMemoryState = .ready, prepareGate: ConversationTestGate? = nil) {
        self.state = state
        self.prepareGate = prepareGate
    }
    func prepareMemory() async throws {
        prepareCount += 1
        await prepareGate?.wait()
        if state == .restoreFailed { throw ConversationMemoryError.unavailable }
    }
    func memoryState() -> ConversationMemoryState { state }
    func memoryUpdates() -> AsyncStream<ConversationMemoryState> {
        let (stream, continuation) = AsyncStream<ConversationMemoryState>.makeStream()
        listeners.append(continuation); continuation.yield(state)
        return stream
    }
    func publish(_ value: ConversationMemoryState) {
        state = value
        for listener in listeners { listener.yield(value) }
    }
    func retryMemoryOperation() async throws { publish(.ready) }
}

@MainActor
final class ConversationMemoryIntegrationTests: XCTestCase {
    func testRestoreFailureBlocksVoiceAndTypedReply() async {
        for typed in [false, true] {
            let memory = FakeConversationMemoryManager(state: .restoreFailed)
            let harness = ConversationHarness(memory: memory)
            if typed { await harness.sut.submitTypedText("こんにちは") }
            else { await harness.sut.startConversation() }
            XCTAssertEqual(harness.sut.viewState.phase, .paused)
            XCTAssertEqual(harness.sut.viewState.memoryState, .restoreFailed)
            XCTAssertFalse(harness.calls.values.contains(.startRecognizer))
            let prompts = await harness.reply.prompts
            XCTAssertTrue(prompts.isEmpty)
            await harness.sut.shutdown()
        }
    }

    func testRetryAfterRestoreFailureAllowsTypedReplyWithoutStartingCapture() async {
        let memory = FakeConversationMemoryManager(state: .restoreFailed)
        let harness = ConversationHarness(memory: memory)
        await harness.sut.startConversation()
        await harness.sut.sceneBecameInactive()
        XCTAssertFalse(harness.sut.viewState.allowsTypedSubmission)
        await harness.sut.retryMemoryOperation()
        XCTAssertEqual(harness.sut.viewState.memoryState, .ready)
        XCTAssertEqual(harness.sut.viewState.phase, .paused)
        XCTAssertTrue(harness.sut.viewState.allowsTypedSubmission)
        await harness.sut.submitTypedText("こんにちは")
        let prompts = await harness.reply.prompts
        XCTAssertEqual(prompts, ["こんにちは"])
        XCTAssertFalse(harness.calls.values.contains(.startRecognizer))
        await harness.sut.shutdown()
    }
}
