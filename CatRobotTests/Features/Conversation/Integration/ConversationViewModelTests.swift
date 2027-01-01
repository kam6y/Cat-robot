import XCTest
@testable import CatRobot

@MainActor
final class ConversationViewModelTests: XCTestCase {
    private func volumeHarness(_ value: String, device: DeviceActionRecorder) -> ConversationHarness {
        let response = "CAROT_ACTIONS\n{\"volume\":\(value)}\nこれくらいでどうかな？"
        let server = FakeHermesServer(runs: [hermesAccepted("r")],
                                      polls: ["r": [hermesRun("r", "completed", output: response)]])
        let service = HermesConversationService(connection: {
            HermesConnection(endpoint: URL(string: "https://hermes.test/")!, credential: .init(apiKey: "fake"))
        }, transport: server, records: InMemoryHermesSessionRecordStore(), clock: SteppingHermesClock(),
           deviceActions: device.perform)
        return ConversationHarness(replyOverride: service)
    }

    func testFailureSpeaksLocalGuidanceAndListens() async {
        for (value, calls) in [(#"{"steps":30}"#, 0), (#"{"steps":"2"}"#, 0), (#"{"steps":1}"#, 1)] {
            let device = DeviceActionRecorder(.init(volume: .unavailable))
            let h = volumeHarness(value, device: device)
            await h.completeTurn("音量を上げて", at: 0)
            let plans = await device.plans
            let spoken = await h.speaker.texts.joined()
            XCTAssertEqual(plans.count, calls)
            XCTAssertTrue(spoken.contains(calls == 0 ? "もう一度" : "リモコン"), spoken)
            XCTAssertFalse(spoken.contains("これくらい"))
            XCTAssertEqual(h.sut.viewState.phase, .listening)
            await h.sut.shutdown()
        }
    }

    func testRouteChangeWhileAdjustingDiscardsSpeechAndPauses() async {
        let gate = ConversationTestGate()
        let device = DeviceActionRecorder(.init(volume: .changed), gate: gate)
        let h = volumeHarness(#"{"steps":1}"#, device: device)
        let turn = Task { await h.completeTurn("音量を上げて", at: 0) }
        let waiting = await pollUntil { await !device.plans.isEmpty }
        XCTAssertTrue(waiting)
        let pause = Task { await h.sut.handleAudioSessionEvent(.routeChanged) }
        let cancelled = await pollUntil { await device.didCancel }
        await gate.open()
        await pause.value
        await turn.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(h.sut.viewState.phase, .paused)
        let speech = await h.speaker.texts
        XCTAssertTrue(speech.isEmpty)
        await h.sut.shutdown()
    }
    func testTypedFillerIsSubmittedAndEmptyTypedInputIsNot() async {
        let harness = ConversationHarness()
        harness.attention.isFacingScreen = false
        await harness.sut.startConversation()
        await harness.sut.submitTypedText("   ")
        await harness.sut.submitTypedText("えっと")
        let prompts = await harness.reply.prompts
        XCTAssertEqual(prompts, ["えっと"])
        await harness.sut.shutdown()
    }

    func testWakePhraseAloneAcknowledgesLocallyAndOpensFollowUpWindow() async {
        let h = ConversationHarness()
        h.attention.isFacingScreen = false
        await h.completeTurn("ねこちゃん。", at: 0)
        let wake = await h.speaker.texts
        let before = await h.reply.prompts
        XCTAssertEqual(wake, ["なあに？"])
        XCTAssertTrue(before.isEmpty)
        await h.completeTurn("明日の天気は？", at: 25)
        await h.completeTurn("もう一度", at: 56)
        let replies = await h.reply.prompts
        XCTAssertEqual(replies, ["明日の天気は？"])
        await h.sut.shutdown()
    }

    func testMatchingPhraseWithQuestionSendsOnlyThatUtterance() async {
        let h = ConversationHarness()
        h.attention.isFacingScreen = false
        await h.completeTurn("猫ちゃんねるを見た", at: 0)
        await h.completeTurn("明日の天気は？ 猫ちゃん", at: 1)
        let replies = await h.reply.prompts
        XCTAssertEqual(replies, ["明日の天気は？ 猫ちゃん"])
        await h.sut.shutdown()
    }

    func testInitiallyZeroOutputVolumeWarnsWithoutPausingCapture() async {
        let harness = ConversationHarness()
        await harness.audio.setOutputVolume(0)

        await harness.sut.startConversation()

        let warned = await harness.waitUntil {
            harness.sut.viewState.statusChips.map(\.title) == ["聞き取り中", "音量が0です"]
        }
        XCTAssertTrue(warned, "Starting with zero output volume must show the warning without waiting for a volume change")
        XCTAssertEqual(harness.sut.viewState.phase, .listening)
        let starts = await harness.recognizer.startCount
        XCTAssertEqual(starts, 1, "A warning must not restart capture")
        await harness.sut.shutdown()
    }

    func testOutputVolumeChangesOnlyUpdateTheWarning() async {
        let harness = ConversationHarness()
        await harness.sut.startConversation()
        for (volume, expectedMuted): (Float, Bool) in [(0, true), (.leastNonzeroMagnitude, false), (0, true), (1, false)] {
            await harness.audio.setOutputVolume(volume)
            harness.audio.emit(.outputVolumeChanged)
            let updated = await harness.waitUntil { harness.sut.viewState.isAudioOutputMuted == expectedMuted }
            XCTAssertTrue(updated, "volume=\(volume)")
            XCTAssertEqual(harness.sut.viewState.phase, .listening)
        }
        let starts = await harness.recognizer.startCount
        let activations = await harness.audio.activateCount
        let deactivations = await harness.audio.deactivateCount
        let stops = await harness.speaker.stopCount
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(deactivations, 0)
        XCTAssertEqual(stops, 0)
        await harness.sut.shutdown()
    }

    func testVolumeWarningAlsoTracksChangesDuringATypedReply() async {
        let harness = ConversationHarness(speakerAutomaticallyFinishes: false)
        let turn = Task { await harness.sut.submitTypedText("こんにちは") }
        await harness.speaker.waitUntilTextCount(1)
        await harness.speaker.yield(.started)
        await harness.audio.setOutputVolume(0)
        harness.audio.emit(.outputVolumeChanged)
        let warned = await harness.waitUntil { harness.sut.viewState.isAudioOutputMuted }
        XCTAssertTrue(warned)
        XCTAssertEqual(harness.sut.viewState.phase, .speaking)
        await harness.speaker.yield(.finished)
        await harness.speaker.finish()
        await turn.value
        XCTAssertTrue(harness.sut.viewState.statusChips.contains(.audioOutputMuted))
        await harness.sut.shutdown()
    }

    func testShutdownRejectsALateVolumeRead() async {
        let gate = ConversationTestGate()
        let harness = ConversationHarness(audioVolumeReadGate: gate)
        await harness.audio.setOutputVolume(0)
        await harness.sut.startConversation()
        let reading = await harness.waitUntil { await harness.audio.volumeReadCount > 0 }
        XCTAssertTrue(reading)
        let shutdown = Task { await harness.sut.shutdown() }
        let paused = await harness.waitUntil { harness.sut.viewState.phase == .paused }
        XCTAssertTrue(paused)
        await gate.open()
        await shutdown.value
        XCTAssertFalse(harness.sut.viewState.isAudioOutputMuted)
    }

    func testTapPauseMarksUserPausedAndVoiceResumeClearsIt() async {
        let h = ConversationHarness()
        await h.sut.startConversation()
        XCTAssertFalse(h.sut.viewState.isAwaitingTapToResume)
        await h.sut.toggleListening()
        XCTAssertEqual(h.sut.viewState.phase, .paused)
        XCTAssertTrue(h.sut.viewState.isAwaitingTapToResume)
        XCTAssertEqual(h.sut.viewState.statusChips, [.paused])
        await h.sut.toggleListening()
        XCTAssertEqual(h.sut.viewState.phase, .listening)
        XCTAssertFalse(h.sut.viewState.isAwaitingTapToResume)
        let starts = await h.recognizer.startCount
        XCTAssertEqual(starts, 2)
        await h.sut.shutdown()
    }

    func testAudioPauseWaitsForATapThenListensToANewCapture() async {
        for event in [AudioSessionEvent.interruptionBegan, .routeChanged] {
            let h = ConversationHarness()
            await h.sut.startConversation()
            await h.sut.handleAudioSessionEvent(event)
            XCTAssertEqual(h.sut.viewState.phase, .paused)
            XCTAssertTrue(h.sut.viewState.isAwaitingTapToResume)
            XCTAssertEqual(h.sut.viewState.statusChips, [.paused])
            await h.sut.handleAudioSessionEvent(.interruptionEnded(shouldResume: true))
            XCTAssertTrue(h.sut.viewState.isAwaitingTapToResume)
            let startsBeforeTap = await h.recognizer.startCount
            XCTAssertEqual(startsBeforeTap, 1)
            await h.sut.toggleListening()
            XCTAssertEqual(h.sut.viewState.phase, .listening)
            XCTAssertFalse(h.sut.viewState.isAwaitingTapToResume)
            let startsAfterTap = await h.recognizer.startCount
            XCTAssertEqual(startsAfterTap, 2)
            await h.recognizer.emit(.provisional("聞こえる？"))
            let heard = await h.waitUntil { h.sut.viewState.provisionalTranscript == "聞こえる？" }
            XCTAssertTrue(heard)
            await h.sut.shutdown()
        }
    }

    func testSystemPausesClearTheUserPausePresentation() async {
        for operation in ["scene", "newConversation", "shutdown"] {
            let h = ConversationHarness()
            await h.sut.startConversation()
            await h.sut.toggleListening()
            XCTAssertTrue(h.sut.viewState.isAwaitingTapToResume, operation)
            switch operation {
            case "scene": await h.sut.sceneBecameInactive()
            case "newConversation": await h.sut.startNewConversation()
            default: await h.sut.shutdown()
            }
            XCTAssertFalse(h.sut.viewState.isAwaitingTapToResume, operation)
            XCTAssertFalse(h.sut.viewState.showsTapToResume, operation)
            await h.sut.shutdown()
        }
    }

    func testSceneInvalidationClearsUserPauseSynchronously() async {
        let h = ConversationHarness()
        await h.sut.startConversation()
        await h.sut.toggleListening()
        XCTAssertTrue(h.sut.viewState.isAwaitingTapToResume)
        h.sut.invalidateForSceneInactivity()
        XCTAssertFalse(h.sut.viewState.isAwaitingTapToResume)
        await h.sut.sceneBecameInactive()
        await h.sut.shutdown()
    }

    func testTypedTurnDuringUserPauseReturnsToUserPause() async {
        let h = ConversationHarness(replySnapshots: nil)
        await h.sut.startConversation()
        await h.sut.toggleListening()
        let turn = Task { await h.sut.submitTypedText("文字で質問するよ") }
        await h.reply.waitUntilPromptCount(1)
        XCTAssertEqual(h.sut.viewState.phase, .thinking)
        XCTAssertTrue(h.sut.viewState.isAwaitingTapToResume)
        XCTAssertFalse(h.sut.viewState.showsTapToResume)
        await h.reply.yield("わかったよ")
        await h.reply.finish()
        await turn.value
        XCTAssertEqual(h.sut.viewState.caption, "わかったよ")
        XCTAssertEqual(h.sut.viewState.phase, .paused)
        XCTAssertTrue(h.sut.viewState.isAwaitingTapToResume)
        let starts = await h.recognizer.startCount
        XCTAssertEqual(starts, 1, "文字だけの返答ではマイクを勝手に再開しない")
        await h.sut.shutdown()
    }

    func testTypedFailureClearsUserPauseReason() async {
        let h = ConversationHarness(replySnapshots: nil)
        await h.sut.startConversation()
        await h.sut.toggleListening()
        let turn = Task { await h.sut.submitTypedText("文字で質問するよ") }
        await h.reply.waitUntilPromptCount(1)
        await h.reply.fail(.modelGenerationFailed)
        await turn.value
        XCTAssertEqual(h.sut.viewState.phase, .failed(.modelGenerationFailed))
        XCTAssertFalse(h.sut.viewState.isAwaitingTapToResume)
        XCTAssertFalse(h.sut.viewState.showsTapToResume)
        await h.sut.shutdown()
    }

    func testFacingTurnReplacesCumulativeCaptionSpeaksFinalAndResumesOnce() async {
        let harness = ConversationHarness(replySnapshots: ["やあ", "やあ、元気だよ"])
        harness.attention.isFacingScreen = true
        await harness.sut.startConversation()

        await harness.emitCompletedUtterance("元気？", at: 0)

        let replyPrompts = await harness.reply.prompts
        let spokenTexts = await harness.speaker.texts
        let startCount = await harness.recognizer.startCount

        XCTAssertEqual(replyPrompts, ["元気？"])
        XCTAssertEqual(spokenTexts, ["やあ、元気だよ"])
        XCTAssertEqual(harness.sut.viewState.caption, "やあ、元気だよ")
        XCTAssertEqual(harness.sut.viewState.phase, .listening)
        XCTAssertEqual(startCount, 2)
    }

    func testEngagedFollowUpNeedsNoNewAddressCue() async {
        let harness = ConversationHarness()
        harness.attention.isFacingScreen = true
        await harness.completeTurn("質問", at: 0)
        harness.attention.isFacingScreen = false
        await harness.completeTurn("もう少し教えて", at: 10)

        let replyPrompts = await harness.reply.prompts

        XCTAssertEqual(replyPrompts, ["質問", "もう少し教えて"])
    }

    func testUnrelatedSpeechReturnsToListeningWithoutReply() async {
        let harness = ConversationHarness()
        harness.attention.isFacingScreen = false
        await harness.completeUnengagedTurn("テレビ消した？", at: 0)

        let replyPrompts = await harness.reply.prompts
        let speakerTexts = await harness.speaker.texts
        XCTAssertTrue(replyPrompts.isEmpty)
        XCTAssertTrue(speakerTexts.isEmpty)
        XCTAssertEqual(harness.sut.viewState.phase, .listening)
    }

    func testAudioActivatesBeforeRouteBoundRecognizerPreparation() async {
        let harness = ConversationHarness()

        await harness.sut.startConversation()

        let calls = harness.calls.values
        XCTAssertLessThan(
            calls.firstIndex(of: .activateAudio)!,
            calls.firstIndex(of: .prepareRecognizer)!
        )
    }

    func testConcurrentStartsCoalesceAndInactivePreflightCannotPublishListening() async {
        let permissionGate = ConversationTestGate()
        let harness = ConversationHarness(permissionGate: permissionGate)
        let first = Task { await harness.sut.startConversation() }
        let second = Task { await harness.sut.startConversation() }
        await permissionGate.waitUntilEntered()

        let inactive = Task { await harness.sut.sceneBecameInactive() }
        await permissionGate.open()
        await first.value
        await second.value
        await inactive.value

        let requestCount = await harness.microphone.requestCount
        let recognizerStarts = await harness.recognizer.startCount
        let audioActivations = await harness.audio.activateCount
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(recognizerStarts, 0)
        XCTAssertEqual(audioActivations, 0)
        XCTAssertEqual(harness.sut.viewState.phase, .paused)
    }

    func testInactiveDuringRouteBoundPreparationCannotStartCaptureAfterLateCompletion() async {
        let prepareGate = ConversationTestGate()
        let harness = ConversationHarness(recognizerPrepareGate: prepareGate)
        let start = Task { await harness.sut.startConversation() }
        await prepareGate.waitUntilEntered()

        let audioWasActive = await harness.audio.isActive
        let captureStartsBeforeInactive = await harness.recognizer.startCount
        XCTAssertTrue(audioWasActive)
        XCTAssertEqual(captureStartsBeforeInactive, 0)

        let inactive = Task { await harness.sut.sceneBecameInactive() }
        let didPublishPause = await harness.waitUntil {
            harness.sut.viewState.phase == .paused
        }
        XCTAssertTrue(didPublishPause)
        await prepareGate.open()
        await start.value
        await inactive.value

        let captureStarts = await harness.recognizer.startCount
        let recognizerStops = await harness.recognizer.stopCount
        let audioIsActive = await harness.audio.isActive
        XCTAssertEqual(captureStarts, 0)
        XCTAssertEqual(recognizerStops, 1)
        XCTAssertFalse(audioIsActive)
        XCTAssertEqual(harness.sut.viewState.phase, .paused)
    }

    func testPauseDuringReplyStreamingIgnoresLateSnapshotAndDoesNotSpeakOrRestart() async {
        let harness = ConversationHarness(replySnapshots: nil)
        await harness.sut.startConversation()
        let turn = Task { await harness.emitCompletedUtterance("ねこ、質問", at: 0) }
        await harness.reply.waitUntilPromptCount(1)
        await harness.reply.yield("途中")
        let didPublishFirstSnapshot = await harness.waitUntil {
            harness.sut.viewState.caption == "途中"
        }
        XCTAssertTrue(didPublishFirstSnapshot)

        await harness.sut.toggleListening()
        await harness.reply.yield("古い返事")
        await harness.reply.finish()
        await turn.value

        let spokenTexts = await harness.speaker.texts
        let recognizerStarts = await harness.recognizer.startCount
        XCTAssertEqual(harness.sut.viewState.phase, .paused)
        XCTAssertEqual(harness.sut.viewState.caption, "途中")
        XCTAssertTrue(spokenTexts.isEmpty)
        XCTAssertEqual(recognizerStarts, 1)
    }

    func testBackgroundDuringSpeechIgnoresLateFinishClearsEngagementAndDoesNotRestart() async {
        let harness = ConversationHarness(
            speakerAutomaticallyFinishes: false
        )
        harness.attention.isFacingScreen = true
        await harness.sut.startConversation()
        let turn = Task { await harness.emitCompletedUtterance("ねこ、質問", at: 0) }
        await harness.speaker.waitUntilTextCount(1)
        await harness.speaker.yield(.started)

        await harness.sut.sceneBecameInactive()
        await harness.speaker.yield(.finished)
        await harness.speaker.finish()
        await turn.value

        let recognizerStartsBeforeResume = await harness.recognizer.startCount
        XCTAssertEqual(recognizerStartsBeforeResume, 1)
        XCTAssertEqual(harness.sut.viewState.phase, .paused)

        harness.attention.isFacingScreen = false
        harness.now.set(2)
        await harness.sut.toggleListening()
        await harness.emitCompletedUtterance("続けて", at: 2)

    }

    func testStopTailIsFoldedIntoCurrentUtteranceExactlyOnceAndNeverStartsSecondTurn() async {
        let harness = ConversationHarness(
            recognizerTail: .finalized("元気？")
        )
        harness.attention.isFacingScreen = true
        await harness.sut.startConversation()

        await harness.emitCompletedUtterance("猫ちゃん、", at: 0)
        for _ in 0..<20 { await Task.yield() }

        let replyPrompts = await harness.reply.prompts

        XCTAssertEqual(replyPrompts, ["猫ちゃん、元気？"])

    }

    func testRapidPauseResumeWaitsForOldStopAndIgnoresOldCaptureCallback() async {
        let stopGate = ConversationTestGate()
        let harness = ConversationHarness(recognizerStopGate: stopGate)
        await harness.sut.startConversation()

        let pause = Task { await harness.sut.sceneBecameInactive() }
        await stopGate.waitUntilEntered()
        let resume = Task { await harness.sut.toggleListening() }
        await harness.recognizer.emit(.provisional("古い音声"), capture: 0)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotEqual(harness.sut.viewState.provisionalTranscript, "古い音声")
        let startsDuringOldStop = await harness.recognizer.startCount
        let preparesDuringOldStop = await harness.recognizer.prepareCount
        let activationsDuringOldStop = await harness.audio.activateCount
        let oldCaptureStillRunning = await harness.recognizer.isRunning
        XCTAssertEqual(startsDuringOldStop, 1)
        XCTAssertEqual(preparesDuringOldStop, 1)
        XCTAssertEqual(activationsDuringOldStop, 1)
        XCTAssertTrue(oldCaptureStillRunning)

        await stopGate.open()
        await pause.value
        await resume.value

        let recognizerStarts = await harness.recognizer.startCount
        let audioActivations = await harness.audio.activateCount
        let audioIsActive = await harness.audio.isActive
        let newCaptureIsRunning = await harness.recognizer.isRunning
        let calls = harness.calls.values
        let activationIndices = calls.indices.filter { calls[$0] == .activateAudio }
        let deactivationIndices = calls.indices.filter { calls[$0] == .deactivateAudio }
        let preparationIndices = calls.indices.filter { calls[$0] == .prepareRecognizer }
        let startIndices = calls.indices.filter { calls[$0] == .startRecognizer }
        XCTAssertEqual(recognizerStarts, 2)
        XCTAssertEqual(audioActivations, 2)
        XCTAssertTrue(audioIsActive)
        XCTAssertTrue(newCaptureIsRunning)
        XCTAssertEqual(activationIndices.count, 2)
        XCTAssertEqual(deactivationIndices.count, 1)
        XCTAssertEqual(preparationIndices.count, 2)
        XCTAssertEqual(startIndices.count, 2)
        XCTAssertLessThan(deactivationIndices[0], activationIndices[1])
        XCTAssertLessThan(activationIndices[1], preparationIndices[1])
        XCTAssertLessThan(preparationIndices[1], startIndices[1])
        XCTAssertEqual(harness.sut.viewState.phase, .listening)
    }

    func testLaterInactiveSupersedesResumeQueuedBehindExistingStop() async {
        let stopGate = ConversationTestGate()
        let harness = ConversationHarness(recognizerStopGate: stopGate)
        await harness.sut.startConversation()

        let firstInactive = Task { await harness.sut.sceneBecameInactive() }
        await stopGate.waitUntilEntered()
        let queuedResume = Task { await harness.sut.toggleListening() }
        for _ in 0..<20 { await Task.yield() }
        let laterInactive = Task { await harness.sut.sceneBecameInactive() }
        for _ in 0..<20 { await Task.yield() }

        await stopGate.open()
        await firstInactive.value
        await queuedResume.value
        await laterInactive.value

        let captureStarts = await harness.recognizer.startCount
        let audioActivations = await harness.audio.activateCount
        let audioIsActive = await harness.audio.isActive
        let permissionRequests = await harness.microphone.requestCount
        let availabilityChecks = await harness.modelAvailability.checkCount
        let speakerPreparations = await harness.speaker.prepareCount
        XCTAssertEqual(captureStarts, 1)
        XCTAssertEqual(audioActivations, 1)
        XCTAssertEqual(permissionRequests, 1)
        XCTAssertEqual(availabilityChecks, 1)
        XCTAssertEqual(speakerPreparations, 1)
        XCTAssertFalse(audioIsActive)
        XCTAssertEqual(harness.sut.viewState.phase, .paused)
    }

    func testInactiveAfterCleanupCompletionStillSupersedesQueuedResume() async {
        let stopGate = ConversationTestGate()
        let harness = ConversationHarness(recognizerStopGate: stopGate)
        await harness.sut.startConversation()

        let firstInactive = Task { await harness.sut.sceneBecameInactive() }
        await stopGate.waitUntilEntered()
        let queuedResume = Task(priority: .background) {
            await harness.sut.startConversation()
        }
        for _ in 0..<20 { await Task.yield() }

        await stopGate.open()
        await firstInactive.value
        await harness.sut.sceneBecameInactive()
        await queuedResume.value

        let captureStarts = await harness.recognizer.startCount
        let permissionRequests = await harness.microphone.requestCount
        let audioActivations = await harness.audio.activateCount
        let audioIsActive = await harness.audio.isActive
        XCTAssertEqual(captureStarts, 1)
        // The resumed task may recheck permission before the later inactive
        // intent arrives. That completed check cannot be undone; capture and
        // audio activation must still remain stopped (asserted below).
        XCTAssertTrue((1...2).contains(permissionRequests))
        XCTAssertEqual(audioActivations, 1)
        XCTAssertFalse(audioIsActive)
        XCTAssertEqual(harness.sut.viewState.phase, .paused)
    }

    func testDuplicateInactiveAndInterruptionEventsTeardownOnlyOnce() async {
        let harness = ConversationHarness()
        await harness.sut.startConversation()

        async let inactive: Void = harness.sut.sceneBecameInactive()
        async let duplicate: Void = harness.sut.handleAudioSessionEvent(.interruptionBegan)
        _ = await (inactive, duplicate)

        let recognizerStops = await harness.recognizer.stopCount
        let speakerStops = await harness.speaker.stopCount
        let audioDeactivations = await harness.audio.deactivateCount
        XCTAssertEqual(recognizerStops, 1)
        XCTAssertEqual(speakerStops, 1)
        XCTAssertEqual(audioDeactivations, 1)
        XCTAssertEqual(harness.sut.viewState.phase, .paused)
    }

    func testContinuousActivityCannotDeferTwentySecondHardDeadline() async {
        let harness = ConversationHarness()
        await harness.sut.startConversation()
        await harness.emit(.finalized("ねこ、長い質問"), at: 0)
        await harness.emit(.provisional("ねこ、長い質問の途中"), at: 19)

        await harness.emit(.provisional("ねこ、まだ話している"), at: 20)
        let didRoute = await harness.waitUntil {
            await harness.reply.prompts.count == 1
        }

        let replyPrompts = await harness.reply.prompts
        XCTAssertTrue(didRoute)
        XCTAssertEqual(replyPrompts, ["ねこ、長い質問"])
    }

    func testProvisionalOnlyHardExpiryDoesNotStealNextFinalSilenceTimer() async {
        let harness = ConversationHarness()
        await harness.sut.startConversation()
        await harness.emit(.provisional("テレビの音"), at: 0)

        harness.now.set(20)
        await harness.sut.flushSegmentation(at: 20)
        await harness.emit(.finalized("ねこ、質問"), at: 21)
        for _ in 0..<20 { await Task.yield() }
        let promptsBeforeSilence = await harness.reply.prompts
        XCTAssertTrue(promptsBeforeSilence.isEmpty)

        harness.now.set(22.2)
        let didRoute = await harness.waitUntil(timeout: .seconds(2)) {
            await harness.reply.prompts == ["ねこ、質問"]
        }

        XCTAssertTrue(didRoute)
    }

    func testEmptyReplySpeaksGuidanceAndShowsRecoveryWithoutEngagement() async {
        let harness = ConversationHarness(replySnapshots: ["", "   "])
        await harness.completeTurn("ねこ、質問", at: 0)

        let speakerTexts = await harness.speaker.texts
        XCTAssertEqual(speakerTexts, [ConversationFailureGuidance.generationFailed], "空の返答は読み上げず、定型文だけを話す")
        XCTAssertEqual(harness.sut.viewState.phase, .failed(.modelGenerationFailed))
        XCTAssertEqual(harness.sut.viewState.recoveries.map(\.action), [.retry, .showTypedInput])
    }

    func testSpeechFailureIsVisibleAndDoesNotResumeCapture() async {
        let harness = ConversationHarness(speakerError: .speechSynthesisFailed)
        await harness.completeTurn("ねこ、質問", at: 0)

        let recognizerStarts = await harness.recognizer.startCount
        XCTAssertEqual(harness.sut.viewState.phase, .failed(.speechSynthesisFailed))
        XCTAssertEqual(recognizerStarts, 1)
    }

    func testCurrentSpeechCancellationIsVisibleAndDoesNotResumeCapture() async {
        let harness = ConversationHarness(speakerAutomaticallyFinishes: false)
        await harness.sut.startConversation()
        let turn = Task { await harness.emitCompletedUtterance("ねこ、質問", at: 0) }
        await harness.speaker.waitUntilTextCount(1)

        await harness.speaker.yield(.cancelled)
        await harness.speaker.finish()
        await turn.value

        let recognizerStarts = await harness.recognizer.startCount
        XCTAssertEqual(harness.sut.viewState.phase, .failed(.speechSynthesisFailed))
        XCTAssertEqual(harness.sut.viewState.recoveries.map(\.action), [.retry])
        XCTAssertEqual(recognizerStarts, 1)
    }

    func testSpeechStreamEndingWithoutFinishedEventIsVisibleAndDoesNotResumeCapture() async {
        let harness = ConversationHarness(speakerAutomaticallyFinishes: false)
        await harness.sut.startConversation()
        let turn = Task { await harness.emitCompletedUtterance("ねこ、質問", at: 0) }
        await harness.speaker.waitUntilTextCount(1)

        await harness.speaker.finish()
        await turn.value

        let recognizerStarts = await harness.recognizer.startCount
        XCTAssertEqual(harness.sut.viewState.phase, .failed(.speechSynthesisFailed))
        XCTAssertEqual(harness.sut.viewState.recoveries.map(\.action), [.retry])
        XCTAssertEqual(recognizerStarts, 1)
    }

    func testVoiceReplyOpensMouthOnSentenceStartAndClosesAfterFinish() async {
        let harness = ConversationHarness(speakerAutomaticallyFinishes: false)
        await harness.sut.startConversation()
        let turn = Task { await harness.emitCompletedUtterance("猫ちゃん、こんにちは", at: 0) }
        await harness.speaker.waitUntilTextCount(1)

        await harness.speaker.yield(.started)
        let didShowWide = await harness.waitUntil {
            harness.sut.viewState.mouthPose == .wide
        }
        XCTAssertTrue(didShowWide)
        await harness.speaker.yield(.finished)
        await harness.speaker.finish()
        await turn.value

        XCTAssertEqual(harness.sut.viewState.mouthPose, .closed)
    }
}
