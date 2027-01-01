import Foundation
import XCTest
@testable import CatRobot

actor FakeConversationMemoryManager: ConversationMemoryManaging {
    func selectChangedConnection() -> Bool { false }
    private var state: ConversationMemoryState
    private var listeners: [AsyncStream<ConversationMemoryState>.Continuation] = []
    private(set) var prepareCount = 0
    private let prepareGate: ConversationTestGate?
    private let delay: Duration?
    init(state: ConversationMemoryState = .ready, prepareGate: ConversationTestGate? = nil, delay: Duration? = nil) {
        self.delay = delay
        self.state = state
        self.prepareGate = prepareGate
    }
    private var failureGate: ConversationTestGate?
    func failNextPreparation(after gate: ConversationTestGate) { failureGate = gate }
    func prepareMemory() async throws {
        prepareCount += 1
        if let delay { try await Task.sleep(for: delay) }
        await prepareGate?.wait()
        if let failureGate {
            self.failureGate = nil
            await failureGate.wait()
            publish(.restoreFailed)
        }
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
    func resolveInterruptedRun(_ id: UUID) async throws { XCTFail("unexpected resolution") }
}

@MainActor
final class ConversationMemoryIntegrationTests: XCTestCase {
    func testVoiceAndTextPrepareSpeechDuringHistoryWithoutStartingAudio() async {
        for typed in [false, true] {
            let gate = ConversationTestGate()
            let memory = FakeConversationMemoryManager(prepareGate: gate)
            let h = ConversationHarness(memory: memory)
            let task = Task {
                if typed { await h.sut.submitTypedText("質問") }
                else { await h.sut.startConversation() }
            }
            let waiting = await pollUntil { await memory.prepareCount == 1 }
            let started = await pollUntil { await h.speaker.prepareCount == 1 }
            XCTAssertTrue(waiting)
            XCTAssertTrue(started, "speech preparation should overlap history")
            XCTAssertFalse(h.calls.values.contains(.activateAudio))
            XCTAssertFalse(h.calls.values.contains(.startRecognizer))
            await gate.open()
            await task.value
            XCTAssertEqual(h.sut.viewState.phase, typed ? .paused : .listening)
            await h.sut.shutdown()
        }
    }

    /// Fixed history delay and a cold voice model. Only a dedicated device run
    /// uses the microphone. The normal scene stays off, with no network or robot.
    func testStartupWithColdSpeakerAndDelayedHistory() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["CAROT_STARTUP_BENCHMARK"] == "1" || env["CAROT_STARTUP_AUDIO"] == "1",
                          "初回の聞き取り時間を測るときだけ実行")
        let memory = FakeConversationMemoryManager(delay: .milliseconds(400))
        let h = ConversationHarness(memory: memory)
        let root = try XCTUnwrap(Bundle.main.resourceURL)
        let engine = SupertonicEngine(root: root.appendingPathComponent("Supertonic"),
                                      manifest: root.appendingPathComponent("supertonic-manifest.json"))
        let speaker = SupertonicSentenceSpeaker(engine: engine, voice: { .f1 })
        let live = env["CAROT_STARTUP_AUDIO"] == "1" && env["SUPER_INTEGRATION_TESTS"] == "1"
        let microphone: any MicrophoneAuthorizing = live ? MicrophonePermissionService() : h.microphone
        let audio: any AudioSessionControlling = live ? AppleAudioSessionController() : h.audio
        let recognizer: any SpeechRecognizing = live
            ? AppleSpeechRecognizer(audioTurnService: SmartTurnService(root: root.appendingPathComponent("SmartTurn")))
            : h.recognizer
        let vm = ConversationViewModel(dependencies: ConversationDependencies(
            microphonePermission: microphone, modelAvailability: h.modelAvailability,
            recognizer: recognizer, reply: h.reply, speaker: speaker,
            audioSession: audio, latency: h.latency, memory: memory))
        let start = ContinuousClock.now
        await vm.startConversation()
        let elapsed = start.duration(to: .now)
        print("CaRotStartup liveAudio=\(live) history=400ms coldSpeaker toListening=\(elapsed)")
        XCTAssertEqual(vm.viewState.phase, .listening)
        await vm.shutdown()
    }

    func testInterruptedPreparationCannotStartAudioAndCanRestart() async {
        let gate = ConversationTestGate()
        let h = ConversationHarness(memory: FakeConversationMemoryManager(prepareGate: gate))
        let start = Task { await h.sut.startConversation() }
        let preparing = await pollUntil { await h.speaker.prepareCount == 1 }
        XCTAssertTrue(preparing)
        let stop = Task { await h.sut.sceneBecameInactive() }
        let paused = await pollUntil { h.sut.viewState.phase == .paused }
        XCTAssertTrue(paused)
        await gate.open()
        await start.value
        await stop.value
        XCTAssertFalse(h.calls.values.contains(.activateAudio))
        XCTAssertFalse(h.calls.values.contains(.startRecognizer))
        await h.sut.startConversation()
        XCTAssertEqual(h.sut.viewState.phase, .listening)
        await h.sut.shutdown()
    }

    func testDraftEditedDuringPreparationIsNotClearedWhenSendingOriginal() async {
        let gate = ConversationTestGate()
        let h = ConversationHarness(memory: FakeConversationMemoryManager(prepareGate: gate))
        h.sut.updateTypedText("最初")
        let send = Task { await h.sut.submitTypedText("最初") }
        await gate.waitUntilEntered()
        h.sut.updateTypedText("次の質問")
        await gate.open()
        await send.value
        XCTAssertEqual(h.sut.viewState.typedText, "次の質問")
        let prompts = await h.reply.prompts
        XCTAssertEqual(prompts, ["最初"])
        await h.sut.shutdown()
    }

    func testFailedRestoreJoinsSpeechPreparationBeforePlayingGuidance() async {
        for inheritsAudio in [false, true] {
            let memory = FakeConversationMemoryManager()
            let h = ConversationHarness(memory: memory)
            let player = TestPCMPlayer()
            let gate = ConversationTestGate()
            let history = ConversationTestGate()
            let starts = ConversationTestCallLog()
            let speaker = SupertonicSentenceSpeaker(player: player, prepare: {
                starts.append(.prepareSpeaker)
                if !inheritsAudio || starts.values.count > 1 { await gate.wait() }
            }, normalize: { $0 }, voice: { .f1 }, synthesize: { _, _ in
                SpeechPCM(samples: [1], sampleRate: 24_000)
            })
            let vm = ConversationViewModel(dependencies: ConversationDependencies(
                microphonePermission: h.microphone, modelAvailability: h.modelAvailability,
                recognizer: h.recognizer, reply: h.reply, speaker: speaker,
                audioSession: h.audio, latency: h.latency, memory: memory))
            if inheritsAudio {
                await vm.startConversation()
                XCTAssertEqual(vm.viewState.phase, .listening)
            }
            await memory.failNextPreparation(after: history)
            let task = Task {
                if inheritsAudio { await vm.submitTypedText("質問") }
                else { await vm.startConversation() }
            }
            let entered = await pollUntil { starts.values.count == (inheritsAudio ? 2 : 1) }
            XCTAssertTrue(entered)
            await history.open()
            let failed = await pollUntil { await memory.memoryState() == .restoreFailed }
            XCTAssertTrue(failed)
            await robotDrain()
            XCTAssertEqual(vm.viewState.phase, .preparing)
            XCTAssertEqual(player.playCount, 0)
            await gate.open()
            await task.value
            XCTAssertEqual(vm.viewState.phase, .paused)
            XCTAssertEqual(player.playCount, 1)
            await vm.shutdown()
        }
    }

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
