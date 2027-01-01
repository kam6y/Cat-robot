import XCTest
@testable import CatRobot

@MainActor
final class DeviceExpressionActionTests: XCTestCase {
    func testSupportedNamesAppearWithoutWaitingForSpeech() async throws {
        let cases: [(String, FaceExpression)] = [
            ("neutral", .neutral), (" HAPPY ", .happy), ("CURIOUS", .curious),
            ("thinking", .thinking), ("speaking", .speaking),
            ("sleepy", .sleepy), ("surprised", .surprised), ("sorry", .sorry)
        ]
        for (raw, expected) in cases {
            let h = FaceExpressionHarness(), turn = h.begin()
            _ = try await device(h).perform(.face(raw), in: turn)
            XCTAssertEqual(h.sut.heldExpression, expected, raw)
            h.sut.speechStarted(turn)
            XCTAssertEqual(h.sut.heldExpression, expected, raw)
            h.sut.reset()
        }
    }

    /// "sleeping" は表情名として存在するが Hermes が選べる名前ではないので、不明な名前と同じく neutral になる。
    func testSleepingCannotBeReservedAndFallsBackToNeutral() async throws {
        let h = FaceExpressionHarness(), turn = h.begin()
        _ = try await device(h).perform(.face("sleeping"), in: turn)
        XCTAssertEqual(h.sut.heldExpression, .neutral)
    }

    func testDefaultAndOutOfRangeDurationsUseAdoptedBoundedHold() async throws {
        let cases: [(Int?, Double)] = [(nil, 3), (0, 1), (Int.min, 1), (1, 1), (8, 8), (11, 10), (Int.max, 10)]
        for (raw, expectedSeconds) in cases {
            let h = FaceExpressionHarness(), turn = h.begin()
            _ = try await device(h).perform(.face("unknown", holdSeconds: raw), in: turn)
            XCTAssertEqual(h.sut.heldExpression, .neutral)
            await h.clock.advance(by: expectedSeconds - 0.01)
            XCTAssertEqual(h.sut.heldExpression, .neutral)
            await h.clock.advance(by: 0.01)
            XCTAssertNil(h.sut.heldExpression)
        }
    }

    func testMissingScopeAndCancelledCallCannotReserve() async throws {
        let h = FaceExpressionHarness(), turn = h.begin(), device = device(h)
        _ = try await device.perform(.face("happy", holdSeconds: 3))
        XCTAssertNil(h.sut.heldExpression)
        let gate = ConversationTestGate()
        let cancelled = Task {
            try await MotionTurnContext.$current.withValue(turn) {
                await gate.wait()
                return try await device.perform(.face("happy", holdSeconds: 3))
            }
        }
        await gate.waitUntilEntered()
        cancelled.cancel()
        await gate.open()
        do { _ = try await cancelled.value; XCTFail("A cancelled call completed") }
        catch { XCTAssertTrue(error is CancellationError) }
        h.sut.speechStarted(turn)
        XCTAssertNil(h.sut.heldExpression)
    }

    func testOldTurnCannotReserveForNewTurnAfterActorHop() async throws {
        let h = FaceExpressionHarness(), old = h.begin(), device = device(h)
        let gate = ConversationTestGate()
        let late = Task {
            try await MotionTurnContext.$current.withValue(old) {
                await gate.wait()
                return try await device.perform(.face("happy", holdSeconds: 3))
            }
        }
        await gate.waitUntilEntered()
        let next = h.begin()
        await gate.open()
        _ = try await late.value
        h.sut.speechStarted(next)
        XCTAssertNil(h.sut.heldExpression)
    }

    func testHiddenControllerDoesNotShowTheExpressionOrFailTheReply() async throws {
        let h = FaceExpressionHarness(), turn = h.begin()
        h.sut.setVisible(false)
        _ = try await device(h).perform(.face("happy"), in: turn)
        XCTAssertNil(h.sut.heldExpression)
    }

    private func device(_ h: FaceExpressionHarness) -> RobotDeviceActionPerformer {
        RobotDeviceActionPerformer(motion: NoopRobotMotionController(), expressions: h.sut)
    }
}
