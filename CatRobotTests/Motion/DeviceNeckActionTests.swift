import XCTest
@testable import CatRobot

@MainActor
final class MotionControllerSpy: RobotMotionControlling {
    var reservationResult: MotionReservationResult = .reserved(cycles: 1)
    var begins: [MotionTurnID] = []
    var reservations: [(request: RobotMotionRequest, turn: MotionTurnID)] = []
    var speechStarts: [MotionTurnID] = []
    var speechEnds: [MotionTurnID] = []
    var generations: [(turn: MotionTurnID, succeeded: Bool)] = []
    var cancellations: [(turn: MotionTurnID, reason: MotionCancellationReason)] = []
    var onGeneration: (() -> Void)?
    var controlModes: [RobotControlMode] = []
    var phases: [ConversationPhase] = []
    var confirmations = 0
    var trackingStates: [RobotTrackingState] = []
    var automaticSuspensions: [Bool] = []
    func beginTurn(_ id: MotionTurnID) { begins.append(id) }
    func reserve(_ request: RobotMotionRequest, for id: MotionTurnID) -> MotionReservationResult {
        reservations.append((request, id)); return reservationResult
    }
    func speechStarted(_ id: MotionTurnID) { speechStarts.append(id) }
    func speechFinished(_ id: MotionTurnID) { speechEnds.append(id) }
    func generationFinished(_ id: MotionTurnID, outcome: MotionGenerationOutcome) {
        switch outcome { case .success: generations.append((id, true)); case .failed: generations.append((id, false)) }
        onGeneration?()
    }
    func cancelTurn(_ id: MotionTurnID, reason: MotionCancellationReason) { cancellations.append((id, reason)) }
    func setControlMode(_ mode: RobotControlMode) { controlModes.append(mode) }
    func setConversationPhase(_ phase: ConversationPhase) { phases.append(phase) }
    func utteranceConfirmed() { confirmations += 1 }
    func stopAll(reason: MotionCancellationReason) {}
    func setTrackingState(_ state: RobotTrackingState) { trackingStates.append(state) }
    func setAutomaticMotionSuspended(_ suspended: Bool) { automaticSuspensions.append(suspended) }
}

@MainActor
final class DeviceNeckActionTests: XCTestCase {
    func testAllSevenGesturesAndThreeIntensitiesParseOnceAndReserveImmediately() async throws {
        let spy = MotionControllerSpy(), turn = MotionTurnID()
        let device = RobotDeviceActionPerformer(motion: spy)
        for gesture in RobotGesture.allCases {
            for intensity in RobotIntensity.allCases {
                _ = try await device.perform(.neck(gesture.rawValue.uppercased(), intensity.rawValue, repeats: nil), in: turn)
                XCTAssertEqual(spy.reservations.last?.request,
                               .init(gesture: gesture, intensity: intensity, repeats: 1, startsBeforeSpeech: true))
                XCTAssertEqual(spy.reservations.last?.turn, turn)
            }
        }
        XCTAssertEqual(spy.reservations.count, 21)
        XCTAssertTrue(spy.speechStarts.isEmpty)
    }

    /// 読めない首の指示は動かさないだけで、同じ指示の表情も返事も止めない。
    func testInvalidValuesAndRepeatBoundsNeverReachMotionOrStopTheFace() async throws {
        for move in [HermesDeviceActions.Movement(gesture: "unknown", intensity: "small", repeats: 1),
                     .init(gesture: "nod", intensity: "unknown", repeats: 1),
                     .init(gesture: "nod", intensity: "small", repeats: 0),
                     .init(gesture: "nod", intensity: "small", repeats: 4)] {
            let spy = MotionControllerSpy(), face = FaceExpressionHarness(), turn = face.begin()
            let device = RobotDeviceActionPerformer(motion: spy, expressions: face.sut)
            let feedback = try await device.perform(
                .init(look: nil, moveHead: move, express: .init(expression: "happy", holdSeconds: nil)), in: turn)
            XCTAssertTrue(spy.reservations.isEmpty)
            XCTAssertEqual(face.sut.heldExpression, .happy)
            XCTAssertNil(feedback.cameraMessage)
        }
    }

    func testMissingScopeCannotReusePreviousTurn() async throws {
        let spy = MotionControllerSpy()
        let device = RobotDeviceActionPerformer(motion: spy)
        _ = try await device.perform(.neck("nod"), in: MotionTurnID())
        _ = try await device.perform(.neck("nod"))
        XCTAssertEqual(spy.reservations.count, 1)
    }

    func testCancelledOldTurnCannotReserveForNextTurn() async throws {
        let h = MotionHarness()
        let device = RobotDeviceActionPerformer(motion: h.motion)
        let old = MotionTurnID(), next = MotionTurnID()
        h.motion.beginTurn(old)
        let gate = ConversationTestGate()
        let lateCall = Task {
            try await MotionTurnContext.$current.withValue(old) {
                await gate.wait()
                return try await device.perform(.neck("nod", "large"))
            }
        }
        await gate.waitUntilEntered()
        h.motion.beginTurn(next)
        await gate.open()
        _ = try await lateCall.value
        h.motion.speechStarted(next)
        await h.drain()
        XCTAssertTrue(h.sentCommands.isEmpty)
    }

    func testARefusedReservationDoesNotFailTheReply() async throws {
        let spy = MotionControllerSpy()
        let device = RobotDeviceActionPerformer(motion: spy)
        for refusal in [MotionReservationResult.unavailable, .budgetExceeded, .invalidated] {
            spy.reservationResult = refusal
            let feedback = try await device.perform(.neck("nod"), in: MotionTurnID())
            XCTAssertNil(feedback.cameraMessage)
        }
        XCTAssertEqual(spy.reservations.count, 3)
    }
}
