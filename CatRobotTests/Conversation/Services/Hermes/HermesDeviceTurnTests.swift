import ImageIO
import XCTest
@testable import CatRobot

/// Hermes の返事が頼んだ動作を、その返事のターンの中で動かす。通信だけを台本にし、会話の service と端末の動作はそのまま使う。
@MainActor
final class HermesDeviceTurnTests: XCTestCase {
    private static let smile = "CAROT_ACTIONS\n" + #"{"express":{"expression":"happy","hold_seconds":8}}"# + "\nうん。"

    /// 確定した返事で動かす経路と、流れてきた指示で早く動かす経路は別の Task を通る。どちらも呼び出し元のターンを引き継ぐ。
    func testEachReplyActsInItsOwnTurnAndNeverReusesAnEarlierOne() async throws {
        for streamed in [false, true] {
            let runs = ["run-1", "run-2", "run-3"], turns = [MotionTurnID(), MotionTurnID(), nil]
            let device = DeviceActionRecorder(HermesDeviceFeedback())
            let server = FakeHermesServer(
                runs: runs.map(hermesAccepted),
                polls: Dictionary(uniqueKeysWithValues: runs.map { ($0, [.gated($0, hermesRun($0, "completed", output: Self.smile))]) }),
                events: streamed ? Dictionary(uniqueKeysWithValues: runs.map { ($0, Self.stream(Self.smile, run: $0)) }) : [:])
            let service = makeService(server) { try await device.perform($0) }
            for (index, turn) in turns.enumerated() {
                let reply = Task {
                    try await MotionTurnContext.$current.withValue(turn) { try await self.words(service, "ねえ") }
                }
                await server.waitUntilBlocked(runs[index])
                if streamed {
                    let early = await pollUntil { await device.turns.count == index + 1 }
                    XCTAssertTrue(early, "a streamed directive acts before its run completes")
                }
                await server.release(runs[index])
                let spoken = try await reply.value
                XCTAssertEqual(spoken, ["うん。"])
            }
            let recorded = await device.turns
            XCTAssertEqual(recorded, turns, "streamed=\(streamed)")
        }
    }

    func testEarlyMotionAndExpressionStopOnFailureOrCancellationBeforeSpeech() async {
        for cancel in [false, true] {
            let robot = MotionHarness(), face = FaceExpressionHarness()
            let observer = ReplyTurnMulticaster([robot.motion, face.sut])
            let device = RobotDeviceActionPerformer(motion: robot.motion, expressions: face.sut)
            let control = "CAROT_ACTIONS\n" + #"{"express":{"expression":"happy"},"move_head":{"gesture":"nod","intensity":"large"}}"# + "\n"
            let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                polls: ["run-1": [.gated("finish", hermesRun("run-1", "failed"))]],
                events: ["run-1": Self.stream(control, run: "run-1")])
            let service = makeService(server) { try await device.perform($0) }
            let speaker = ControlledSpeaker()
            let playback = ReplyPlaybackCoordinator(reply: MotionReplyGenerator(base: service, motion: observer),
                                                    speaker: speaker, motion: observer)
            let reply = Task { try await playback.run(prompt: "うなずいて", trace: nil, onUpdate: { _ in }) }
            await server.waitUntilBlocked("finish")
            let started = await pollUntil { !robot.gestureCommands.isEmpty && face.sut.heldExpression == .happy }
            XCTAssertTrue(started)
            await robot.startCycle()
            if cancel { reply.cancel() }
            await server.release("finish")
            do { _ = try await reply.value; XCTFail("返事は完了しない") }
            catch {
                XCTAssertEqual(error as? ConversationServiceError, cancel ? .cancelled : .modelGenerationFailed)
            }
            await robot.drain()
            let texts = await speaker.texts
            XCTAssertTrue(texts.isEmpty)
            XCTAssertNil(face.sut.heldExpression)
            XCTAssertEqual(robot.sentCommands.filter { $0 == .stop }.count, 1)
        }
    }

    /// 取り消した返事の動作が遅れて届いても、前のターンのまま扱われ、次の返事の表情を変えない。
    func testALateActionFromACancelledReplyCannotTouchTheNextTurn() async throws {
        let face = FaceExpressionHarness(), gate = ConversationTestGate(), seen = TurnLog()
        addTeardownBlock { await gate.open() }
        let performer = RobotDeviceActionPerformer(motion: NoopRobotMotionController(), expressions: face.sut)
        let server = FakeHermesServer(
            runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
            polls: ["run-1": [hermesRun("run-1", "completed", output: Self.smile.replacingOccurrences(of: "happy", with: "sorry"))],
                    "run-2": [.gated("second", hermesRun("run-2", "completed", output: Self.smile))]])
        let service = makeService(server) { actions in
            await seen.record(MotionTurnContext.current)
            await gate.wait()
            // An uncooperative device ignores the cancellation, so only the turn protects the next reply.
            let result = await Task { try await performer.perform(actions) }.result
            await seen.finish()
            return try result.get()
        }
        let old = face.begin()
        let cancelled = Task {
            try await MotionTurnContext.$current.withValue(old) { try await self.words(service, "前の話") }
        }
        guard await pollUntil(timeout: .seconds(3), { await seen.turns.count == 1 }) else {
            cancelled.cancel()
            await gate.open()
            return XCTFail("最初の返事の動作が届かなかった")
        }
        cancelled.cancel()
        let next = face.begin()
        let reply = Task {
            try await MotionTurnContext.$current.withValue(next) { try await self.words(service, "次の話") }
        }
        await gate.open()
        await server.waitUntilBlocked("second")
        _ = await cancelled.result
        let ranLate = await pollUntil { await seen.finished == 1 }
        XCTAssertTrue(ranLate, "the late action has finished while the next reply is still open")
        XCTAssertNil(face.sut.heldExpression, "the cancelled reply's expression belongs to a finished turn")
        await server.release("second")
        _ = try await reply.value
        XCTAssertEqual(face.sut.heldExpression, .happy)
        let recorded = await seen.turns
        XCTAssertEqual(recorded, [old, next])
        await face.clock.advance(by: 7.99)
        XCTAssertEqual(face.sut.heldExpression, .happy, "hold_seconds arrives through the reply's JSON")
        await face.clock.advance(by: 0.01)
        XCTAssertNil(face.sut.heldExpression)
    }

    func testACapturedImageReachesHermesOnceAndTheSameReplyContinues() async throws {
        let camera = ImmediateSnapshotCamera()
        let (look, turn, server, spoken) = try await photoReply(camera)
        XCTAssertEqual(spoken, ["続きだよ。"])
        XCTAssertEqual(camera.requests, 1)
        let parts = try await continuationParts(server)
        let images = parts.compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String }
        XCTAssertEqual(images.count, 1)
        let encoded = try XCTUnwrap(images.first?.components(separatedBy: "base64,").last)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(try XCTUnwrap(Data(base64Encoded: encoded)) as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 4)
        XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int ?? 1, 1)
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertTrue(look.isLooking)
        look.generationFinished(turn, outcome: .success)
        XCTAssertFalse(look.isLooking)
    }

    func testPermissionFailureSendsOnlyTextAndTheReplyContinues() async throws {
        let (look, _, server, spoken) = try await photoReply(ImmediateSnapshotCamera(error: .permissionRequired))
        XCTAssertEqual(spoken, ["続きだよ。"])
        let parts = try await continuationParts(server)
        XCTAssertFalse(parts.contains { $0["image_url"] != nil })
        XCTAssertTrue(parts.compactMap { $0["text"] as? String }.joined().contains("カメラを許可"))
        XCTAssertFalse(look.isLooking)
    }

    // MARK: - 台本

    private func photoReply(_ camera: ImmediateSnapshotCamera) async throws
        -> (look: LookCoordinator, turn: MotionTurnID, server: FakeHermesServer, spoken: [String]) {
        let look = LookCoordinator(camera: camera, clock: SystemRobotClock()), turn = MotionTurnID()
        look.setVisible(true)
        look.beginTurn(turn)
        let performer = RobotDeviceActionPerformer(motion: NoopRobotMotionController(), look: look)
        let server = FakeHermesServer(
            runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
            polls: ["run-1": [hermesRun("run-1", "completed", output: "CAROT_ACTIONS\n" + #"{"look":true}"#)],
                    "run-2": [hermesRun("run-2", "completed", output: "続きだよ。")]])
        let service = makeService(server) { try await performer.perform($0) }
        let spoken = try await MotionTurnContext.$current.withValue(turn) { try await words(service, "これ何？") }
        return (look, turn, server, spoken)
    }

    /// 撮影の後に送った続きの要求の中身。文字だけのときも同じ形にそろえる。
    private func continuationParts(_ server: FakeHermesServer) async throws -> [[String: Any]] {
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 2)
        let input = try XCTUnwrap(posts.last?.jsonObject?["input"])
        if let text = input as? String { return [["text": text]] }
        let content = try XCTUnwrap((input as? [[String: Any]])?.first?["content"])
        if let text = content as? String { return [["text": text]] }
        return try XCTUnwrap(content as? [[String: Any]])
    }

    private func makeService(_ server: FakeHermesServer,
                             device: @escaping @Sendable (HermesDeviceActions) async throws -> HermesDeviceFeedback)
        -> HermesConversationService {
        let connection = HermesConnection(endpoint: URL(string: "https://hermes.test/")!, credential: HermesCredential(apiKey: "client-key"))
        return HermesConversationService(
            connection: { connection }, transport: server, records: InMemoryHermesSessionRecordStore(), clock: SteppingHermesClock(),
            timing: HermesConversationTiming(pollInterval: .seconds(1), turnDeadline: .seconds(10), submitRetryDelay: .seconds(1)),
            deviceActions: device)
    }

    private func words(_ service: HermesConversationService, _ utterance: String) async throws -> [String] {
        try await collectMotionSnapshots(service.streamReply(to: utterance))
    }

    private static func stream(_ text: String, run: String) -> FakeHermesServer.EventScript {
        .lines([hermesDeltaLine(text, run: run)], holdOpen: true)
    }
}

private actor TurnLog {
    private(set) var turns: [MotionTurnID?] = []
    private(set) var finished = 0
    func finish() { finished += 1 }
    func record(_ turn: MotionTurnID?) { turns.append(turn) }
}
