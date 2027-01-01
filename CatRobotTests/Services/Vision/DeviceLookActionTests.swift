import CoreGraphics
import XCTest
@testable import CatRobot

@MainActor
final class DeviceLookActionTests: XCTestCase {
    func testSpeechAfterCameraCompletionKeepsIndicationThroughTheHandoff() async throws {
        let h = LookHarness(), turn = h.begin()
        let gate = ConversationTestGate()
        addTeardownBlock { await gate.open() }
        let look = GatedLookHandoff(base: h.look, gate: gate)
        let task = Task {
            try await photographer(look).perform(.photo, in: turn)
        }
        await robotDrain()
        await h.clock.advance(by: 0.1)
        try h.camera.complete()
        await gate.waitUntilEntered()
        look.speechStarted(turn)
        XCTAssertTrue(look.isLooking)
        await gate.open()
        let output = try await task.value
        XCTAssertNotNil(output.jpeg)
        XCTAssertTrue(look.isLooking)
        look.generationFinished(turn, outcome: .success)
        XCTAssertFalse(look.isLooking)
    }

    func testCameraInvalidatedAfterCompletionCannotReturnTheImage() async throws {
        for action in ["heat", "hidden", "permission", "shutdown", "expired"] {
            let clock = ManualRobotClock(), source = FakeFaceCaptureSource()
            let camera = ConversationCamera(source: source, clock: clock)
            camera.setEnvironment(conversationVisible: true, sceneActive: true, mode: .conversation, phase: .thinking)
            let base = LookCoordinator(camera: camera, clock: clock)
            let gate = ConversationTestGate()
            addTeardownBlock { await gate.open() }
            let look = GatedLookHandoff(base: base, gate: gate)
            look.setVisible(true)
            let turn = MotionTurnID()
            look.beginTurn(turn)
            let task = Task {
                try await photographer(look).perform(.photo, in: turn)
            }
            await robotDrain()
            await clock.advance(by: 0.1)
            try completeSnapshot(source, clock: clock)
            await gate.waitUntilEntered() // camera and coordinator succeeded; the performer has not resumed.
            XCTAssertEqual(source.stops, 1)
            switch action {
            case "heat": camera.setThermalState(.serious)
            case "hidden": camera.setEnvironment(conversationVisible: false, sceneActive: true, mode: .settings, phase: .thinking)
            case "permission": source.authorization = .denied; camera.refreshAuthorization()
            case "shutdown": camera.shutdown()
            default: await clock.advance(by: 0.4)
            }
            await gate.open()
            let result = try await task.value
            XCTAssertNil(result.jpeg, action)
            XCTAssertFalse(base.isLooking, action)
            base.reset()
            camera.shutdown()
        }
    }

    func testRejectedOldImageCannotClearANewerLookIndication() async throws {
        let clock = ManualRobotClock(), source = FakeFaceCaptureSource()
        let camera = ConversationCamera(source: source, clock: clock)
        camera.setEnvironment(conversationVisible: true, sceneActive: true, mode: .conversation, phase: .thinking)
        let base = LookCoordinator(camera: camera, clock: clock)
        let gate = ConversationTestGate()
        addTeardownBlock { await gate.open() }
        let look = GatedLookHandoff(base: base, gate: gate)
        look.setVisible(true)
        let turn = MotionTurnID()
        look.beginTurn(turn)
        let old = Task {
            try await photographer(look).perform(.photo, in: turn)
        }
        await robotDrain()
        await clock.advance(by: 0.1)
        try completeSnapshot(source, clock: clock)
        await gate.waitUntilEntered()
        let nextTurn = MotionTurnID()
        base.beginTurn(nextTurn)
        let next = Task { try await base.capture(for: nextTurn) }
        await robotDrain()
        await clock.advance(by: 0.1)
        try completeSnapshot(source, clock: clock)
        let nextSnapshot = try await next.value
        XCTAssertTrue(base.finishCapture(nextSnapshot, for: nextTurn))
        XCTAssertTrue(base.isLooking)
        await gate.open()
        let stale = try await old.value
        XCTAssertNil(stale.jpeg)
        XCTAssertTrue(base.isLooking)
        base.reset()
        camera.shutdown()
    }

    func testMissingOldAndHiddenScopesCannotCapture() async throws {
        let h = LookHarness(), old = h.begin()
        let device = photographer(h.look)
        let missing = try await device.perform(.photo)
        XCTAssertNil(missing.jpeg)
        XCTAssertEqual(missing.cameraMessage, "この返答では画像を取得できません")
        let next = h.begin()
        let stale = try await device.perform(.photo, in: old)
        XCTAssertNil(stale.jpeg)
        h.look.setVisible(false)
        let hidden = try await device.perform(.photo, in: next)
        XCTAssertNil(hidden.jpeg)
        XCTAssertEqual(h.camera.requests, 0)
    }

    func testCancelledCaptureThrowsCancellationInsteadOfReturningImage() async throws {
        let h = LookHarness(), turn = h.begin()
        let task = Task { try await photographer(h.look).perform(.photo, in: turn) }
        await robotDrain()
        await h.clock.advance(by: 0.1)
        task.cancel()
        await robotDrain()
        try h.camera.complete()
        do { _ = try await task.value; XCTFail("A cancelled capture returned an image") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(h.look.isLooking)
    }

    private func photographer(_ look: any LookControlling) -> RobotDeviceActionPerformer {
        RobotDeviceActionPerformer(motion: NoopRobotMotionController(), look: look)
    }
}

@MainActor
final class ImmediateSnapshotCamera: CameraSnapshotProviding {
    private(set) var requests = 0
    var error: CameraSnapshotError?
    init(error: CameraSnapshotError? = nil) { self.error = error }
    func isSnapshotValid(_ snapshot: CameraSnapshot) -> Bool { true }
    func captureSnapshot() async throws -> CameraSnapshot {
        requests += 1
        if let error { throw error }
        return .init(generation: UUID(), capturedAt: 0, image: try makeCameraTestImage())
    }
}

@MainActor
private final class GatedLookHandoff: LookControlling {
    let base: LookCoordinator
    let gate: ConversationTestGate
    init(base: LookCoordinator, gate: ConversationTestGate) { self.base = base; self.gate = gate }
    var isLooking: Bool { base.isLooking }
    func capture(for id: MotionTurnID) async throws -> CameraSnapshot {
        let snapshot = try await base.capture(for: id)
        await gate.wait()
        return snapshot
    }
    func finishCapture(_ snapshot: CameraSnapshot, for id: MotionTurnID) -> Bool { base.finishCapture(snapshot, for: id) }
    func setVisible(_ visible: Bool) { base.setVisible(visible) }
    func reset() { base.reset() }
    func beginTurn(_ id: MotionTurnID) { base.beginTurn(id) }
    func speechStarted(_ id: MotionTurnID) { base.speechStarted(id) }
    func speechFinished(_ id: MotionTurnID) { base.speechFinished(id) }
    func generationFinished(_ id: MotionTurnID, outcome: MotionGenerationOutcome) { base.generationFinished(id, outcome: outcome) }
    func cancelTurn(_ id: MotionTurnID, reason: MotionCancellationReason) { base.cancelTurn(id, reason: reason) }
}

@MainActor
private func completeSnapshot(_ source: FakeFaceCaptureSource, clock: ManualRobotClock) throws {
    let request = try XCTUnwrap(source.snapshotRequests.last)
    _ = try XCTUnwrap(source.starts.last)
    request.completion(.success(.init(generation: request.generation, capturedAt: clock.now,
        image: try makeCameraTestImage())))
}
