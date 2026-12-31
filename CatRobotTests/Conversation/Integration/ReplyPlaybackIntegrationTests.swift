import Foundation
import Observation
import XCTest
@testable import CatRobot

@MainActor
final class PlaybackIntegrationHarness {
    let infrastructure = ConversationHarness()
    let reply = ControlledReply()
    let speaker: ControlledSpeaker
    let viewModel: ConversationViewModel
    let traces = RecordingReplyTraceSink()
    var recognizer: FakeSpeechRecognizer { infrastructure.recognizer }
    init(service: (any ReplyGenerating)? = nil,
         memory: (any ConversationMemoryManaging)? = nil,
         speaker: ControlledSpeaker = ControlledSpeaker(), sentenceSpeaker: (any SentenceSpeechSpeaking)? = nil,
         motion: any RobotMotionControlling = NoopRobotMotionController(),
         expressions: any FaceExpressionControlling = NoopFaceExpressionController(),
         replyTurnObserver: (any ReplyTurnObserving)? = nil,
         look: any LookControlling = NoopLookController()) {
        self.speaker = speaker
        let base = infrastructure
        viewModel = ConversationViewModel(dependencies: ConversationDependencies(
            microphonePermission: base.microphone, modelAvailability: base.modelAvailability,
            recognizer: base.recognizer,
            reply: service ?? reply, speaker: sentenceSpeaker ?? speaker, audioSession: base.audio,
            latency: base.latency, replyTraceSink: traces, motion: motion,
            faceExpressions: expressions, look: look, replyTurnObserver: replyTurnObserver,
            memory: memory ?? UnsupportedConversationMemoryManager(), wakePhrase: base.dependencies.wakePhrase,
            now: { base.now.value }))
    }
    func waitForPhase(_ phase: ConversationPhase) async { await waitForState { $0.phase == phase } }
    func waitForState(_ predicate: @escaping @MainActor (ConversationViewState) -> Bool) async {
        await withCheckedContinuation { continuation in observe(predicate, continuation) }
    }
    private func observe(_ predicate: @escaping @MainActor (ConversationViewState) -> Bool,
                         _ continuation: CheckedContinuation<Void, Never>) {
        if predicate(viewModel.viewState) { continuation.resume(); return }
        withObservationTracking { _ = viewModel.viewState } onChange: {
            Task { @MainActor in self.observe(predicate, continuation) }
        }
    }
    func beginVoiceTurn(_ text: String = "猫ちゃん、二文で答えて") async -> Task<Void, Never> {
        await viewModel.startConversation()
        infrastructure.now.set(10)
        await recognizer.emit(.finalized(text))
        await waitForState { $0.provisionalTranscript == text }
        infrastructure.now.set(11.2)
        return Task { await self.viewModel.flushSegmentation(at: 11.2) }
    }
}

@MainActor
final class ReplyPlaybackIntegrationTests: XCTestCase {
    func testFailureGuidanceAddsNoNewMotionTurn() async {
        let motion = MotionControllerSpy()
        let playback = PlaybackIntegrationHarness(service: MotionReplyGenerator(base: UnreachableReply(), motion: motion),
            motion: motion, replyTurnObserver: motion)
        let turn = Task { await playback.viewModel.submitTypedText("質問") }
        let observed = await playback.infrastructure.waitUntil {
            let texts = await playback.speaker.texts
            if !texts.isEmpty { return true }
            if case .failed = playback.viewModel.viewState.phase { return true }
            return false
        }
        let texts = await playback.speaker.texts
        XCTAssertTrue(observed)
        XCTAssertEqual(texts, [ConversationFailureGuidance.unreachable])
        XCTAssertEqual(motion.begins.count, 1)
        XCTAssertEqual(motion.cancellations.count, 1)
        XCTAssertTrue(motion.reservations.isEmpty)
        await playback.speaker.complete()
        await turn.value
        XCTAssertEqual(motion.begins.count, 1)
        XCTAssertEqual(motion.cancellations.count, 1)
        XCTAssertEqual(playback.viewModel.viewState.phase, .failed(.modelUnreachable))
        await playback.viewModel.shutdown()
    }

    func testTypedAndVoiceWaitForGenerationAndAllSentences() async {
        for (voice, resumes) in [(false, false), (false, true), (true, true)] {
            let harness = PlaybackIntegrationHarness()
            let run: Task<Void, Never>
            if voice {
                run = await harness.beginVoiceTurn()
            } else {
                if resumes { await harness.viewModel.startConversation() }
                run = Task { await harness.viewModel.submitTypedText("二文で答えて") }
            }
            await harness.reply.waitUntilRequested()
            let requestWasVoice = await harness.reply.lastRequestWasVoice
            XCTAssertEqual(requestWasVoice, voice, "Only a spoken request can control the device volume")
            await harness.reply.yield("こんにちは。元")
            await harness.speaker.waitUntilCallCount(1)
            XCTAssertEqual(harness.viewModel.viewState.phase, .thinking, "Enqueued speech has not started")
            await harness.speaker.emit(.started)
            await harness.waitForPhase(.speaking)
            let startsDuringFirst = await harness.recognizer.startCount
            XCTAssertEqual(startsDuringFirst, resumes ? 1 : 0)
            await harness.reply.yield("こんにちは。元気です。")
            await harness.waitForState { $0.caption == "こんにちは。元気です。" }
            await harness.speaker.complete()
            await harness.waitForState { $0.mouthPose == .closed }
            XCTAssertEqual(harness.viewModel.viewState.phase, .speaking)
            let startsDuringGeneration = await harness.recognizer.startCount
            XCTAssertEqual(startsDuringGeneration, startsDuringFirst)
            await harness.reply.finish()
            await harness.speaker.waitUntilCallCount(2)
            await harness.speaker.emit(.started)
            await harness.waitForPhase(.speaking)
            await harness.speaker.complete()
            await run.value
            let startsAfter = await harness.recognizer.startCount
            XCTAssertEqual(startsAfter, resumes ? 2 : 0)
            XCTAssertEqual(harness.viewModel.viewState.phase, resumes ? .listening : .paused)
            let texts = await harness.speaker.texts
            XCTAssertEqual(texts, ["こんにちは。", "元気です。"])
            XCTAssertEqual(harness.traces.events.last?.outcome, .success)
            await harness.viewModel.shutdown()
        }
    }

    func testBackgroundAndRouteChangeCancelEarlySpeechAndRejectLateEvents() async {
        for routeChange in [false, true] {
            let harness = PlaybackIntegrationHarness()
            let run = await harness.beginVoiceTurn()
            await harness.reply.waitUntilRequested()
            await harness.reply.yield("最初。続き")
            await harness.speaker.waitUntilCallCount(1)
            await harness.speaker.emit(.started)
            await harness.waitForPhase(.speaking)
            if routeChange { await harness.viewModel.handleAudioSessionEvent(.routeChanged) }
            else { await harness.viewModel.sceneBecameInactive() }
            await run.value
            let pausedCaption = harness.viewModel.viewState.caption
            await harness.reply.yield("古い字幕。続き")
            await harness.reply.finish()
            await harness.speaker.emit(.willSpeak(range: 0..<1), run: 0)
            await harness.speaker.complete(run: 0)
            XCTAssertEqual(harness.viewModel.viewState.phase, .paused)
            XCTAssertEqual(harness.viewModel.viewState.caption, pausedCaption)
            XCTAssertEqual(harness.viewModel.viewState.mouthPose, .closed)
            let starts = await harness.recognizer.startCount
            XCTAssertEqual(starts, 1)
            let texts = await harness.speaker.texts
            XCTAssertEqual(texts, ["最初。"])
            await harness.viewModel.shutdown()
        }
    }

    func testSpeechFailureKeepsSpeechErrorAndClosesMouth() async {
        let harness = PlaybackIntegrationHarness()
        let run = Task { await harness.viewModel.submitTypedText("質問") }
        await harness.reply.waitUntilRequested()
        await harness.reply.yield("最初。続き")
        await harness.speaker.waitUntilCallCount(1)
        await harness.speaker.emit(.started)
        await harness.waitForPhase(.speaking)
        await harness.speaker.finish(throwing: ConversationServiceError.speechSynthesisFailed)
        await run.value
        XCTAssertEqual(harness.viewModel.viewState.errorMessage,
                       ConversationErrorPresentation(.speechSynthesisFailed).message)
        XCTAssertEqual(harness.viewModel.viewState.mouthPose, .closed)
        let resets = await harness.reply.resetCount
        XCTAssertEqual(resets, 0)
        await harness.viewModel.shutdown()
    }
}
