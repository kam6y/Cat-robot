import ImageIO
import XCTest
@testable import CatRobot

@MainActor
final class HermesDeviceActionsTests: XCTestCase {
    func testOrdinarySpeechCannotTriggerActionsAndMalformedControlCannotBeSpoken() throws {
        XCTAssertNil(try HermesDeviceActions.parse("「CAROT_ACTIONS」はどういう意味？"))
        XCTAssertNil(try HermesDeviceActions.parse(#"{"look":true}"#))
        for body in ["", "{}", #"{"look":"yes"}"#, #"{"other":"move"}"#, #"{"look":true} ほかの言葉"#] {
            XCTAssertThrowsError(try HermesDeviceActions.parse("CAROT_ACTIONS\n" + body + "\nこんにちは"))
        }
        XCTAssertThrowsError(try HermesDeviceActions.parse("CAROT_ACTIONS\n" + #"{"express":{"expression":"happy"}}"#),
                             "neck and face need words to ride with")
    }

    /// 3 行目からが話す言葉。look のときは言葉が無くてよく、あっても話さない（履歴にも出さない）。
    func testSpeechFollowsTheTwoControlLines() throws {
        let control = try XCTUnwrap(HermesDeviceActions.parse(
            "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"nod","intensity":"small"}}"# + "\n  うん。\nそうだね。  "))
        XCTAssertEqual(control.speech, "うん。\nそうだね。")
        XCTAssertEqual(control.actions.moveHead?.gesture, "nod")
        let look = try XCTUnwrap(HermesDeviceActions.parse("CAROT_ACTIONS\n" + #"{"look":true}"#))
        XCTAssertEqual(look.speech, "")
    }

    /// 届きかけの返事は、行が届ききるまで決めない。marker の途中は何も出さず、検証は parse と同じ。
    func testStreamedRepliesDecideControlOnlyFromCompleteLines() {
        for partial in ["", "  ", "C", "CAROT_", "CAROT_ACTIONS", "CAROT_ACTIONS\n", "CAROT_ACTIONS\n{\"look\":tr"] {
            guard case .undecided = HermesDeviceActions.streamed(partial) else { return XCTFail("decided too early: \(partial)") }
        }
        guard case .ordinary("Cは三文字目。") = HermesDeviceActions.streamed("Cは三文字目。") else { return XCTFail("ordinary") }
        guard case .ordinary = HermesDeviceActions.streamed("CAROT_ACTIONSを知ってる？") else { return XCTFail("not a marker line") }
        guard case .control(let look, let lookSpeech) = HermesDeviceActions.streamed("CAROT_ACTIONS\n{\"look\":true}"),
              look.look == true, lookSpeech.isEmpty else { return XCTFail("a decodable line is complete") }
        guard case .control(let nod, let speech) = HermesDeviceActions.streamed(
            "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"nod","intensity":"small"}}"# + "\n うん、"),
              nod.moveHead?.gesture == "nod", speech == "うん、" else { return XCTFail("speech so far") }
        for broken in ["CAROT_ACTIONS\n{}\n", "CAROT_ACTIONS\n{\"other\":1}\nこんにちは", "CAROT_ACTIONS\n" + String(repeating: "x", count: 2_049)] {
            guard case .invalid = HermesDeviceActions.streamed(broken) else { return XCTFail("broken control: \(broken.prefix(40))") }
        }
    }

    func testHermesActionsUseSameTurnAndReturnOneJPEG() async throws {
        let motion = MotionControllerSpy(), face = FaceExpressionHarness()
        let camera = ImmediateSnapshotCamera()
        let look = LookCoordinator(camera: camera, clock: SystemRobotClock())
        let tools = RobotConversationToolProvider(motion: motion, expressions: face.sut, look: look)
        let turn = MotionTurnID()
        look.setVisible(true)
        look.beginTurn(turn)
        face.sut.beginTurn(turn)
        let plan = try XCTUnwrap(HermesDeviceActions.parse("""
        CAROT_ACTIONS
        {"look":true,"move_head":{"gesture":"nod","intensity":"small","repeats":2},"express":{"expression":"happy"}}
        """))
        let feedback = try await MotionTurnContext.$current.withValue(turn) { try await tools.perform(plan.actions) }
        XCTAssertEqual(motion.reservations.map(\.turn), [turn])
        // Hermes の動作は読み上げを待たずに始める（利用者の決定、2026-11-27）。
        XCTAssertEqual(motion.reservations.first?.request,
                       .init(gesture: .nod, intensity: .small, repeats: 2, startsBeforeSpeech: true))
        XCTAssertEqual(face.sut.heldExpression, .happy)
        face.sut.speechStarted(turn)
        XCTAssertEqual(face.sut.heldExpression, .happy)
        XCTAssertEqual(camera.requests, 1)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(try XCTUnwrap(feedback.jpeg) as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        XCTAssertEqual(CGImageSourceGetCount(source), 1)
        XCTAssertTrue(try XCTUnwrap(feedback.cameraMessage).contains("画像を1枚取得"))
    }

    func testNoCaptureWhenOnlyExpressionRequestedOrTurnScopeMissing() async throws {
        let camera = ImmediateSnapshotCamera()
        let look = LookCoordinator(camera: camera, clock: SystemRobotClock())
        let tools = RobotConversationToolProvider(motion: MotionControllerSpy(), look: look)
        let turn = MotionTurnID()
        look.setVisible(true)
        look.beginTurn(turn)
        let plan = try XCTUnwrap(HermesDeviceActions.parse("CAROT_ACTIONS\n{\"express\":{\"expression\":\"sorry\"}}\nごめんね"))
        let feedback = try await MotionTurnContext.$current.withValue(turn) { try await tools.perform(plan.actions) }
        XCTAssertNil(feedback.jpeg)
        let outsideTurn = try XCTUnwrap(HermesDeviceActions.parse("CAROT_ACTIONS\n{\"look\":true}"))
        let rejected = try await tools.perform(outsideTurn.actions)
        XCTAssertNil(rejected.jpeg)
        XCTAssertEqual(rejected.cameraMessage, "この返答では画像を取得できません")
        XCTAssertEqual(camera.requests, 0)
    }
}
