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

    private func control(_ json: String) throws -> HermesDeviceActions {
        try XCTUnwrap(HermesDeviceActions.parse("CAROT_ACTIONS\n\(json)\nこれくらいでどう？")).actions
    }

    func testVolumeOnlyControl() throws {
        for (json, request) in [(#"{"steps":-2}"#, VolumeRequest.steps(-2)), (#"{"steps":16}"#, .steps(16)),
                                (#"{"percent":0}"#, .percent(0)), (#"{"percent":100}"#, .percent(100)),
                                (#"{"points":-100}"#, .points(-100)), (#"{"points":10}"#, .points(10))] {
            XCTAssertEqual(try control(#"{"volume":\#(json)}"#).volume, request, json)
        }
        guard case .control(let actions, let speech) = HermesDeviceActions.streamed(
            "CAROT_ACTIONS\n" + #"{"volume":{"steps":1}}"# + "\nこれ") else { return XCTFail("volume is a control") }
        XCTAssertEqual(actions.volume, .steps(1))
        XCTAssertEqual(speech, "これ")
        XCTAssertNil(try control(#"{"express":{"expression":"happy"}}"#).volume)
        XCTAssertNil(try HermesDeviceActions.parse(#"{"volume":{"steps":1}}"#))
    }

    /// 音量の中身だけが読めないときは、ほかの部品と返事を失敗させない。ほかの部品の誤りは今までどおり全体の失敗。
    func testUnreadableVolumeStaysSeparateFromOtherActions() throws {
        for value in [#"{"steps":0}"#, #"{"steps":30}"#, #"{"steps":-17}"#, #"{"steps":"2"}"#, #"{"steps":1.5}"#,
                      #"{"steps":true}"#, #"{"steps":null}"#, #"{"steps":-9223372036854775808}"#,
                      #"{"percent":-1}"#, #"{"percent":101}"#, #"{"points":0}"#, #"{"points":101}"#,
                      #"{"steps":1,"percent":50}"#, #"{"steps":1,"note":"x"}"#, #"{"level":3}"#,
                      "{}", "null", "true", "1", #""up""#, "[1]"] {
            let actions = try control(#"{"volume":\#(value),"express":{"expression":"happy"}}"#)
            XCTAssertEqual(actions.volume, .invalid, value)
            XCTAssertEqual(actions.express?.expression, "happy", value)
        }
        XCTAssertEqual(try control(#"{"volume":{"steps":30}}"#).volume, .invalid)
        XCTAssertThrowsError(try HermesDeviceActions.parse(
            "CAROT_ACTIONS\n" + #"{"volume":{"steps":1},"look":"yes"}"# + "\nこれくらいでどう？"))
    }

    func testVolumeWaitsForTheConfirmedReply() throws {
        let actions = try control(#"{"volume":{"steps":1},"express":{"expression":"happy"}}"#)
        XCTAssertNil(actions.withoutVolume.volume)
        XCTAssertEqual(actions.withoutVolume.express, actions.express)
        let rest = actions.subtracting(actions.withoutVolume)
        XCTAssertEqual(rest.volume, .steps(1))
        XCTAssertNil(rest.express)
        XCTAssertFalse(rest.isEmpty)
        XCTAssertTrue(try control(#"{"volume":{"steps":1}}"#).withoutVolume.isEmpty)
        XCTAssertTrue(actions.subtracting(actions).isEmpty)
    }

    func testVolumeIsAdjustedThroughTheRobotButNeverWithACaptureOrAnUnreadableRequest() async throws {
        let audio = VolumeOutputFake(), h = RobotLinkHarness()
        await h.connectReady(status: robotStatus(flags: [.link, .volumeReady]), capabilities: 6)
        let tools = RobotConversationToolProvider(
            motion: MotionControllerSpy(), volume: VolumeController(link: h.link, audio: audio, clock: h.clock))
        for ignored in [#"{"look":true,"volume":{"steps":1}}"#, #"{"volume":{"steps":30}}"#] {
            let feedback = try await tools.perform(try control(ignored))
            XCTAssertNil(feedback.volume, ignored)
        }
        XCTAssertTrue(h.transport.commands.isEmpty)

        let actions = try control(#"{"volume":{"steps":-1}}"#)
        let adjusting = Task { try await tools.perform(actions) }
        await h.drain()
        XCTAssertEqual(h.transport.commands, [.volume(.down)])
        audio.outputVolume = 0.45
        await h.clock.advance(by: 0.04)
        let feedback = try await adjusting.value
        XCTAssertEqual(feedback.volume, .changed)

        let withoutRobot = try await RobotConversationToolProvider(motion: MotionControllerSpy()).perform(actions)
        XCTAssertEqual(withoutRobot.volume, .unavailable)
    }

    /// Hermes に見せる例が、端末で読める形と同じであること。音量は音声のターンだけに教える。
    func testVoicePersonaTeachesAVolumeControlTheAppCanRead() throws {
        let voice = HermesConversationInstructions.voiceDevicePersona
        XCTAssertTrue(voice.hasPrefix(HermesConversationInstructions.devicePersona))
        XCTAssertFalse(HermesConversationInstructions.devicePersona.contains("volume"))
        let example = try XCTUnwrap(voice.range(of: "CAROT_ACTIONS\n{\"volume\""))
        let lines = voice[example.lowerBound...].split(separator: "\n").prefix(3).joined(separator: "\n")
        let parsed = try XCTUnwrap(HermesDeviceActions.parse(lines))
        XCTAssertEqual(parsed.actions.volume, .steps(-2))
        XCTAssertFalse(parsed.speech.isEmpty)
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

@MainActor
private final class VolumeOutputFake: VolumeOutputReading {
    var outputVolume: Float = 0.5
    var events: AsyncStream<AudioSessionEvent> { AsyncStream { _ in } }
}
