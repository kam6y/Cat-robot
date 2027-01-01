import XCTest
@testable import CatRobot

private actor LookingReply: ReplyGenerating {
    let base = ControlledReply()
    let look: any LookControlling
    private(set) var scopes: [MotionTurnID?] = []
    private(set) var imageCount = 0
    init(look: any LookControlling) { self.look = look }
    func reset() async { await base.reset() }
    func streamReply(to utterance: String) async throws -> AsyncThrowingStream<String, Error> {
        try await takePhoto()
        return try await base.streamReply(to: utterance)
    }
    func streamReplyDrafts(to utterance: String) async throws -> AsyncThrowingStream<ReplyDraft, Error>? {
        try await takePhoto()
        return try await base.streamReplyDrafts(to: utterance)
    }
    private func takePhoto() async throws {
        scopes.append(MotionTurnContext.current)
        let output = try await RobotDeviceActionPerformer(motion: NoopRobotMotionController(), look: look).perform(.photo)
        if output.jpeg != nil { imageCount += 1 }
    }
}

@MainActor
final class LookIntegrationTests: XCTestCase {
    func testFailureGuidanceAfterImageClearsIndicatorAndNextTurnWorks() async throws {
        let look = LookCoordinator(camera: ImmediateSnapshotCamera(), clock: SystemRobotClock())
        look.setVisible(true)
        let motion = MotionControllerSpy(), observer = ReplyTurnMulticaster([motion, look])
        let client = FailingThenSpeakingLookReply(look: look)
        let speaker = ControlledSpeaker()
        let playback = PlaybackIntegrationHarness(service: MotionReplyGenerator(base: client, motion: observer),
            speaker: speaker, motion: motion, replyTurnObserver: observer, look: look)
        let turn = Task { await playback.viewModel.submitTypedText("見て") }
        let observed = await playback.infrastructure.waitUntil {
            let texts = await speaker.texts
            if !texts.isEmpty { return true }
            if case .failed = playback.viewModel.viewState.phase { return true }
            return false
        }
        let guidance = await speaker.texts
        XCTAssertTrue(observed)
        XCTAssertEqual(guidance, [ConversationFailureGuidance.unreachable])
        let receivedImage = await client.receivedImage
        XCTAssertTrue(receivedImage)
        XCTAssertFalse(look.isLooking)
        XCTAssertEqual(motion.cancellations.count, 1)
        await speaker.complete()
        await turn.value
        XCTAssertEqual(playback.viewModel.viewState.phase, .failed(.modelUnreachable))
        await playback.viewModel.retryRecovery()
        let next = Task { await playback.viewModel.submitTypedText("次") }
        let spoke = await playback.infrastructure.waitUntil { await speaker.texts.count == 2 }
        XCTAssertTrue(spoke)
        let texts = await speaker.texts
        for index in texts.indices { await speaker.complete(run: index) }
        await next.value
        XCTAssertEqual(texts.last, "もう一度話せるよ。")
        XCTAssertFalse(look.isLooking)
        await playback.viewModel.shutdown()
    }

    func testVoiceAndTypedTurnsCaptureWithoutRobotAndContinueSpeaking() async throws {
        for voice in [false, true] {
            let clock = ManualRobotClock(), source = FakeFaceCaptureSource()
            let camera = ConversationCamera(source: source, clock: clock)
            let look = LookCoordinator(camera: camera, clock: clock)
            let motion = MotionControllerSpy()
            let observer = ReplyTurnMulticaster([motion, look])
            let base = LookingReply(look: look)
            let playback = PlaybackIntegrationHarness(service: MotionReplyGenerator(base: base, motion: observer),
                motion: motion, replyTurnObserver: observer, look: look)
            let app = ConversationAppCoordinator(viewModel: playback.viewModel,
                wakeLock: TestIdleTimerStorage(initialValue: false).makeWakeLock(), camera: camera, look: look)
            app.beginConversation()
            await app.waitForOperations()
            let run: Task<Void, Never>
            if voice { run = await playback.beginVoiceTurn("猫ちゃん、見て") }
            else { run = Task { await playback.viewModel.submitTypedText("見て") } }
            let looking = await playback.infrastructure.waitUntil { look.isLooking }
            XCTAssertTrue(looking)
            XCTAssertEqual(source.starts.count, 1, "Listening already used the camera for attention")
            XCTAssertEqual(source.stops, 1, "Leaving listening releases attention before the look delay")
            await clock.advance(by: 0.1)
            let request = try XCTUnwrap(source.snapshotRequests.last)
            XCTAssertEqual(source.starts.count, 2, "Look requests its own capture after attention stopped")
            request.completion(.success(.init(generation: request.generation, capturedAt: clock.now,
                image: try makeCameraTestImage())))
            await base.base.waitUntilRequested()
            let scopes = await base.scopes
            XCTAssertEqual(scopes.compactMap { $0 }, motion.begins)
            let images = await base.imageCount
            XCTAssertEqual(images, 1)
            XCTAssertEqual(source.stops, 2)
            await base.base.yield("見えたよ。")
            await base.base.finish()
            await playback.speaker.waitUntilCallCount(1)
            await playback.speaker.emit(.started)
            await playback.waitForPhase(.speaking)
            XCTAssertFalse(look.isLooking)
            await playback.speaker.complete()
            await run.value
            XCTAssertEqual(playback.viewModel.viewState.caption, "見えたよ。")
            await playback.viewModel.shutdown()
            camera.shutdown()
        }
    }

    func testSettingsBackgroundPauseNewConversationAndShutdownInvalidatePendingLook() async throws {
        for action in ["settings", "background", "pause", "newConversation", "shutdown"] {
            let clock = ManualRobotClock(), source = FakeFaceCaptureSource()
            let camera = ConversationCamera(source: source, clock: clock)
            let look = LookCoordinator(camera: camera, clock: clock)
            let playback = PlaybackIntegrationHarness(look: look)
            let app = ConversationAppCoordinator(viewModel: playback.viewModel,
                wakeLock: TestIdleTimerStorage(initialValue: false).makeWakeLock(), camera: camera, look: look)
            app.beginConversation()
            await app.waitForOperations()
            let turn = MotionTurnID()
            look.beginTurn(turn)
            let task = Task { try await look.capture(for: turn) }
            await robotDrain()
            await clock.advance(by: 0.1)
            let request = try XCTUnwrap(source.snapshotRequests.last)
            switch action {
            case "settings": app.openVoiceSettings()
            case "background": app.scenePhaseDidChange(.background)
            case "pause": await playback.viewModel.toggleListening()
            case "newConversation": await playback.viewModel.startNewConversation()
            default: await playback.viewModel.shutdown()
            }
            XCTAssertFalse(look.isLooking, action)
            await assertLookFailure(task, .cancelled)
            XCTAssertEqual(source.stops, 1, action)
            request.completion(.success(.init(generation: request.generation, capturedAt: clock.now,
                image: try makeCameraTestImage())))
            await robotDrain()
            XCTAssertFalse(look.isLooking)
            await app.waitForOperations()
            await playback.viewModel.shutdown()
            camera.shutdown()
        }
    }

    func testCameraEnvironmentWorksBeforeVoiceStartCompletesAndStopsAtUnavailablePhase() async throws {
        let microphone = ConversationTestGate()
        let conversation = ConversationHarness(permissionGate: microphone)
        let clock = ManualRobotClock(), source = FakeFaceCaptureSource()
        let camera = ConversationCamera(source: source, clock: clock)
        let app = ConversationAppCoordinator(viewModel: conversation.sut,
            wakeLock: TestIdleTimerStorage(initialValue: false).makeWakeLock(), camera: camera)
        app.beginConversation()
        await microphone.waitUntilEntered()
        // Root forwards the phase of a typed generation even before voice startup succeeded.
        app.conversationPhaseDidChange(.thinking)
        let task = Task { try await camera.captureSnapshot() }
        await robotDrain()
        XCTAssertEqual(source.snapshotRequests.count, 1)
        app.conversationPhaseDidChange(.paused)
        await assertCameraFailure(task, .cancelled)
        app.scenePhaseDidChange(.background)
        await microphone.open()
        await app.waitForOperations()
        await conversation.sut.shutdown()
        camera.shutdown()
    }

    func testLiveCompositionUsesSharedCameraAndPermissionDoesNotEnableTracking() async throws {
        let clock = ManualRobotClock(), transport = FakeRobotTransport()
        let source = FakeFaceCaptureSource(authorization: .notDetermined)
        let defaults = UserDefaults(suiteName: "look-composition-\(UUID().uuidString)")!
        let preferences = RobotPreferences(defaults: defaults)
        preferences.trackingEnabled = false
        let composition = ConversationComposition.live(robotTransport: transport,
            robotClock: clock, robotPreferences: preferences, faceCaptureSource: source)
        XCTAssertTrue(composition.dependencies.look is LookCoordinator)
        await robotDrain()
        XCTAssertEqual(source.requests, 0)
        XCTAssertTrue(source.starts.isEmpty)
        XCTAssertEqual(transport.starts, 0)
        let permission = Task { await composition.camera.requestAuthorization() }
        await robotDrain()
        source.resolveAuthorization(.authorized)
        _ = await permission.value
        XCTAssertFalse(preferences.trackingEnabled)
        XCTAssertTrue(source.starts.isEmpty)
        composition.camera.setEnvironment(conversationVisible: true, sceneActive: true, mode: .conversation, phase: .thinking)
        let look = composition.dependencies.look
        look.setVisible(true)
        let turn = MotionTurnID()
        composition.dependencies.replyTurnObserver.beginTurn(turn)
        let capture = Task { try await look.capture(for: turn) }
        await robotDrain()
        await clock.advance(by: 0.1)
        let request = try XCTUnwrap(source.snapshotRequests.last)
        request.completion(.success(.init(generation: request.generation, capturedAt: clock.now,
            image: try makeCameraTestImage())))
        let snapshot = try await capture.value
        XCTAssertTrue(look.finishCapture(snapshot, for: turn))
        XCTAssertTrue(look.isLooking)
        composition.dependencies.replyTurnObserver.speechStarted(turn)
        XCTAssertFalse(look.isLooking)
        await composition.dependencies.serviceTeardown()
        await assertCameraFailure(Task { try await composition.camera.captureSnapshot() }, .unavailable)
    }
}

/// 最初の返事は look で画像を受け取ってから通信失敗で終わり、次の返事は普通に話す。
private actor FailingThenSpeakingLookReply: ReplyGenerating {
    let look: any LookControlling
    private(set) var receivedImage = false
    private var replies = 0
    init(look: any LookControlling) { self.look = look }
    func reset() async {}
    func streamReply(to utterance: String) async throws -> AsyncThrowingStream<String, Error> {
        replies += 1
        guard replies == 1 else {
            return AsyncThrowingStream { $0.yield("もう一度話せるよ。"); $0.finish() }
        }
        let output = try await RobotDeviceActionPerformer(motion: NoopRobotMotionController(), look: look).perform(.photo)
        receivedImage = output.jpeg != nil
        return AsyncThrowingStream { $0.finish(throwing: ConversationServiceError.modelUnreachable) }
    }
}
