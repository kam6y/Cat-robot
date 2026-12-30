import XCTest
@testable import CatRobot

@MainActor
final class SentenceReplyPlaybackTests: XCTestCase {
    func testLateVolumeInstructionDropsUnplayedSuccessEvenAfterSynthesis() async throws {
        let final = "CAROT_ACTIONS\n{\"volume\":{\"steps\":1}}\n上げたよ。"
        let server = FakeHermesServer(runs: [hermesAccepted("r")],
            polls: ["r": [.gated("final", hermesRun("r", "completed", output: final))]],
            events: ["r": .lines([#"data: {"event":"message.delta","run_id":"r","delta":"うん。上げたよ。"}"#], holdOpen: true)])
        let connection = HermesConnection(endpoint: URL(string: "https://hermes.test")!, credential: .init(apiKey: "test"))
        let device = DeviceActionRecorder(.init(volume: .changed))
        let service = HermesConversationService(connection: { connection }, transport: server,
            records: InMemoryHermesSessionRecordStore(), deviceActions: device.perform)
        let player = ControlledPCMPlayer()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
            synthesize: { _, _ in SpeechPCM(samples: [0.25], sampleRate: 24_000) })
        var played = [String]()
        var prefetched = false
        var corrected = false
        speaker.onInput = { text, _ in played.append(text) }
        speaker.onSynthesis = { index, point in
            if index == 1 && point == "synthesisFinished" { prefetched = true }
        }
        let coordinator = ReplyPlaybackCoordinator(reply: service, speaker: speaker)
        let turn = Task {
            try await coordinator.run(prompt: "音量を上げて", trace: nil, isVoice: true) {
                if case .caption(let text) = $0, text.hasPrefix("音量はそのまま") { corrected = true }
            }
        }
        let ready = await pollUntil { prefetched && player.played.count == 1 }
        XCTAssertTrue(ready)
        await server.release("final")
        let heardCorrection = await pollUntil { corrected }
        XCTAssertTrue(heardCorrection)
        for index in 0..<4 {
            let started = await pollUntil { player.played.count > index }
            guard started else { break }
            player.complete(index)
            if played.last?.contains("頼んでくれる") == true { break }
        }
        let answer = try await turn.value
        XCTAssertEqual(played.joined(), "うん。" + answer)
        let plans = await device.plans
        XCTAssertTrue(plans.isEmpty)
    }

    func testHermesPlaysCompleteStreamedSentencesWhileTheFinalAnswerIsPending() async throws {
        try await checkHermesFirstSentence(final: "こんにちは。会えてよかった。", expected: ["こんにちは。", "会えてよかった。"])
    }

    func testHermesReadsTheCorrectedFinalAnswerAfterEarlySpeech() async throws {
        try await checkHermesFirstSentence(final: "こんばんは。", expected: ["こんにちは。", "会えてよかった。", "こんばんは。"])
    }

    private func checkHermesFirstSentence(final: String, expected: [String]) async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
            polls: ["run-1": [.gated("final", hermesRun("run-1", "completed", output: final))]],
            events: ["run-1": .lines([
                #"data: {"event":"message.delta","run_id":"another","delta":"別の返事。"}"#,
                #"data: {"event":"message.interim","run_id":"run-1","text":"処理中。"}"#,
                #"data: {"event":"message.delta","run_id":"run-1","delta":"こんに"}"#,
                #"data: {"event":"message.delta","run_id":"run-1","delta":"ちは。"}"#,
                #"data: {"event":"message.delta","run_id":"run-1","delta":"会えてよかった。"}"#
            ], holdOpen: true)])
        let connection = HermesConnection(endpoint: URL(string: "https://hermes.test")!, credential: .init(apiKey: "test"))
        let service = HermesConversationService(connection: { connection }, transport: server,
                                                records: InMemoryHermesSessionRecordStore())
        let player = TestPCMPlayer()
        let inputs = SynthesisInputs()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
            synthesize: { text, _ in
                await inputs.record(text)
                return SpeechPCM(samples: [0.25], sampleRate: 24_000)
            })
        let coordinator = ReplyPlaybackCoordinator(reply: service, speaker: speaker)
        var captions = [String]()
        let turn = Task {
            try await coordinator.run(prompt: "挨拶して", trace: nil) { if case .caption(let text) = $0 { captions.append(text) } }
        }
        await server.waitUntilBlocked("final")
        let playedEarly = await pollUntil { player.playCount == 2 }
        XCTAssertTrue(playedEarly, "both sentences should be audible before Hermes completes")
        let earlyInputs = await inputs.inputs
        XCTAssertEqual(earlyInputs, ["こんにちは。", "会えてよかった。"])
        XCTAssertFalse(captions.contains { $0.contains("処理中") || $0.contains("別の返事") })
        await server.release("final")
        let answer = try await turn.value
        let allInputs = await inputs.inputs
        XCTAssertEqual(answer, final)
        XCTAssertEqual(captions.last, final)
        XCTAssertEqual(allInputs, expected)
    }

    func testFirstSentenceSynthesisStartsBeforeGenerationCompletesButPlaybackWaitsForConfirmation() async throws {
        let synthesisStarted = expectation(description: "Prepare the completed first sentence while generation remains open")
        let reply = ControlledReply()
        let player = TestPCMPlayer()
        let inputs = SynthesisInputs()
        let sink = RecordingReplyTraceSink()
        let trace = ReplyTrace(sink: sink, now: { ProcessInfo.processInfo.systemUptime })
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
            synthesize: { text, _ in
                await inputs.record(text)
                synthesisStarted.fulfill()
                return SpeechPCM(samples: [0.25], sampleRate: 24_000)
            })
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let run = Task { try await sut.run(prompt: "挨拶して", trace: trace, onUpdate: { _ in }) }
        await reply.waitUntilRequested()
        await reply.yield("こんにちは。")
        await fulfillment(of: [synthesisStarted], timeout: 0.5)
        XCTAssertEqual(player.playCount, 0, "Preparation must not make unconfirmed text audible")
        await reply.finish()
        let response = try await run.value
        let synthesized = await inputs.inputs
        XCTAssertEqual(response, "こんにちは。")
        XCTAssertEqual(synthesized, ["こんにちは。"], "A matching prepared sentence must not be synthesized again")
        XCTAssertEqual(player.playCount, 1)
        XCTAssertEqual(sink.events.filter { $0.point == .preparationUsed }.count, 1)
        XCTAssertFalse(sink.events.contains { $0.point == .preparationDiscarded })
        XCTAssertFalse(sink.events.contains { $0.point == .synthesisStarted && $0.sentenceOrdinal == 0 })
        let committedAt = try XCTUnwrap(sink.events.first { $0.point == .speechEnqueued }?.at)
        let startedAt = try XCTUnwrap(sink.events.first { $0.point == .speechStarted }?.at)
        XCTAssertGreaterThanOrEqual(startedAt, committedAt)
    }

    func testFirstPreparationReusesTrimmedInputButAuditsConfirmedOriginal() async throws {
        let synthesisStarted = expectation(description: "Prepare before trailing whitespace arrives")
        let reply = ControlledReply()
        let player = TestPCMPlayer()
        let inputs = SynthesisInputs()
        var originals: [String] = []
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
            synthesize: { text, _ in
                await inputs.record(text)
                synthesisStarted.fulfill()
                return SpeechPCM(samples: [0.25], sampleRate: 24_000)
            })
        speaker.onInput = { original, _ in originals.append(original) }
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let run = Task { try await sut.run(prompt: "挨拶して", trace: nil, onUpdate: { _ in }) }
        await reply.waitUntilRequested()
        await reply.yield("こんにちは。")
        await fulfillment(of: [synthesisStarted], timeout: 0.5)
        XCTAssertTrue(originals.isEmpty, "Unconfirmed preparation is not a committed speech input")
        await reply.yield("こんにちは。 \n")
        await reply.finish()
        let response = try await run.value
        let synthesized = await inputs.inputs
        XCTAssertEqual(response, "こんにちは。 \n")
        XCTAssertEqual(originals, ["こんにちは。 \n"])
        XCTAssertEqual(synthesized, ["こんにちは。"])
        XCTAssertEqual(player.playCount, 1)
    }

    func testChangedCandidateCancelsAndDrainsBeforeSynthesisOfConfirmedText() async throws {
        let started = expectation(description: "Candidate inference entered")
        let cancelled = expectation(description: "Changed candidate is cancelled before it finishes")
        let gate = ConversationTestGate()
        let synthesis = PreparationSynthesisProbe(started: started, cancelled: cancelled, gate: gate)
        let reply = ControlledReply()
        let player = TestPCMPlayer()
        var audited: [String] = []
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
            synthesize: { try await synthesis.make($0, voice: $1) })
        speaker.onInput = { original, _ in audited.append(original) }
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: { _ in }) }
        await reply.waitUntilRequested()
        await reply.yield("仮の文。")
        await fulfillment(of: [started], timeout: 0.5)
        await reply.yield("確定した別の文。")
        await reply.finish()
        await fulfillment(of: [cancelled], timeout: 0.5)
        let beforeDrain = await synthesis.inputs
        XCTAssertEqual(beforeDrain, ["仮の文。"], "Final synthesis cannot overlap an uncooperative candidate")
        XCTAssertEqual(player.playCount, 0)
        await gate.open()
        let response = try await run.value
        let actual = await synthesis.inputs
        let maximumConcurrent = await synthesis.maximumConcurrent
        XCTAssertEqual(response, "確定した別の文。")
        XCTAssertEqual(actual, ["仮の文。", "確定した別の文。"])
        XCTAssertEqual(audited, ["確定した別の文。"])
        XCTAssertEqual(maximumConcurrent, 1)
        XCTAssertEqual(player.playCount, 1)
    }

    func testUnusedCandidateFailureDoesNotFailDifferentConfirmedSentence() async throws {
        let started = expectation(description: "Candidate fails while generation stays open")
        let synthesis = PreparationSynthesisProbe(started: started, failFirst: true)
        let reply = ControlledReply()
        let player = TestPCMPlayer()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
            synthesize: { try await synthesis.make($0, voice: $1) })
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: { _ in }) }
        await reply.waitUntilRequested()
        await reply.yield("仮の文。")
        await fulfillment(of: [started], timeout: 0.5)
        await reply.yield("別の確定文。")
        await reply.finish()
        let response = try await run.value
        let actual = await synthesis.inputs
        XCTAssertEqual(response, "別の確定文。")
        XCTAssertEqual(actual, ["仮の文。", "別の確定文。"])
        XCTAssertEqual(player.playCount, 1)
    }

    func testCancellationWaitsForCandidateInferenceAndNeverPlaysItsPCM() async throws {
        let started = expectation(description: "Candidate inference entered")
        let cancelled = expectation(description: "Cancellation reaches owned candidate task")
        let gate = ConversationTestGate()
        let synthesis = PreparationSynthesisProbe(started: started, cancelled: cancelled, gate: gate)
        let reply = ControlledReply()
        let player = TestPCMPlayer()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
            synthesize: { try await synthesis.make($0, voice: $1) })
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: { _ in }) }
        await reply.waitUntilRequested()
        await reply.yield("まだ確定していない文。")
        await fulfillment(of: [started], timeout: 0.5)
        var stopReturned = false
        let stop = Task { await sut.cancelAndWait(); stopReturned = true }
        await fulfillment(of: [cancelled], timeout: 0.5)
        XCTAssertFalse(stopReturned, "Stop must drain native inference even when cancellation is ignored")
        XCTAssertEqual(player.playCount, 0)
        await gate.open()
        await stop.value
        do { _ = try await run.value; XCTFail("Expected cancellation") }
        catch { XCTAssertEqual(error as? ConversationServiceError, .cancelled) }
        XCTAssertTrue(stopReturned)
        XCTAssertEqual(player.playCount, 0)
        let next = Task { try await sut.run(prompt: "次の質問", trace: nil, onUpdate: { _ in }) }
        await reply.waitUntilRequested(2)
        await reply.yield("新しい返答。")
        await reply.finish()
        let nextResponse = try await next.value
        let actual = await synthesis.inputs
        XCTAssertEqual(nextResponse, "新しい返答。")
        XCTAssertEqual(actual, ["まだ確定していない文。", "新しい返答。"])
        XCTAssertEqual(player.playCount, 1, "The next turn cannot play the cancelled candidate")
    }

    func testConfirmedOutputLimitIsCheckedBeforeTrimmingOnPreparationHit() async throws {
        let started = expectation(description: "Valid candidate is prepared")
        let reply = ControlledReply()
        let player = TestPCMPlayer()
        let inputs = SynthesisInputs()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { original in
            original.hasSuffix(" ") ? String(repeating: " ", count: 2_000) + "ハイ。" : "ハイ。"
        }, voice: { .f1 }, synthesize: { text, _ in
            await inputs.record(text)
            started.fulfill()
            return SpeechPCM(samples: [1], sampleRate: 24_000)
        })
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: { _ in }) }
        await reply.waitUntilRequested()
        await reply.yield("はい。")
        await fulfillment(of: [started], timeout: 0.5)
        await reply.yield("はい。 ")
        await reply.finish()
        do { _ = try await run.value; XCTFail("Confirmed normalization must not bypass the output limit") }
        catch { XCTAssertEqual(error as? ConversationServiceError, .speechSynthesisFailed) }
        let actual = await inputs.inputs
        XCTAssertEqual(actual, ["ハイ。"])
        XCTAssertEqual(player.playCount, 0)
    }

    func testGenerationFailureDiscardsReadyUnconfirmedPCMAndPreservesError() async throws {
        let started = expectation(description: "Candidate is synthesized before upstream fails")
        let reply = ControlledReply()
        let player = TestPCMPlayer()
        var audited: [String] = []
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 }, synthesize: { _, _ in
            started.fulfill()
            return SpeechPCM(samples: [1], sampleRate: 24_000)
        })
        speaker.onInput = { original, _ in audited.append(original) }
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: { _ in }) }
        await reply.waitUntilRequested()
        await reply.yield("未確定の返答。")
        await fulfillment(of: [started], timeout: 0.5)
        await reply.finish(throwing: ConversationServiceError.modelGenerationFailed)
        do { _ = try await run.value; XCTFail("Expected upstream failure") }
        catch { XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed) }
        XCTAssertTrue(audited.isEmpty)
        XCTAssertEqual(player.playCount, 0)
    }

    func testUnstableOrProtectedIncompletePrefixDoesNotStartPreparation() async throws {
        for (text, stable) in [("仮の返答。", false), ("「閉じない引用。", true),
                               ("https://example.test/?q=a!", true), ("`閉じないコード。", true)] {
            let reply = ControlledReply(stablePrefix: stable)
            let player = TestPCMPlayer()
            let inputs = SynthesisInputs()
            let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 }, synthesize: { text, _ in
                await inputs.record(text)
                return SpeechPCM(samples: [1], sampleRate: 24_000)
            })
            let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
            let updates = PlaybackUpdates()
            let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: updates.record) }
            await reply.waitUntilRequested()
            await reply.yield(text)
            await updates.waitForCaption(text)
            try await Task.sleep(for: SentenceReplyPlayback.preparationStableDelay * 2)
            let before = await inputs.inputs
            XCTAssertTrue(before.isEmpty, text)
            await reply.finish()
            let response = try await run.value
            XCTAssertEqual(response, text)
            XCTAssertEqual(player.playCount, 1)
        }
    }

    func testVoiceCaptureWaitsForLastSentenceAndCaptionStaysOriginal() async throws {
        let player = ControlledPCMPlayer()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 }, synthesize: { _, _ in SpeechPCM(samples: [0.1], sampleRate: 24_000) })
        let harness = PlaybackIntegrationHarness(sentenceSpeaker: speaker)
        let run = await harness.beginVoiceTurn()
        await harness.reply.waitUntilRequested()
        await harness.reply.yield("iPhoneです。Bluetoothです。最後。")
        await harness.reply.finish()
        await player.waitForCalls(1)
        player.complete(0); await player.waitForCalls(2)
        player.complete(1); await player.waitForCalls(3)
        let before = await harness.recognizer.startCount
        XCTAssertEqual(before, 1)
        XCTAssertEqual(harness.viewModel.viewState.caption, "iPhoneです。Bluetoothです。最後。")
        player.complete(2); await run.value
        let after = await harness.recognizer.startCount
        XCTAssertEqual(after, 2)
        XCTAssertEqual(harness.traces.events.filter { $0.point == .speechStarted }.compactMap(\.sentenceOrdinal), [0, 1, 2])
        await harness.viewModel.shutdown()
    }
    func testSentenceFailureAndCancellationCloseMouthAndRejectOldPlayerEvents() async {
        for failure in [false, true] {
            let player = ControlledPCMPlayer()
            let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
                synthesize: { _, _ in SpeechPCM(samples: [1], sampleRate: 24_000) })
            let harness = PlaybackIntegrationHarness(sentenceSpeaker: speaker)
            let run = Task { await harness.viewModel.submitTypedText("質問") }
            await harness.reply.waitUntilRequested()
            await harness.reply.yield("最初。続き")
            await player.waitForCalls(1)
            await robotDrain()
            XCTAssertEqual(harness.viewModel.viewState.mouthPose, .wide)
            if failure { player.fail(0) }
            else { await harness.viewModel.toggleListening() }
            await run.value
            XCTAssertEqual(harness.viewModel.viewState.mouthPose, .closed)
            XCTAssertEqual(harness.viewModel.viewState.phase, failure ? .failed(.speechSynthesisFailed) : .paused)
            let next = Task { await harness.viewModel.submitTypedText("次の質問") }
            await harness.reply.waitUntilRequested(2)
            player.emit(.started, index: 0)
            player.complete(0)
            await robotDrain()
            XCTAssertEqual(harness.viewModel.viewState.mouthPose, .closed)
            await harness.reply.yield("新しい返答。")
            await harness.reply.finish()
            await player.waitForCalls(2)
            await robotDrain()
            XCTAssertEqual(harness.viewModel.viewState.mouthPose, .wide, "New replies restart their own mouth sequence")
            player.emit(.finished, index: 0)
            await robotDrain()
            XCTAssertEqual(harness.viewModel.viewState.mouthPose, .wide)
            player.complete(1)
            await next.value
            XCTAssertEqual(harness.viewModel.viewState.mouthPose, .closed)
            await harness.viewModel.shutdown()
        }
    }

    func testGenerationFailureStopsPlaybackAndKeepsError() async throws {
        let reply = ControlledReply()
        let player = ControlledPCMPlayer()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 }, synthesize: { _, _ in SpeechPCM(samples: [1], sampleRate: 24_000) })
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: { _ in }) }
        await reply.waitUntilRequested(); await reply.yield("一文目。続き")
        await player.waitForCalls(1)
        await reply.finish(throwing: ConversationServiceError.modelGenerationFailed)
        do { _ = try await run.value; XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed) }
        XCTAssertGreaterThan(player.stops, 0)
    }
    func testGenerationFailureNeverSynthesizesUnfinishedTailAfterFirstSentence() async throws {
        for failure in [ConversationServiceError.modelGenerationFailed, .inputTooLong] {
            let reply = ControlledReply()
            let firstFinished = expectation(description: "First sentence has finished")
            var synthesized: [String] = []
            let speaker = SupertonicSentenceSpeaker(player: TestPCMPlayer(), prepare: {}, normalize: { $0 }, voice: { .f1 },
                synthesize: { _, _ in SpeechPCM(samples: [1], sampleRate: 24_000) })
            speaker.onInput = { _, spoken in synthesized.append(spoken) }
            let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
            let run = Task {
                try await sut.run(prompt: "質問", trace: nil) { update in
                    if case .sentenceFinished(ordinal: 0) = update { firstFinished.fulfill() }
                }
            }
            await reply.waitUntilRequested()
            await reply.yield("最初。未確定の末尾")
            await fulfillment(of: [firstFinished], timeout: 1)
            if failure == .inputTooLong {
                await reply.yield("最初。" + String(repeating: "未", count: 2001))
            } else {
                await reply.finish(throwing: failure)
            }
            do { _ = try await run.value; XCTFail("Expected generation failure") }
            catch { XCTAssertEqual(error as? ConversationServiceError, failure) }
            XCTAssertEqual(synthesized, ["最初。"], "A failed generation cannot finalize its unfinished tail")
        }
    }
    func testGenerationFailureStopsPlaybackWhileSentenceQueueIsFull() async throws {
        let reply = ControlledReply()
        let player = ControlledPCMPlayer()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 }, synthesize: { _, _ in SpeechPCM(samples: [1], sampleRate: 24_000) })
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let stopped = expectation(description: "Generation failure ends playback without draining queued audio")
        var received: ConversationServiceError?
        let run = Task {
            do { _ = try await sut.run(prompt: "質問", trace: nil, onUpdate: { _ in }); XCTFail("Expected failure") }
            catch { received = error as? ConversationServiceError }
            stopped.fulfill()
        }
        await reply.waitUntilRequested()
        await reply.yield("一文目。二文目。三文目。四文目。五文目。六文目。七文目。")
        await player.waitForCalls(1)
        await reply.finish(throwing: ConversationServiceError.modelGenerationFailed)
        await fulfillment(of: [stopped], timeout: 1)
        let stoppedBeforeCleanup = player.stops
        let failureBeforeCleanup = received
        await sut.cancelAndWait()
        await run.value
        XCTAssertGreaterThan(stoppedBeforeCleanup, 0)
        XCTAssertEqual(failureBeforeCleanup, .modelGenerationFailed)
        XCTAssertEqual(player.played.count, 1)
    }
    func testUnstableReplyWaitsForFinalAndReturnsTheOriginalText() async throws {
        let reply = ControlledReply(stablePrefix: false)
        let player = ControlledPCMPlayer()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 }, synthesize: { _, _ in SpeechPCM(samples: [1], sampleRate: 24_000) })
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let updates = PlaybackUpdates()
        let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: updates.record) }
        await reply.waitUntilRequested(); await reply.yield("仮の文。続き")
        await updates.waitForCaption("仮の文。続き")
        XCTAssertTrue(player.played.isEmpty)
        await reply.yield("確定。最後。"); await reply.finish()
        await player.waitForCalls(1); player.complete(0)
        await player.waitForCalls(2); player.complete(1)
        let result = try await run.value
        XCTAssertEqual(result, "確定。最後。")

        let fixed = FixedIntegrationReply(text: "iPhoneです。Bluetoothです。")
        let immediate = SupertonicSentenceSpeaker(player: TestPCMPlayer(), prepare: {}, normalize: { try await JapanesePronunciationService.shared.normalize($0) }, voice: { .f1 }, synthesize: { text, _ in
            XCTAssertFalse(text.contains("iPhone")); XCTAssertFalse(text.contains("Bluetooth"))
            return SpeechPCM(samples: [1], sampleRate: 24_000)
        })
        let actual = ReplyPlaybackCoordinator(reply: fixed, speaker: immediate)
        let original = try await actual.run(prompt: "説明して", trace: nil, onUpdate: { _ in })
        XCTAssertEqual(original, "iPhoneです。Bluetoothです。", "読み上げは読みに直しても、返す文は元のまま")
    }
    func testNewestSnapshotsRetainAllSentencesWhilePlaybackIsBlocked() async throws {
        let reply = ControlledReply()
        let player = ControlledPCMPlayer()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 }, synthesize: { _, _ in SpeechPCM(samples: [1], sampleRate: 24_000) })
        var spoken: [String] = []
        speaker.onInput = { original, _ in spoken.append(original) }
        let sut = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        let updates = PlaybackUpdates()
        let run = Task { try await sut.run(prompt: "質問", trace: nil, onUpdate: updates.record) }
        await reply.waitUntilRequested()
        let sentences = (1...8).map { "文\($0)。" }
        await reply.yield(sentences.prefix(6).joined())
        await player.waitForCalls(1)
        let final = sentences.joined()
        for index in final.indices where String(final[...index]).count > sentences.prefix(6).joined().count {
            await reply.yield(String(final[...index]))
        }
        await reply.finish()
        await updates.waitForCaption(final)
        for index in sentences.indices {
            await player.waitForCalls(index + 1)
            player.complete(index)
        }
        let result = try await run.value
        XCTAssertEqual(result, final)
        XCTAssertEqual(spoken, sentences)
        XCTAssertEqual(updates.starts, [.full])
        XCTAssertEqual(updates.finishes, [.full])
        XCTAssertEqual(updates.sentenceStarts, Array(sentences.indices))
        XCTAssertEqual(updates.sentenceFinishes, Array(sentences.indices))
    }
    // MARK: - Hermes の確定前の文（流れてきた文を先に読み、確定した返事で足りない文だけ読む）

    /// 実際の組み立て（MotionReplyGenerator で包んだ Hermes）でも、確定前の文が先に読まれる。
    func testMotionWrappedHermesStillSpeaksStreamedSentencesEarly() async throws {
        let heard = try await hearHermes([delta("こんに"), delta("ちは。"), delta("会えてよかった。")],
                                         final: "こんにちは。会えてよかった。", wrapped: true) { $0.count == 2 }
        XCTAssertEqual(heard.early, ["こんにちは。", "会えてよかった。"])
        XCTAssertEqual(heard.all, ["こんにちは。", "会えてよかった。"])
        XCTAssertEqual(heard.answer, "こんにちは。会えてよかった。")
    }

    /// 確定した返事とは先頭から比べ、一致しなくなった文から後ろだけを読む（読んだ文は取り消さない）。
    func testOnlyTheMatchingPrefixOfTheFinalAnswerIsSkipped() async throws {
        let heard = try await hearHermes([delta("朝だね。"), delta("雨だよ。")], final: "朝だね！晴れだよ。") { $0.count == 2 }
        XCTAssertEqual(heard.all, ["朝だね。", "雨だよ。", "晴れだよ。"], "a terminator difference still matches")
    }

    /// 文の中の句読点の違いは、意味が変わりうるので別の文として読む。
    func testAnInnerPunctuationCorrectionIsSpoken() async throws {
        let heard = try await hearHermes([delta("1.5キロだよ。")], final: "15キロだよ。") { $0.count == 1 }
        XCTAssertEqual(heard.all, ["1.5キロだよ。", "15キロだよ。"])
    }

    /// tool の後は新しい区切り。確定した返事は、最後の区切りで読んだ文とだけ比べる（同じ文を二度読まない）。
    func testSpeechAfterAToolCallIsComparedWithTheFinalAnswerAlone() async throws {
        let tool = #"data: {"event":"tool.started","run_id":"run-1","tool":"web_search","preview":""}"#
        let heard = try await hearHermes([delta("調べるね。"), tool, delta("晴れだよ。")], final: "晴れだよ。") {
            $0.contains("晴れだよ。")
        }
        XCTAssertEqual(heard.all.filter { $0 == "晴れだよ。" }.count, 1)
        XCTAssertEqual(heard.all.last, "晴れだよ。")
        XCTAssertEqual(heard.captions.last, "晴れだよ。")
    }

    /// 実際の wire は ensure_ascii の \uXXXX と空白つきの key。replay と live で重なった同じ seq は一度だけ使う。
    func testEscapedWireDeltasAndRepeatedFramesAreHeardOnce() async throws {
        let hello = #"data: {"event": "message.delta", "run_id": "run-1", "timestamp": 1.0, "delta": "こんにちは。", "seq": 0}"#
        let bye = #"data: {"event": "message.delta", "run_id": "run-1", "timestamp": 2.0, "delta": "またね。", "seq": 1}"#
        let heard = try await hearHermes([hello, hello, bye], final: "こんにちは。またね。") { $0.count == 2 }
        XCTAssertEqual(heard.all, ["こんにちは。", "またね。"])
    }

    /// event が欠けた run（seq の飛び）の後ろは使わない。確定した返事で足りない文を読む。
    func testDeltasAfterALostEventAreNeverSpoken() async throws {
        let first = #"data: {"event":"message.delta","run_id":"run-1","delta":"こんにちは。","seq":0}"#
        let afterGap = #"data: {"event":"message.delta","run_id":"run-1","delta":"壊れた続き。","seq":2}"#
        let heard = try await hearHermes([first, afterGap], final: "こんにちは。またね。") { $0.count == 1 }
        XCTAssertEqual(heard.all, ["こんにちは。", "またね。"])
        XCTAssertFalse(heard.captions.contains { $0.contains("壊れた続き") })
    }

    /// 制御の行・JSON・marker の途中は、字幕にも声にも出さない（動作のない接続では確定した返事だけを読む）。
    func testControlLinesNeverReachCaptionsOrSpeech() async throws {
        let heard = try await hearHermes([delta("CAROT_"), delta("ACTIONS\n" + #"{"express":{"expression":"happy"}}"#), delta("\nうん。")],
                                         final: "うん。") { _ in true }
        XCTAssertEqual(heard.all, ["うん。"])
        XCTAssertFalse(heard.captions.contains { $0.contains("CAROT") || $0.contains("{") || $0.contains("ACTIONS") })
    }

    private struct HermesHeard {
        let early: [String]
        let all: [String]
        let captions: [String]
        let answer: String
    }

    private func delta(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["event": "message.delta", "run_id": "run-1", "delta": text])
        return "data: " + String(decoding: data, as: UTF8.self)
    }

    /// 確定前の文が `early` を満たすまで待ってから確定させ、合成した文と字幕を返す。
    private func hearHermes(_ lines: [String], final: String, wrapped: Bool = false,
                            early: @escaping @Sendable ([String]) -> Bool) async throws -> HermesHeard {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
            polls: ["run-1": [.gated("final", hermesRun("run-1", "completed", output: final))]],
            events: ["run-1": .lines(lines, holdOpen: true)])
        let connection = HermesConnection(endpoint: URL(string: "https://hermes.test")!, credential: .init(apiKey: "test"))
        let service = HermesConversationService(connection: { connection }, transport: server,
                                                records: InMemoryHermesSessionRecordStore())
        let reply: any ReplyGenerating = wrapped ? MotionReplyGenerator(base: service, motion: NoopRobotMotionController()) : service
        let player = TestPCMPlayer()
        let inputs = SynthesisInputs()
        let speaker = SupertonicSentenceSpeaker(player: player, prepare: {}, normalize: { $0 }, voice: { .f1 },
            synthesize: { text, _ in
                await inputs.record(text)
                return SpeechPCM(samples: [0.25], sampleRate: 24_000)
            })
        let coordinator = ReplyPlaybackCoordinator(reply: reply, speaker: speaker)
        var captions = [String]()
        let turn = Task {
            try await coordinator.run(prompt: "話して", trace: nil) { if case .caption(let text) = $0 { captions.append(text) } }
        }
        await server.waitUntilBlocked("final")
        let ready = await pollUntil { early(await inputs.inputs) }
        let heardEarly = await inputs.inputs
        XCTAssertTrue(ready, "early speech: \(heardEarly)")
        await server.release("final")
        let answer = try await turn.value
        let all = await inputs.inputs
        return HermesHeard(early: heardEarly, all: all, captions: captions, answer: answer)
    }

    func testOldTraceDecodesWithoutSentenceOrdinal() throws {
        let data = Data(#"{"id":"00000000-0000-0000-0000-000000000001","point":"speechStarted","at":1,"part":"first"}"#.utf8)
        let event = try JSONDecoder().decode(ReplyTraceEvent.self, from: data)
        XCTAssertNil(event.sentenceOrdinal)
    }
}

/// Only the external synthesis boundary is controlled; parsing, transport,
/// ownership, validation and playback selection are the real product pipeline.
private actor PreparationSynthesisProbe {
    let started: XCTestExpectation
    let cancelled: XCTestExpectation?
    let gate: ConversationTestGate?
    let failFirst: Bool
    private(set) var inputs: [String] = []
    private var active = 0
    private(set) var maximumConcurrent = 0

    init(started: XCTestExpectation, cancelled: XCTestExpectation? = nil,
         gate: ConversationTestGate? = nil, failFirst: Bool = false) {
        self.started = started; self.cancelled = cancelled; self.gate = gate; self.failFirst = failFirst
    }

    func make(_ text: String, voice: SpeechVoicePreset) async throws -> SpeechPCM {
        let index = inputs.count
        inputs.append(text)
        active += 1
        maximumConcurrent = max(maximumConcurrent, active)
        defer { active -= 1 }
        if index == 0 {
            started.fulfill()
            let cancellation = cancelled
            await withTaskCancellationHandler {
                await gate?.wait()
            } onCancel: { cancellation?.fulfill() }
            try Task.checkCancellation()
            if failFirst { throw SupertonicError.inferenceFailed }
        }
        return SpeechPCM(samples: [Float(index + 1)], sampleRate: 24_000)
    }
}
