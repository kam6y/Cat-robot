import Foundation
import XCTest
@testable import CatRobot

/// 通常会話の Hermes adapter。fake の Hermes API で、送るもの・採用する出力・取消・session の継続を確かめる。
final class HermesConversationServiceTests: XCTestCase {
    private static let quieter = "CAROT_ACTIONS\n" + #"{"volume":{"steps":-2}}"# + "\nこれくらいでどうかな？"

    func testNoVolumeWhileStreaming() async throws {
        let gate = ConversationTestGate()
        let device = DeviceActionRecorder(.init(volume: .changed), gate: gate)
        let early = Self.quieter.replacingOccurrences(of: "-2", with: "3")
        let (server, service) = streamedTurn(early, cut: 22, final: Self.quieter, device: device)
        let output = try await ReplyInputContext.$isVoice.withValue(true) {
            try await service.streamReplyDrafts(to: "少し小さくして")
        }
        let drafts = try XCTUnwrap(output)
        let log = DraftLog()
        let reader = Task { for try await draft in drafts { await log.append(draft) } }
        await server.waitUntilBlocked("first-final")
        await robotDrain()
        let before = await device.plans
        XCTAssertTrue(before.isEmpty)
        await server.release("first-final")
        let started = await pollUntil { await device.plans.count > 0 }
        let unsaid = await log.drafts
        XCTAssertTrue(started)
        XCTAssertTrue(unsaid.isEmpty)
        await gate.open()
        try await reader.value
        let plans = await device.plans
        let heard = await log.drafts
        let posts = await server.runPosts
        XCTAssertEqual(plans.compactMap(\.volume), [.steps(-2)])
        XCTAssertEqual(heard, [.confirmed("これくらいでどうかな？")])
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.jsonObject?["instructions"] as? String, HermesConversationInstructions.voiceDevicePersona)
    }

    func testTypedInputAndHistoryNeverPress() async throws {
        let device = DeviceActionRecorder(.init(volume: .changed))
        let server = FakeHermesServer(runs: [hermesAccepted("r")],
                                      polls: ["r": [hermesRun("r", "completed", output: Self.quieter)]])
        let answer = try await collectReplies(try await makeService(server, device: device).streamReply(to: "下げて"))
        XCTAssertTrue(answer.last?.contains("声で") == true)
        let posts = await server.runPosts
        XCTAssertEqual(posts.first?.jsonObject?["instructions"] as? String, HermesConversationInstructions.devicePersona)
        let history = try storedHistory([["role": "user", "content": "下げて"], ["role": "assistant", "content": Self.quieter]])
        let saved = makeService(FakeHermesServer(history: [history]), records: continued(), device: device)
        let transcript = try await saved.transcript()
        XCTAssertEqual(transcript.last, .init(speaker: .cat, text: "これくらいでどうかな？"))
        let plans = await device.plans
        XCTAssertTrue(plans.isEmpty)
    }

    func testVoiceConfirmsOnlyObservedChangesAndNeverRepeatsAPost() async throws {
        for result: VolumeResult? in [.changed, .atLimit, .alreadyNear, .unavailable, .unconfirmed, nil] {
            let device = DeviceActionRecorder(.init(volume: result))
            let server = FakeHermesServer(runs: [hermesAccepted("r")],
                                          polls: ["r": [hermesRun("r", "completed", output: Self.quieter)]])
            let service = makeService(server, device: device)
            let answer = try await ReplyInputContext.$isVoice.withValue(true) {
                try await collectReplies(try await service.streamReply(to: "下げて"))
            }
            let plans = await device.plans
            let posts = await server.runPosts
            XCTAssertEqual(answer.count, 1)
            XCTAssertEqual(answer.last == "これくらいでどうかな？", result == .changed)
            XCTAssertEqual(plans.compactMap(\.volume), [.steps(-2)])
            XCTAssertEqual(posts.count, 1)
        }
    }

    func testAProvisionalOrdinaryAnswerPreventsALateVolumeAction() async throws {
        let device = DeviceActionRecorder(.init(volume: .changed))
        let (server, service) = streamedTurn("おはよう。", cut: 2, final: Self.quieter, device: device)
        let output = try await ReplyInputContext.$isVoice.withValue(true) {
            try await service.streamReplyDrafts(to: "おはよう")
        }
        let drafts = try XCTUnwrap(output)
        let log = DraftLog()
        let reader = Task { for try await draft in drafts { await log.append(draft) } }
        await server.waitUntilBlocked("first-final")
        let spoke = await pollUntil { await !log.drafts.isEmpty }
        XCTAssertTrue(spoke)
        await server.release("first-final")
        try await reader.value
        let heard = await log.drafts
        let plans = await device.plans
        XCTAssertFalse(heard.contains(.confirmed("これくらいでどうかな？")))
        XCTAssertEqual(heard.last, .replacement("音量はそのままだよ。もう一度頼んでくれる？"))
        XCTAssertTrue(plans.isEmpty)
    }

    func testRepeatedSegmentsOnlyAdjustOnce() async throws {
        let events = Self.streamed(Self.quieter, cut: 8)
            + [#"data: {"event":"message.interim","run_id":"run-1"}"#]
            + Self.streamed(Self.quieter, cut: 29)
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
            polls: ["run-1": [hermesRun("run-1", "completed", output: Self.quieter)]],
            events: ["run-1": .lines(events, holdOpen: true)])
        let device = DeviceActionRecorder(.init(volume: .changed))
        let service = makeService(server, device: device)
        let response = try await ReplyInputContext.$isVoice.withValue(true) {
            try await collectReplies(try await service.streamReply(to: "二段下げて"))
        }
        XCTAssertEqual(response, ["これくらいでどうかな？"])
        let plans = await device.plans
        XCTAssertEqual(plans.compactMap(\.volume), [.steps(-2)])
    }

    func testCameraTakesPrecedenceOverVolume() async throws {
        let both = "CAROT_ACTIONS\n" + #"{"volume":{"steps":1},"look":true}"#
        let device = DeviceActionRecorder(.init(cameraMessage: "撮影できません。"))
        let server = FakeHermesServer(runs: [hermesAccepted("r"), hermesAccepted("p")],
            polls: ["r": [hermesRun("r", "completed", output: both)],
                    "p": [hermesRun("p", "completed", output: "今は見えないよ。")]])
        let service = makeService(server, device: device)
        let answer = try await ReplyInputContext.$isVoice.withValue(true) {
            try await collectReplies(try await service.streamReply(to: "見て"))
        }
        XCTAssertEqual(answer, ["今は見えないよ。"])
        let plans = await device.plans
        XCTAssertEqual(plans.count, 1)
        XCTAssertNil(plans.first?.volume)
        XCTAssertEqual(plans.first?.look, true)
    }
    private let connection = HermesConnection(endpoint: URL(string: "https://hermes.test:8443/")!,
                                              credential: HermesCredential(apiKey: "client-key"))
    private let otherConnection = HermesConnection(endpoint: URL(string: "https://other.test/")!,
                                                   credential: HermesCredential(apiKey: "other-key"))
    private static let runNotFound =
        #"{"error":{"message":"Run not found: run-orphan","type":"invalid_request_error","param":null,"code":"run_not_found"}}"#
    private static let sessionNotFound = FakeHermesServer.Reply.json(404, #"{"error":{"code":"session_not_found"}}"#)

    private func makeService(_ server: FakeHermesServer,
                             records: any HermesSessionRecordStore = InMemoryHermesSessionRecordStore(),
                             connection: HermesConnection?? = nil,
                             provider: (@Sendable () async -> HermesConnection?)? = nil,
                             deadline: Duration = .seconds(10),
                             sessionIDs: [String] = ["catrobot-s1", "catrobot-s2", "catrobot-s3"],
                             keys: [UUID] = (0..<5).map { _ in UUID() },
                             clock: any HermesClock = SteppingHermesClock(),
                             device: DeviceActionRecorder? = nil) -> HermesConversationService {
        let resolved = connection ?? self.connection
        let current: @Sendable () async -> HermesConnection?
        if let provider { current = provider } else { current = { resolved } }
        let ids = Sequenced(sessionIDs), uuids = Sequenced(keys)
        var deviceActions: (@Sendable (HermesDeviceActions) async throws -> HermesDeviceFeedback)?
        if let device { deviceActions = { try await device.perform($0) } }
        return HermesConversationService(
            connection: current,
            transport: server,
            records: records,
            clock: clock,
            timing: HermesConversationTiming(pollInterval: .seconds(1), turnDeadline: deadline, submitRetryDelay: .seconds(1)),
            makeSessionID: { ids.next() },
            makeIdempotencyKey: { uuids.next() },
            deviceActions: deviceActions)
    }

    private func continued(_ sessionID: String = "catrobot-old", unsettled: [String] = []) -> InMemoryHermesSessionRecordStore {
        InMemoryHermesSessionRecordStore(HermesSessionRecord(origin: connection.origin, sessionID: sessionID,
                                                             hasTurns: true, unsettledRunIDs: unsettled))
    }

    func testPersistentPollOutageReturnsBeforeTheTurnDeadlineAndKeepsTheReceipt() async throws {
        let clock = SteppingHermesClock()
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("offline")], polls: ["offline": [.transportFailure]])
        let service = makeService(server, records: records, deadline: .seconds(90), clock: clock)
        let start = await clock.now()
        let error = await failure(of: try await service.streamReply(to: "まだいる？"))
        let elapsed = await clock.now().timeIntervalSince(start)
        XCTAssertEqual(error as? ConversationServiceError, .modelUnreachable)
        XCTAssertLessThan(elapsed, 30)
        let saved = await records.record
        XCTAssertEqual(saved?.unsettledRunIDs, ["offline"])
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
        let stopped = await pollUntil { await !server.stops.isEmpty }
        XCTAssertFalse(stopped, "a network failure is not a request to cancel an accepted run")
    }

    func testHealthyPollsResetTheOfflineBudgetWithoutShorteningSlowReplies() async throws {
        let failures = Array(repeating: FakeHermesServer.Reply.transportFailure, count: 12)
        let running = hermesRun("slow", "running")
        let script = failures + [running] + failures + [running, hermesRun("slow", "completed", output: "お待たせ")]
        let server = FakeHermesServer(runs: [hermesAccepted("slow")], polls: ["slow": script])
        let service = makeService(server, deadline: .seconds(90))
        let result = try await collectReplies(try await service.streamReply(to: "詳しく"))
        XCTAssertEqual(result, ["お待たせ"])
    }

    func testStreamedWordsButNotKeepaliveResetTheOfflineBudget() async throws {
        for words in [true, false] {
            let failures = Array(repeating: FakeHermesServer.Reply.transportFailure, count: 10)
            let script = failures + [.gated("middle", .transportFailure)] + failures
                + [hermesRun("slow", "completed", output: "お待たせ")]
            let line = words ? hermesDeltaLine("お待たせ", run: "slow") : ": keepalive"
            let server = FakeHermesServer(runs: [hermesAccepted("slow")], polls: ["slow": script],
                                          events: ["slow": .gatedLine("progress", line)])
            let service = makeService(server, deadline: .seconds(90))
            let stream = try await service.streamReply(to: "詳しく")
            await server.waitUntilBlocked("middle")
            await server.release("progress")
            await server.waitForClosedEventStreams(1)
            await server.release("middle")
            let observed = await server.closedEventStreams
            XCTAssertEqual(observed, 1)
            do {
                let answer = try await collectReplies(stream)
                XCTAssertTrue(words, "keepalive does not indicate progress")
                XCTAssertEqual(answer, ["お待たせ"])
            } catch {
                XCTAssertEqual(error as? ConversationServiceError, .modelUnreachable)
                XCTAssertFalse(words, "words must extend the poll budget")
            }
        }
    }

    func testOfflineSubmissionStaysUncertainWithoutChangingTheIdempotencyKey() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer()
        let service = makeService(server, records: records, deadline: .seconds(90))
        let error = await failure(of: try await service.streamReply(to: "まだ？"))
        XCTAssertEqual(error as? ConversationServiceError, .modelUnreachable)
        let saved = await records.record
        XCTAssertEqual(saved?.hasUncertainSubmission, true)
        let posts = await server.runPosts
        XCTAssertLessThan(posts.count, 30)
        XCTAssertEqual(Set(posts.compactMap { $0.headers["Idempotency-Key"] }).count, 1)
    }

    private static let interrupted = FakeHermesServer.Reply.json(200,
        #"{"run_id":"run-1","status":"unknown","session_id":"catrobot-s1","admission_id":"a1","execution_generation":3}"#)

    func testRecoveryRechecksAccountAndConversationBeforeSendingEvenAfterASlowRead() async throws {
        for reset in [false, true] {
            let box = ConnectionBox(connection)
            let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                polls: ["run-1": [Self.interrupted, .gated("check", Self.interrupted)]])
            let service = makeService(server, provider: { box.get() })
            _ = await failure(of: try await service.streamReply(to: "ねえ"))
            guard case .interrupted(let id?) = await service.memoryState() else { return XCTFail("no confirmation") }
            let task = Task { try await service.resolveInterruptedRun(id) }
            let held = await pollUntil { await server.isBlocked("check") }
            XCTAssertTrue(held)
            if reset {
                await service.reset()
            } else {
                box.set(HermesConnection(endpoint: connection.endpoint, credential: HermesCredential(apiKey: "new-key")))
            }
            await server.release("check")
            _ = await task.result
            let requests = await server.requests
            XCTAssertEqual(requests.map(\.method), ["POST", "GET", "GET"])
            let state = await service.memoryState()
            XCTAssertEqual(state, reset ? .ready : .interrupted(resolutionID: nil))
        }
    }

    func testACompactedConversationStillOwnsItsUnknownReceiptAfterRelaunch() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")], polls: ["run-1": [Self.interrupted]],
                                     history: [.json(200, #"{"session_id":"new-tip","data":[]}"#)])
        let service = makeService(server, records: records)
        _ = await failure(of: try await service.streamReply(to: "最初"))
        let reopened = makeService(server, records: records)
        try await reopened.prepareMemory()
        let error = await failure(of: try await reopened.streamReply(to: "続き"))
        XCTAssertEqual(error as? ConversationMemoryError, .unavailable)
        let saved = await records.record
        XCTAssertEqual(saved?.sessionID, "new-tip")
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
    }

    @MainActor
    func testPhotoRefusalCannotRestoreAnAlreadySubmittedQuestion() async {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), .json(401, "{}")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: Self.lookAndSmile)]])
        let service = makeService(server, device: device)
        let h = ConversationHarness(replyOverride: service, memory: service)
        h.sut.updateTypedText("見て")
        await h.sut.submitTypedText("見て")
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(h.sut.viewState.typedText, "")
        await h.sut.shutdown()
    }

    func testUnknownFirstRunStopsOnlyItsOutstandingPhoto() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let (server, service) = earlyPhotoTurn(first: Self.interrupted,
                                               second: .cooperativelyGated("second-poll"), device: device)
        let stream = try await service.streamReply(to: "見て")
        await server.waitUntilBlocked("first-final")
        await server.waitUntilBlocked("second-poll")
        await server.release("first-final")
        let error = await failure(of: stream)
        XCTAssertEqual(error as? ConversationMemoryError, .unavailable)
        let stopped = await pollUntil { await Self.stopPaths(server) == ["/v1/runs/run-2/stop"] }
        XCTAssertTrue(stopped)
    }

    private func failure(of stream: AsyncThrowingStream<String, Error>) async -> Error? {
        do { _ = try await collectReplies(stream); return nil } catch { return error }
    }

    // MARK: - 設定と availability

    func testMissingConnectionIsReportedWithoutAnyRequestOrFallback() async throws {
        let server = FakeHermesServer()
        let service = makeService(server, connection: .some(nil))
        let availability = await service.availability()
        XCTAssertEqual(availability, .hermesNotConfigured)
        do { _ = try await service.streamReply(to: "こんにちは"); XCTFail("no reply without a configured Hermes") }
        catch { XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesNotConfigured)) }
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    /// 401 の後はアプリ内の設定へ案内する。鍵が変わるまでその案内を続ける。
    func testARejectedKeyIsReportedUntilTheKeyChanges() async throws {
        let box = ConnectionBox(connection)
        let server = FakeHermesServer(runs: [.json(401, #"{"error":{"code":"unauthorized"}}"#)])
        let service = makeService(server, provider: { box.get() })
        let error = await failure(of: try await service.streamReply(to: "ねえ"))
        XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        let rejected = await service.availability()
        XCTAssertEqual(rejected, .hermesUnauthorized)
        box.set(HermesConnection(endpoint: connection.endpoint, credential: HermesCredential(apiKey: "new-key")))
        let renewed = await service.availability()
        XCTAssertEqual(renewed, .available)
    }

    /// 前のキーで始めたターンに遅れて届いた 401 は、今のキーの拒否の記録を上書きしない（拒否は接続ごとに覚える）。そのターンもそれ以上は送らない。
    func testALateRefusalForAnEarlierKeyDoesNotHideTheCurrentKeysRefusal() async throws {
        let box = ConnectionBox(connection)
        let unauthorized = FakeHermesServer.Reply.json(401, #"{"error":{"code":"unauthorized"}}"#)
        let server = FakeHermesServer(stops: ["run-old": [.gated("stop", unauthorized)]], history: [unauthorized])
        let service = makeService(server, records: continued(unsettled: ["run-old"]), provider: { box.get() })
        let stream = try await service.streamReply(to: "ねえ")
        let consumer = Task { try await collectReplies(stream) }
        await server.waitUntilBlocked("stop")

        box.set(HermesConnection(endpoint: connection.endpoint, credential: HermesCredential(apiKey: "new-key")))
        do {
            _ = try await service.transcript()
            XCTFail("the new key is refused too")
        } catch {
            XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        }
        await server.release("stop")
        guard case .failure(let turnError) = await consumer.result else { return XCTFail("the earlier turn ends with the refusal") }
        XCTAssertEqual(turnError as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        let availability = await service.availability()
        XCTAssertEqual(availability, .hermesUnauthorized, "the current key's refusal is kept")
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs/run-old/stop", "GET /api/sessions/catrobot-old/messages"],
                       "nothing more is sent with either refused key")
    }

    /// 401 を受けたときに今の接続を読めなくても（端末のロック中は Keychain を読めない）、その接続の拒否として覚える。
    func testARefusalWhileTheCurrentConnectionCannotBeReadIsStillRemembered() async throws {
        let box = ConnectionBox(connection)
        let unauthorized = FakeHermesServer.Reply.json(401, #"{"error":{"code":"unauthorized"}}"#)
        let server = FakeHermesServer(stops: ["run-old": [.gated("stop", unauthorized)]])
        let service = makeService(server, records: continued(unsettled: ["run-old"]), provider: { box.get() })
        let stream = try await service.streamReply(to: "ねえ")
        let consumer = Task { try await collectReplies(stream) }
        await server.waitUntilBlocked("stop")

        box.set(nil)
        await server.release("stop")
        guard case .failure(let turnError) = await consumer.result else { return XCTFail("the turn ends with the refusal") }
        XCTAssertEqual(turnError as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        box.set(connection)
        let availability = await service.availability()
        XCTAssertEqual(availability, .hermesUnauthorized, "the refused key is not used again without an explicit check")
        do {
            _ = try await service.streamReply(to: "もう一度")
            XCTFail("nothing is sent with the refused key")
        } catch {
            XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        }
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs/run-old/stop"])
    }

    /// 今の接続を読めないあいだに前のキーへ遅れて届いた 401 も、今のキーの拒否を消さない（読めないあいだはどちらのキーが今か分からない）。
    func testALateRefusalForAnEarlierKeyWhileTheConnectionCannotBeReadKeepsTheCurrentKeysRefusal() async throws {
        let box = ConnectionBox(connection)
        let newKey = HermesConnection(endpoint: connection.endpoint, credential: HermesCredential(apiKey: "new-key"))
        let unauthorized = FakeHermesServer.Reply.json(401, #"{"error":{"code":"unauthorized"}}"#)
        let server = FakeHermesServer(stops: ["run-old": [.gated("stop", unauthorized)]], history: [unauthorized])
        let service = makeService(server, records: continued(unsettled: ["run-old"]), provider: { box.get() })
        let stream = try await service.streamReply(to: "ねえ")
        let consumer = Task { try await collectReplies(stream) }
        await server.waitUntilBlocked("stop")

        box.set(newKey)
        do {
            _ = try await service.transcript()
            XCTFail("the new key is refused too")
        } catch {
            XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        }
        box.set(nil)
        await server.release("stop")
        guard case .failure(let turnError) = await consumer.result else { return XCTFail("the earlier turn ends with the refusal") }
        XCTAssertEqual(turnError as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        box.set(newKey)
        let availability = await service.availability()
        XCTAssertEqual(availability, .hermesUnauthorized, "the current key's refusal is kept")
        do {
            _ = try await service.streamReply(to: "もう一度")
            XCTFail("nothing is sent with the refused key")
        } catch {
            XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        }
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs/run-old/stop", "GET /api/sessions/catrobot-old/messages"],
                       "nothing more is sent with either refused key")
    }

    /// 設定はアプリを再起動せずに変わる。接続先と鍵はターンごとに読み、別の接続先には別の session を使う。
    func testEachTurnReadsTheCurrentConnectionAndAnotherOriginGetsItsOwnSession() async throws {
        let box = ConnectionBox(connection)
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: "やあ")],
                                              "run-2": [hermesRun("run-2", "completed", output: "こんにちは")]])
        let service = makeService(server, records: records, provider: { box.get() })
        _ = try await collectReplies(try await service.streamReply(to: "やあ"))
        box.set(otherConnection)
        _ = try await collectReplies(try await service.streamReply(to: "こんにちは"))
        let posts = await server.runPosts
        XCTAssertEqual(posts.map { $0.url.host }, ["hermes.test", "other.test"])
        XCTAssertEqual(posts.map { $0.headers["Authorization"] }, ["Bearer client-key", "Bearer other-key"])
        XCTAssertEqual(posts.map { $0.jsonBody?["session_id"] }, ["catrobot-s1", "catrobot-s2"])
        let record = await records.record
        XCTAssertEqual(record?.origin, otherConnection.origin)
        XCTAssertEqual(record?.sessionID, "catrobot-s2")
    }


    // MARK: - 1 ターン

    func testTurnPostsOneFixedIdentityAndYieldsOnlyTheCompletedOutput() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "running", output: "途中"),
                                                        hermesRun("run-1", "completed", output: "にゃん、元気だよ")]])
        let service = makeService(server)
        let outputs = try await collectReplies(try await service.streamReply(to: "  元気？ "))
        XCTAssertEqual(outputs, ["にゃん、元気だよ"])
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
        let body = try XCTUnwrap(posts.first?.jsonBody)
        XCTAssertEqual(body["input"], "元気？")
        XCTAssertEqual(body["session_id"], "catrobot-s1")
        XCTAssertEqual(body["instructions"], HermesConversationInstructions.persona)
        XCTAssertEqual(Set(body.keys), ["input", "session_id", "instructions"], "the local transcript is never uploaded")
        XCTAssertEqual(posts.first?.headers["Authorization"], "Bearer client-key")
        XCTAssertNotNil(posts.first?.headers["Idempotency-Key"])
        try await Task.sleep(for: .milliseconds(100))
        let stops = await server.stops
        XCTAssertTrue(stops.isEmpty, "a turn that finished normally is never stopped")
    }

    func testAnUtteranceOverTheLimitIsRefusedBeforeSending() async throws {
        let server = FakeHermesServer()
        let service = makeService(server)
        do { _ = try await service.streamReply(to: String(repeating: "あ", count: 4_001)); XCTFail("too long to send") }
        catch { XCTAssertEqual(error as? ConversationServiceError, .inputTooLong) }
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    /// 読み上げは 2000 字まで（SentenceReplyPlayback の上限）。超える返事は収まる最後の文末で切り、全文は Hermes の履歴に残る。
    func testAReplyTooLongToSpeakIsCutAtTheLastSentenceEndThatFits() async throws {
        let sentence = "あいうえお。"
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: String(repeating: sentence, count: 400))]])
        let outputs = try await collectReplies(try await makeService(server).streamReply(to: "長く話して"))
        // 失敗表示が 2000 字にならないよう、長さと一致を分けて確かめる。
        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual(outputs.first?.count, 1_998, "the longest run of whole sentences within 2000 characters")
        XCTAssertTrue(outputs.first == String(repeating: sentence, count: 333), "a prefix of the reply, cut at a sentence end")
    }

    func testLostAcceptanceIsRetriedWithTheSameKeyAndTheSameBody() async throws {
        let server = FakeHermesServer(runs: [.transportFailure, hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: "うん")]])
        let outputs = try await collectReplies(try await makeService(server).streamReply(to: "ねえ"))
        XCTAssertEqual(outputs, ["うん"])
        let posts = await server.runPosts
        guard posts.count == 2 else { return XCTFail("expected one resend of the same submission, got \(posts.count) posts") }
        XCTAssertEqual(posts.first?.headers["Idempotency-Key"], posts.last?.headers["Idempotency-Key"])
        XCTAssertEqual(posts.first?.body, posts.last?.body)
    }

    /// 受付が分からないまま期限を過ぎたら「返事の期限切れ」（宛先判定の通信断や Hermes の 429・503 と区別し、新しい会話の出口を出せる）。
    func testASubmissionThatNeverGetsAnAnswerTimesOutAndStaysUncertain() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer()
        let error = await failure(of: try await makeService(server, records: records, deadline: .seconds(5)).streamReply(to: "ねえ"))
        XCTAssertEqual(error as? ConversationServiceError, .replyTimedOut)
        let posts = await server.runPosts
        XCTAssertGreaterThan(posts.count, 1, "a lost acceptance is resent")
        XCTAssertEqual(Set(posts.map { $0.headers["Idempotency-Key"] }).count, 1, "every resend is the same submission")
        let record = await records.record
        XCTAssertEqual(record?.hasUncertainSubmission, true, "nobody knows whether Hermes admitted it")
        XCTAssertEqual(record?.hasTurns, false)
    }

    func testRefusedAdmissionFailsWithoutSendingANewKey() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [.json(409, #"{"error":{"code":"idempotency_key_conflict"}}"#)])
        let error = await failure(of: try await makeService(server, records: records).streamReply(to: "ねえ"))
        XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed)
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
        let record = await records.record
        XCTAssertEqual(record?.hasUncertainSubmission, false, "a refusal is an answer: nothing was admitted")
    }

    /// Hermes の 429 は同時実行の上限。既存の対応と同じく「少し待って」の案内にし、そのターンでは再送しない。
    func testABusyHermesIsReportedAsUnreachableForNowWithoutResending() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [.json(429, #"{"error":{"code":"rate_limit_exceeded"}}"#), hermesAccepted("run-never")])
        let error = await failure(of: try await makeService(server, records: records).streamReply(to: "ねえ"))
        XCTAssertEqual(error as? ConversationServiceError, .modelUnreachable)
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
        let record = await records.record
        XCTAssertEqual(record?.hasUncertainSubmission, false)
    }

    func testPollDisconnectsAreNotTreatedAsTheEndOfTheRun() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [.transportFailure, .transportFailure, hermesRun("run-1", "completed", output: "届いた")]])
        let outputs = try await collectReplies(try await makeService(server).streamReply(to: "ねえ"))
        XCTAssertEqual(outputs, ["届いた"])
    }

    func testInterruptedFailedAndRemoteCancelledRunsAreFailures() async throws {
        for status in ["interrupted", "failed", "cancelled"] {
            let server = FakeHermesServer(runs: [hermesAccepted("run-1")], polls: ["run-1": [hermesRun("run-1", status, output: "部分")]])
            let error = await failure(of: try await makeService(server).streamReply(to: "ねえ"))
            XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed, status)
        }
    }

    func testCompletedWithoutTextIsAFailure() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")], polls: ["run-1": [hermesRun("run-1", "completed", output: " ")]])
        let error = await failure(of: try await makeService(server).streamReply(to: "ねえ"))
        XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed)
    }

    func testDeadlineStopsTheRunAndReportsThatTheReplyDidNotArrive() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")], polls: ["run-1": [hermesRun("run-1", "running")]])
        let error = await failure(of: try await makeService(server, records: records, deadline: .seconds(5)).streamReply(to: "ねえ"))
        XCTAssertEqual(error as? ConversationServiceError, .replyTimedOut)
        await server.waitForRequest { $0.url.path.hasSuffix("/stop") }
        let stops = await server.stops
        XCTAssertEqual(stops.map(\.url.path), ["/v1/runs/run-1/stop"])
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, ["run-1"], "stopping is not an end; a later turn confirms it")
    }

    func testApprovalCannotBeAnsweredFromTheRobotSoTheRunIsStopped() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")], polls: ["run-1": [hermesRun("run-1", "waiting_for_approval")]])
        let error = await failure(of: try await makeService(server, records: records).streamReply(to: "ねえ"))
        XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed)
        await server.waitForRequest { $0.url.path.hasSuffix("/stop") }
        let stops = await server.stops
        XCTAssertEqual(stops.map(\.url.path), ["/v1/runs/run-1/stop"])
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, ["run-1"])
    }

    // MARK: - run の終わりの知らせ（event stream）

    private static func event(_ name: String, run: String = "run-1", fields: String = "") -> [String] {
        ["id: 0", #"data: {"event": "\#(name)", "run_id": "\#(run)", "timestamp": 1.0\#(fields)}"#, ""]
    }

    /// 起こされるまで poll の待ちが明けない時計で、ターンが有限の時間に終わるか（終わらなければ失敗にする）。
    /// 確かめた後は、ターンが終わるまで時計を起こし続ける（失敗した試験でも止まらないように）。
    private func reply(within seconds: TimeInterval, from service: HermesConversationService, to prompt: String,
                       clock: GatedSleepHermesClock, before: () async -> Void = {}) async throws -> Result<[String], Error> {
        let delivered = expectation(description: "the turn ends without waiting the poll interval")
        let finished = TurnFinished()
        let consumer = Task { () -> Result<[String], Error> in
            let result: Result<[String], Error>
            do { result = .success(try await collectReplies(try await service.streamReply(to: prompt))) }
            catch { result = .failure(error) }
            await finished.mark()
            delivered.fulfill()
            return result
        }
        await before()
        await fulfillment(of: [delivered], timeout: seconds)
        for _ in 0..<400 {
            if await finished.value { break }
            await clock.wake()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await consumer.value
    }

    /// run の終わりの event が届いたら、poll の間隔を待たずに状態を読み直す。話す文は GET の output だけで、event の文は使わない。
    /// event が poll の待ちより先に届いても失われない。stream の要求は状態の照会と同じ鍵で、event stream を求める。
    func testACompletionEventWakesThePollWithoutWaitingTheInterval() async throws {
        let clock = GatedSleepHermesClock()
        let server = FakeHermesServer(
            runs: [hermesAccepted("run-1")],
            polls: ["run-1": [.gated("first-poll", hermesRun("run-1", "running")),
                              hermesRun("run-1", "completed", output: "こんにちは")]],
            events: ["run-1": .lines([": open"] + Self.event("message.delta", fields: #", "delta": "こん""#)
                                     + Self.event("run.completed", fields: #", "output": "event の文""#), holdOpen: true)])
        let service = makeService(server, clock: clock)
        let result = try await reply(within: 2, from: service, to: "やあ", clock: clock) {
            await server.waitForClosedEventStreams(1)
            await server.release("first-poll")
        }
        XCTAssertEqual(try result.get(), ["こんにちは"])
        let polls = await server.requests.filter { $0.method == "GET" && $0.url.path == "/v1/runs/run-1" }
        XCTAssertEqual(polls.count, 2)
        let events = await server.eventRequests
        XCTAssertEqual(events.map(\.url.path), ["/v1/runs/run-1/events"])
        XCTAssertEqual(events.first?.headers["Accept"], "text/event-stream")
        XCTAssertEqual(events.first?.headers["Authorization"], "Bearer client-key")
    }

    /// 承認の待ちを知らせる event でも poll を起こし、今と同じく stop して失敗にする。
    func testAnApprovalEventWakesThePollIntoTheExistingStop() async throws {
        let clock = GatedSleepHermesClock()
        let server = FakeHermesServer(
            runs: [hermesAccepted("run-1")],
            polls: ["run-1": [hermesRun("run-1", "running"), hermesRun("run-1", "waiting_for_approval")]],
            events: ["run-1": .lines(Self.event("approval.request"), holdOpen: true)])
        let service = makeService(server, clock: clock)
        let result = try await reply(within: 2, from: service, to: "ファイルを消して", clock: clock)
        guard case .failure(let error) = result else { return XCTFail("an approval request is never answered") }
        XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed)
        let stops = await server.stops
        XCTAssertEqual(stops.map(\.url.path), ["/v1/runs/run-1/stop"])
    }

    /// event stream の 401 は、照会の 401 と同じく、この接続の拒否として記録する。拒否の後は照会も送信もしない。
    func testAnUnauthorizedEventStreamRefusesTheConnectionLikeAPoll() async throws {
        let clock = GatedSleepHermesClock()
        let server = FakeHermesServer(
            runs: [hermesAccepted("run-1")],
            polls: ["run-1": [hermesRun("run-1", "running"), hermesRun("run-1", "completed", output: "拒否の後に読んではいけない返事")]],
            events: ["run-1": .unauthorized])
        let service = makeService(server, clock: clock)
        let result = try await reply(within: 2, from: service, to: "ねえ", clock: clock)
        guard case .failure(let error) = result else { return XCTFail("the refused key ends the turn") }
        XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        let availability = await service.availability()
        XCTAssertEqual(availability, .hermesUnauthorized)
        // stream と最初の照会は並んで走るので、最初の照会が拒否の前に出ることはある。拒否の後の照会はない。
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertTrue(["POST /v1/runs", "GET /v1/runs/run-1"].starts(with: requests) && requests.first == "POST /v1/runs",
                      "no poll after the stream's refusal: \(requests)")
        let stops = await server.stops
        XCTAssertEqual(stops, [], "no stop under the refused key")
        let events = await server.eventRequests
        XCTAssertEqual(events.count, 1)
    }

    /// 照会が completed を返す途中で stream の 401 が届いたら、その completed は使わない（拒否が先に決まる）。
    func testAStreamRefusalDuringAPollThatReturnsCompletedWins() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
            polls: ["run-1": [.gated("completing-poll", hermesRun("run-1", "completed", output: "遅い返事"))]],
            capabilities: [.json(200, "{}")], events: ["run-1": .gatedRefusal("stream-401")])
        let service = makeService(server)
        let stream = try await service.streamReply(to: "ねえ")
        await server.waitUntilBlocked("completing-poll")
        await server.waitUntilBlocked("stream-401")
        await server.release("stream-401")
        await waitUntilRefused(service)
        await service.recheckAvailability()
        let availability = await service.availability()
        XCTAssertEqual(availability, .available)
        await server.release("completing-poll")
        let error = await failure(of: stream)
        XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs", "GET /v1/runs/run-1", "GET /v1/capabilities"])
        let availabilityAfterTurn = await service.availability()
        XCTAssertEqual(availabilityAfterTurn, .available)
    }

    func testARefusalDuringSubmissionPreventsOpeningTheEventStream() async throws {
        let server = FakeHermesServer(runs: [.gated("submission", hermesAccepted("run-1"))], history: [Self.refused])
        let service = makeService(server)
        let stream = try await service.streamReply(to: "ねえ")
        await server.waitUntilBlocked("submission")
        do { _ = try await service.transcript(); XCTFail("expected a refused history request") }
        catch { XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized)) }
        await server.release("submission")
        let error = await failure(of: stream)
        XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        let events = await server.eventRequests
        XCTAssertTrue(events.isEmpty, "a known-refused key cannot open a new event connection")
    }

    /// 文字の差分・途中の解説・tool の event・ほかの run の終わりでは poll を起こさない。
    func testTextToolAndOtherRunEventsNeverWakeThePoll() async throws {
        let clock = GatedSleepHermesClock()
        let lines = Self.event("message.delta", fields: #", "delta": "うん""#)
            + Self.event("message.interim", fields: #", "text": "調べています", "already_streamed": true"#)
            + Self.event("tool.started", fields: #", "tool": "web_search""#)
            + Self.event("run.completed", run: "run-other", fields: #", "output": "別の run""#)
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "running"), hermesRun("run-1", "completed", output: "うん")]],
                                      events: ["run-1": .lines(lines, holdOpen: true)])
        let service = makeService(server, clock: clock)
        let consumer = Task { try await collectReplies(try await service.streamReply(to: "ねえ")) }
        await clock.waitUntilAsleep()
        try? await Task.sleep(for: .milliseconds(200))
        let polls = await server.requests.filter { $0.url.path == "/v1/runs/run-1" }.count
        XCTAssertEqual(polls, 1, "only the end of this run wakes the poll")
        await clock.wake()
        let outputs = try await consumer.value
        XCTAssertEqual(outputs, ["うん"])
        let events = await server.eventRequests
        XCTAssertEqual(events.count, 1)
    }

    /// event stream が使えない（未対応・404・切断）ときは、今の poll だけで終わる。POST を送り直さない。
    func testAnUnavailableEventStreamFallsBackToThePoll() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "running"), hermesRun("run-1", "completed", output: "うん")]],
                                      events: ["run-1": .unavailable])
        let service = makeService(server)
        let outputs = try await collectReplies(try await service.streamReply(to: "ねえ"))
        XCTAssertEqual(outputs, ["うん"])
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
        let events = await server.eventRequests
        XCTAssertEqual(events.map(\.url.path), ["/v1/runs/run-1/events"])
    }

    /// 取り消したら event stream も閉じる。
    func testCancellingTheTurnClosesTheEventStream() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [.gated("poll", hermesRun("run-1", "completed", output: "遅い返事"))]],
                                      events: ["run-1": .lines([": open"], holdOpen: true)])
        let service = makeService(server)
        let consumer = Task { try await collectReplies(try await service.streamReply(to: "ねえ")) }
        await server.waitUntilBlocked("poll")
        let opened = await pollUntil { await server.eventRequests.count == 1 }
        XCTAssertTrue(opened)
        consumer.cancel()
        await server.waitForClosedEventStreams(1)
        let closed = await server.closedEventStreams
        XCTAssertEqual(closed, 1, "cancel closes the stream even while status is still in flight")
        await server.release("poll")
        _ = await consumer.result
    }

    /// 写真のターンは 2 回の run の両方で知らせを使う。1 回目の stream は、端末が動く前に閉じている。
    func testBothPhotoRunsWakeOnTheirEventsAndTheFirstStreamClosesBeforeTheDeviceActs() async throws {
        let clock = GatedSleepHermesClock()
        let gate = ConversationTestGate()
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "画像を取得しました。", jpeg: Data([0xFF, 0xD8])), gate: gate)
        let server = FakeHermesServer(
            runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
            polls: ["run-1": [hermesRun("run-1", "running"), hermesRun("run-1", "completed", output: Self.lookAndSmile)],
                    "run-2": [hermesRun("run-2", "running"), hermesRun("run-2", "completed", output: "見えたよ")]],
            events: ["run-1": .lines(Self.event("run.completed"), holdOpen: true),
                     "run-2": .lines(Self.event("run.completed", run: "run-2"), holdOpen: true)])
        let service = makeService(server, clock: clock, device: device)
        let result = try await reply(within: 3, from: service, to: "これ見て", clock: clock) {
            for _ in 0..<400 {
                if !(await device.plans.isEmpty) { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            let closedBeforeDevice = await server.closedEventStreams
            XCTAssertEqual(closedBeforeDevice, 1, "the first run's stream is closed before the camera works")
            await gate.open()
        }
        XCTAssertEqual(try result.get(), ["見えたよ"])
        let events = await server.eventRequests
        XCTAssertEqual(events.map(\.url.path), ["/v1/runs/run-1/events", "/v1/runs/run-2/events"])
    }

    // MARK: - 取消と遅延応答

    func testConsumerCancellationStopsTheRunAtOnceAndNeverAdoptsItsLateOutput() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [.gated("poll", hermesRun("run-1", "completed", output: "遅い返事"))]])
        let records = InMemoryHermesSessionRecordStore()
        let service = makeService(server, records: records)
        let stream = try await service.streamReply(to: "ねえ")
        let consumer = Task { try await collectReplies(stream) }
        await server.waitUntilBlocked("poll")
        let whileRunning = await records.record
        XCTAssertEqual(whileRunning?.unsettledRunIDs, ["run-1"], "an accepted run is remembered before it is polled")
        XCTAssertEqual(whileRunning?.hasTurns, true, "Hermes accepted the turn, so its session holds the user's words")
        consumer.cancel()
        let consumed = try? await consumer.value
        await server.waitForRequest { $0.url.path.hasSuffix("/stop") }
        let stopsWhileThePollIsOpen = await server.stops
        XCTAssertEqual(stopsWhileThePollIsOpen.map(\.url.path), ["/v1/runs/run-1/stop"], "stop goes out at once, not after the next poll")
        await server.release("poll")
        await records.waitUntil { $0?.unsettledRunIDs.isEmpty == true }
        XCTAssertEqual(consumed ?? [], [])
        let stops = await server.stops
        XCTAssertEqual(stops.count, 1)
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, [], "the terminal status seen after the stop settles the run")
        XCTAssertEqual(record?.hasTurns, true)
    }

    /// poll の待ちの途中で取り消したら、次の照会を出さずに終わる（次のターンはこの worker の終わりを待つので、余計な往復を足さない）。
    func testCancellingDuringThePollWaitSendsNoFurtherPollBeforeTheNextTurn() async throws {
        let clock = GatedSleepHermesClock()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
                                      polls: ["run-1": [hermesRun("run-1", "running")],
                                              "run-2": [hermesRun("run-2", "completed", output: "うん")]])
        let service = makeService(server, clock: clock)
        let first = try await service.streamReply(to: "ねえ")
        let consumer = Task { try await collectReplies(first) }
        await clock.waitUntilAsleep()
        consumer.cancel()
        await server.waitForRequest { $0.url.path.hasSuffix("/stop") }
        await clock.wake()
        _ = try? await consumer.value
        let outputs = try await collectReplies(try await service.streamReply(to: "もう一度"))
        XCTAssertEqual(outputs, ["うん"])
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs", "GET /v1/runs/run-1", "POST /v1/runs/run-1/stop",
                                  "POST /v1/runs/run-1/stop", "GET /v1/runs/run-1", "POST /v1/runs", "GET /v1/runs/run-2"],
                       "no poll after the cancellation; the next turn only cleans up and sends")
    }

    // MARK: - 拒否を記録した後は、並行する worker もその接続で送らない

    private static let refused = FakeHermesServer.Reply.json(401, #"{"error":{"code":"unauthorized"}}"#)

    /// 前のターン（run-1 の照会が応答待ち）を取り消して新しい会話へ移る。「新しい会話」と同じく、前の worker の応答は待たない。
    private func moveToANewConversationWhileThePreviousPollIsPending(_ service: HermesConversationService,
                                                                      _ server: FakeHermesServer) async throws -> Task<[String], Error> {
        let first = try await service.streamReply(to: "ねえ")
        let previous = Task { try await collectReplies(first) }
        await server.waitUntilBlocked("previous-poll")
        previous.cancel()
        await server.waitForRequest { $0.url.path.hasSuffix("/run-1/stop") }
        await service.reset()
        return previous
    }

    private func waitUntilRefused(_ service: HermesConversationService) async {
        for _ in 0..<400 {
            if await service.availability() == .hermesUnauthorized { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// 新しい会話へ移った後、前の worker の照会に遅れて 401 が届いたら、新しい worker は poll の待ちが明けても同じ接続ではもう照会しない。
    func testAPreviousWorkersRefusalStopsTheNewWorkersNextPoll() async throws {
        let clock = GatedSleepHermesClock()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
                                      polls: ["run-1": [.gated("previous-poll", Self.refused), hermesRun("run-1", "running")],
                                              "run-2": [hermesRun("run-2", "running"), Self.refused]])
        let records = InMemoryHermesSessionRecordStore()
        let service = makeService(server, records: records, clock: clock)
        let previous = try await moveToANewConversationWhileThePreviousPollIsPending(service, server)
        let next = Task { try await collectReplies(try await service.streamReply(to: "もう一度")) }
        await clock.waitUntilAsleep()

        await server.release("previous-poll")
        _ = try? await previous.value
        await waitUntilRefused(service)
        await clock.wake()
        guard case .failure(let error) = await next.result else { return XCTFail("the new turn ends with the refusal") }
        XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs", "GET /v1/runs/run-1", "POST /v1/runs/run-1/stop",
                                  "POST /v1/runs/run-1/stop", "GET /v1/runs/run-1", "POST /v1/runs", "GET /v1/runs/run-2"],
                       "no poll with the refused key after the wait")
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, ["run-1", "run-2"], "unfinished runs stay recorded")
    }

    /// 同じく、新しい worker が受付の分からない送信の再送を待つあいだに届いた 401 の後は、もう送らない（受付の分からない記録は残す）。
    func testAPreviousWorkersRefusalStopsTheNewWorkersResubmission() async throws {
        let clock = GatedSleepHermesClock()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), .transportFailure, Self.refused],
                                      polls: ["run-1": [.gated("previous-poll", Self.refused), hermesRun("run-1", "running")]])
        let records = InMemoryHermesSessionRecordStore()
        let service = makeService(server, records: records, clock: clock)
        let previous = try await moveToANewConversationWhileThePreviousPollIsPending(service, server)
        let next = Task { try await collectReplies(try await service.streamReply(to: "もう一度")) }
        await clock.waitUntilAsleep()

        await server.release("previous-poll")
        _ = try? await previous.value
        await waitUntilRefused(service)
        await clock.wake()
        guard case .failure(let error) = await next.result else { return XCTFail("the new turn ends with the refusal") }
        XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs", "GET /v1/runs/run-1", "POST /v1/runs/run-1/stop",
                                  "POST /v1/runs/run-1/stop", "GET /v1/runs/run-1", "POST /v1/runs"],
                       "the uncertain submission is not resent with the refused key")
        let record = await records.record
        XCTAssertEqual(record?.hasUncertainSubmission, true, "nobody knows whether Hermes admitted the first attempt")
        XCTAssertEqual(record?.unsettledRunIDs, ["run-1"])
    }

    /// 後始末の stop の応答を待つあいだに、別の要求（設定の履歴）が同じ接続の 401 を記録したら、後始末は次の照会を送らずにそのターンを終える。
    func testARefusalRecordedDuringCleanupStopsTheCleanupsNextRequest() async throws {
        let server = FakeHermesServer(stops: ["run-old": [.gated("cleanup-stop", hermesRun("run-old", "stopping"))]],
                                      history: [Self.refused])
        let records = continued(unsettled: ["run-old"])
        let service = makeService(server, records: records)
        let turn = Task { try await collectReplies(try await service.streamReply(to: "ねえ")) }
        await server.waitUntilBlocked("cleanup-stop")

        do {
            _ = try await service.transcript()
            XCTFail("the key is refused")
        } catch {
            XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        }
        await server.release("cleanup-stop")
        guard case .failure(let error) = await turn.result else { return XCTFail("the turn ends with the refusal") }
        XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs/run-old/stop", "GET /api/sessions/catrobot-old/messages"],
                       "the cleanup sends nothing more with the refused key")
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, ["run-old"])
    }

    /// poll の応答を待つあいだに別の要求が同じ接続の 401 を記録したら、その後の承認待ちの stop も送らない（run は未終端のまま記録に残す）。
    func testARefusalRecordedDuringAPollStopsTheFollowingStop() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [.gated("poll", hermesRun("run-1", "waiting_for_approval"))]],
                                      history: [Self.refused])
        let service = makeService(server, records: records)
        let turn = Task { try await collectReplies(try await service.streamReply(to: "ねえ")) }
        await server.waitUntilBlocked("poll")

        do {
            _ = try await service.transcript()
            XCTFail("the key is refused")
        } catch {
            XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        }
        await server.release("poll")
        _ = await turn.result
        let requests = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(requests, ["POST /v1/runs", "GET /v1/runs/run-1", "GET /api/sessions/catrobot-s1/messages"],
                       "no stop with the refused key")
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, ["run-1"], "the run stays recorded until it can be confirmed")
    }

    func testCancellationDuringSubmitWaitsForTheAcceptanceAndStopsThatRun() async throws {
        let server = FakeHermesServer(runs: [.gated("post", hermesAccepted("run-late"))])
        let records = InMemoryHermesSessionRecordStore()
        let service = makeService(server, records: records)
        let stream = try await service.streamReply(to: "ねえ")
        let consumer = Task { try await collectReplies(stream) }
        await server.waitUntilBlocked("post")
        consumer.cancel()
        _ = try? await consumer.value
        await server.release("post")
        await server.waitForRequest { $0.url.path.hasSuffix("/stop") }
        let stops = await server.stops
        XCTAssertEqual(stops.map(\.url.path), ["/v1/runs/run-late/stop"])
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
        let record = await records.record
        XCTAssertEqual(record?.hasTurns, true)
        XCTAssertEqual(record?.hasUncertainSubmission, false)
        XCTAssertEqual(record?.unsettledRunIDs, ["run-late"], "a stop answered with stopping does not settle the run")
    }

    func testCancellationAfterAnUncertainSubmitNeverReplaysIt() async throws {
        let server = FakeHermesServer(runs: [.gated("post", .transportFailure), hermesAccepted("run-replayed")])
        let records = InMemoryHermesSessionRecordStore()
        let service = makeService(server, records: records)
        let stream = try await service.streamReply(to: "ねえ")
        let consumer = Task { try await collectReplies(stream) }
        await server.waitUntilBlocked("post")
        let whileSending = await records.record
        XCTAssertEqual(whileSending?.sessionID, "catrobot-s1")
        XCTAssertEqual(whileSending?.hasUncertainSubmission, true, "a kill during the POST must leave a trace")
        consumer.cancel()
        _ = try? await consumer.value
        await server.release("post")
        try await Task.sleep(for: .milliseconds(100))
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1, "a replay after cancellation could admit work nobody waits for")
        let record = await records.record
        XCTAssertEqual(record?.hasUncertainSubmission, true)
        XCTAssertEqual(record?.hasTurns, false)
    }

    // MARK: - 終端を確かめていない run（取消・期限・アプリの終了で残ったもの）

    func testARunLeftByAKilledProcessIsStoppedBeforeTheNextTurnAndForgottenOnceEnded() async throws {
        let records = continued(unsettled: ["run-orphan"])
        let server = FakeHermesServer(runs: [hermesAccepted("run-2")],
                                      polls: ["run-2": [hermesRun("run-2", "completed", output: "続き")]],
                                      stops: ["run-orphan": [hermesRun("run-orphan", "cancelled")]])
        let outputs = try await collectReplies(try await makeService(server, records: records).streamReply(to: "続けて"))
        XCTAssertEqual(outputs, ["続き"])
        let calls = await server.requests.map { "\($0.method) \($0.url.path)" }
        XCTAssertEqual(calls.first, "POST /v1/runs/run-orphan/stop", "the orphan is stopped before new work is admitted")
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, [], "the terminal status in the stop answer settles it")
    }

    /// Hermes は同じ session の新しい run を古い run の後ろに並べる。端末は古い run の終わりを待たない。
    func testAnOrphanStillStoppingIsKeptWithoutHoldingUpTheTurn() async throws {
        let records = continued(unsettled: ["run-orphan"])
        let server = FakeHermesServer(runs: [hermesAccepted("run-2")],
                                      polls: ["run-orphan": [hermesRun("run-orphan", "stopping")],
                                              "run-2": [hermesRun("run-2", "completed", output: "続き")]])
        let outputs = try await collectReplies(try await makeService(server, records: records).streamReply(to: "続けて"))
        XCTAssertEqual(outputs, ["続き"])
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, ["run-orphan"])
    }

    func testAnOrphanHermesHasForgottenIsSettled() async throws {
        let notActive = #"{"error":{"message":"Run is not active","type":"invalid_request_error","param":null,"code":"run_not_active"}}"#
        let cases: [(stop: FakeHermesServer.Reply, poll: FakeHermesServer.Reply?)] = [
            (.json(404, Self.runNotFound), nil),
            (.json(409, notActive), .json(404, Self.runNotFound))
        ]
        for (index, script) in cases.enumerated() {
            let records = continued(unsettled: ["run-orphan"])
            var polls: [String: [FakeHermesServer.Reply]] = ["run-2": [hermesRun("run-2", "completed", output: "続き")]]
            if let poll = script.poll { polls["run-orphan"] = [poll] }
            let server = FakeHermesServer(runs: [hermesAccepted("run-2")], polls: polls, stops: ["run-orphan": [script.stop]])
            let outputs = try await collectReplies(try await makeService(server, records: records).streamReply(to: "続けて"))
            XCTAssertEqual(outputs, ["続き"], "case \(index)")
            let record = await records.record
            XCTAssertEqual(record?.unsettledRunIDs, [], "case \(index): Hermes no longer knows the run")
        }
    }

    func testAnUnexplained404DoesNotSettleAnOrphan() async throws {
        let unexplained = FakeHermesServer.Reply.json(404, #"{"detail":"not routed"}"#)
        let records = continued(unsettled: ["run-orphan"])
        let server = FakeHermesServer(runs: [hermesAccepted("run-2")],
                                      polls: ["run-orphan": [unexplained], "run-2": [hermesRun("run-2", "completed", output: "続き")]],
                                      stops: ["run-orphan": [unexplained]])
        let outputs = try await collectReplies(try await makeService(server, records: records).streamReply(to: "続けて"))
        XCTAssertEqual(outputs, ["続き"])
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, ["run-orphan"], "a relay or proxy 404 says nothing about the run")
    }

    // MARK: - session と再起動

    func testTheSessionContinuesAfterARestartAndOnlyItsIdentifiersAreKept() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let first = FakeHermesServer(runs: [hermesAccepted("run-1")], polls: ["run-1": [hermesRun("run-1", "completed", output: "はじめまして")]])
        _ = try await collectReplies(try await makeService(first, records: records).streamReply(to: "はじめまして"))
        let saved = await records.record
        XCTAssertEqual(saved, HermesSessionRecord(origin: "https://hermes.test:8443", sessionID: "catrobot-s1", hasTurns: true))

        let second = FakeHermesServer(runs: [hermesAccepted("run-2")], polls: ["run-2": [hermesRun("run-2", "completed", output: "覚えてるよ")]])
        _ = try await collectReplies(try await makeService(second, records: records, sessionIDs: ["catrobot-new"]).streamReply(to: "覚えてる？"))
        let body = await second.runPosts.first?.jsonBody
        XCTAssertEqual(body?["session_id"], "catrobot-s1")
        XCTAssertEqual(body?["input"], "覚えてる？", "history comes from the Hermes session, not from the phone")
    }

    func testANewConversationSwitchesSessionsWithoutDeletingAnythingRemotely() async throws {
        let records = continued(unsettled: ["run-old"])
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")], polls: ["run-1": [hermesRun("run-1", "completed", output: "新しいね")]])
        let service = makeService(server, records: records, sessionIDs: ["catrobot-fresh"])
        await service.reset()
        _ = try await collectReplies(try await service.streamReply(to: "こんにちは"))
        let body = await server.runPosts.first?.jsonBody
        XCTAssertEqual(body?["session_id"], "catrobot-fresh")
        let stops = await server.stops
        XCTAssertEqual(stops.map(\.url.path), ["/v1/runs/run-old/stop"], "a run left by the old conversation is still stopped")
        let methods = await server.requests.map(\.method)
        XCTAssertFalse(methods.contains("DELETE"))
    }

    func testSwitchingToNamedProfileNeverSendsRootHistoryOrPendingRuns() async throws {
        let records = continued(unsettled: ["root-pending"])
        let robot = HermesConnection(endpoint: URL(string: "https://hermes.test:8443/p/catrobot")!,
                                     credential: HermesCredential(apiKey: "robot-key"))
        let server = FakeHermesServer(runs: [hermesAccepted("new-run")],
                                      polls: ["new-run": [hermesRun("new-run", "completed", output: "やあ")]])
        let service = makeService(server, records: records, connection: .some(robot), sessionIDs: ["new-session"])
        try await service.prepareMemory()
        _ = try await collectReplies(try await service.streamReply(to: "やあ"))
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url.path }, ["/p/catrobot/v1/runs", "/p/catrobot/v1/runs/new-run"])
        XCTAssertEqual(requests.first?.jsonBody?["session_id"], "new-session")
        XCTAssertTrue(requests.allSatisfy { $0.headers["Authorization"] == "Bearer robot-key" })
        let record = await records.record
        XCTAssertEqual(record?.origin, "https://hermes.test:8443/p/catrobot")
        XCTAssertEqual(record?.sessionID, "new-session")
    }

    func testAnotherOriginNeverReceivesTheOldSession() async throws {
        let records = continued(unsettled: ["run-old"])
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")], polls: ["run-1": [hermesRun("run-1", "completed", output: "やあ")]])
        _ = try await collectReplies(try await makeService(server, records: records, connection: .some(otherConnection),
                                                    sessionIDs: ["catrobot-other"]).streamReply(to: "やあ"))
        let post = await server.runPosts.first
        XCTAssertEqual(post?.url.host, "other.test")
        XCTAssertEqual(post?.jsonBody?["session_id"], "catrobot-other")
        XCTAssertEqual(post?.headers["Authorization"], "Bearer other-key")
        let stops = await server.stops
        XCTAssertTrue(stops.isEmpty, "run ids of another server are never sent here")
        let record = await records.record
        XCTAssertEqual(record?.origin, otherConnection.origin)
        XCTAssertEqual(record?.unsettledRunIDs, [])
    }

    // MARK: - 発話の文字と履歴の行

    private func storedHistory(_ messages: [[String: String]]) throws -> FakeHermesServer.Reply {
        let body = try JSONSerialization.data(withJSONObject: [
            "object": "list", "session_id": "catrobot-s1", "data": messages
        ])
        return .json(200, String(decoding: body, as: UTF8.self))
    }

    /// 以前の版は聞き返しの返事を `[CatRobot conversation v1]` の JSON で送り、履歴で展開していた。今は特別に扱わない。
    /// 同じ形の文字も手を加えずに送り、履歴でも 1 行の発言として出す。
    func testTextShapedLikeAnOldClarificationRecordIsSentAndShownVerbatim() async throws {
        let shaped = "[CatRobot conversation v1]\n"
            + #"{"id":"00000000-0000-0000-0000-000000000001","original":"明日の天気は？","question":"今の、ぼくに言った？","utterance":"言ったよ"}"#
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: "なるほど")]])
        let service = makeService(server, records: records)
        _ = try await collectReplies(try await service.streamReply(to: shaped))
        let body = await server.runPosts.first?.jsonBody
        XCTAssertEqual(body?["input"], shaped)

        let history = try storedHistory([["role": "user", "content": shaped], ["role": "assistant", "content": "なるほど"]])
        let restarted = makeService(FakeHermesServer(history: [history]), records: records)
        let transcript = try await restarted.transcript()
        XCTAssertEqual(transcript, [.init(speaker: .user, text: shaped), .init(speaker: .cat, text: "なるほど")])
    }

    // MARK: - 端末の動作（look・move_head・express）

    func testStreamedLookUploadsThePhotoOnceWhileTheFirstRunIsStillPending() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let lines = [#"data: {"event":"message.delta","run_id":"run-1","delta":"CAROT_"}"#,
                     #"data: {"event":"message.delta","run_id":"run-1","delta":"ACTIONS\n{\"look\":"}"#,
                     #"data: {"event":"message.delta","run_id":"run-1","delta":"true,\"express\":{\"expression\":\"happy\"}}"}"#]
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
                                      polls: ["run-1": [.gated("first-final", hermesRun("run-1", "completed", output: Self.lookAndSmile))],
                                              "run-2": [hermesRun("run-2", "completed", output: "青だよ。")]],
                                      events: ["run-1": .lines(lines, holdOpen: true)])
        let service = makeService(server, device: device)
        let timing = RecordingReplyTraceSink()
        let result = Task {
            try await ReplyTraceContext.$current.withValue(ReplyTrace(sink: timing, now: { 0 })) {
                try await collectReplies(try await service.streamReply(to: "見て"))
            }
        }
        await server.waitUntilBlocked("first-final")
        let uploaded = await pollUntil { await server.runPosts.count == 2 }
        XCTAssertTrue(uploaded, "a complete look directive starts uploading before the first final result")
        let early = await device.plans
        XCTAssertEqual(early.filter { $0.look == true }.count, 1)
        XCTAssertEqual(early.compactMap { $0.express?.expression }, ["happy"])
        await server.release("first-final")
        let replies = try await result.value
        XCTAssertEqual(replies.last, "青だよ。")
        XCTAssertFalse(replies.contains { $0.contains(HermesDeviceActions.marker) })
        let all = await device.plans, posts = await server.runPosts
        XCTAssertEqual(all.filter { $0.look == true }.count, 1)
        XCTAssertEqual(all.compactMap { $0.express?.expression }, ["happy"])
        XCTAssertEqual(posts.count, 2)
        let content = (posts.last?.jsonObject?["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]]
        XCTAssertTrue(content?.contains { $0["type"] as? String == "image_url" } == true)
        XCTAssertEqual(timing.events.filter { $0.tool == nil }.map(\.point),
                       [.hermesPostStarted, .hermesRunAccepted, .hermesFirstEventLine, .hermesFirstDelta])
        XCTAssertEqual(timing.events.filter { $0.tool == .look }.map(\.point), [.hermesPostStarted, .hermesRunAccepted])
    }

    private static let lookAndSmile = "CAROT_ACTIONS\n" + #"{"look":true,"express":{"expression":"happy"}}"#
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9])

    // MARK: - 流れてきた look（撮影と続きの run を、最初の run の確定を待たずに 1 回だけ）

    private func earlyPhotoTurn(first final: FakeHermesServer.Reply, second: FakeHermesServer.Reply,
                                device: DeviceActionRecorder, secondEvents: FakeHermesServer.EventScript = .unavailable)
        -> (FakeHermesServer, HermesConversationService) {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
                                      polls: ["run-1": [.gated("first-final", final)], "run-2": [second]],
                                      events: ["run-1": .lines(Self.streamed(Self.lookAndSmile, cut: 20), holdOpen: true),
                                               "run-2": secondEvents])
        return (server, makeService(server, device: device))
    }

    private static func stopPaths(_ server: FakeHermesServer) async -> [String] {
        await server.requests.map(\.url.path).filter { $0.hasSuffix("/stop") }
    }

    /// 確定した指示で表情だけが変わっても、同じ look なら写真と続きの run はそのまま使う（JPEG は 1 枚、POST は 2 回）。
    func testAChangedFaceWithTheSameStreamedLookReusesThePhotoAndTheSecondRun() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let final = "CAROT_ACTIONS\n" + #"{"look":true,"express":{"expression":"curious"}}"#
        let (server, service) = earlyPhotoTurn(first: hermesRun("run-1", "completed", output: final),
                                               second: hermesRun("run-2", "completed", output: "青だよ。"), device: device)
        let result = Task { try await collectReplies(try await service.streamReply(to: "見て")) }
        await server.waitUntilBlocked("first-final")
        let uploaded = await pollUntil { await server.runPosts.count == 2 }
        XCTAssertTrue(uploaded)
        await server.release("first-final")
        let replies = try await result.value
        XCTAssertEqual(replies, ["青だよ。"])
        let plans = await device.plans, posts = await server.runPosts
        XCTAssertEqual(posts.count, 2, "the same look reuses the photo and its second run")
        let images = posts.filter { request in
            ((request.jsonObject?["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?
                .contains { $0["type"] as? String == "image_url" } == true
        }
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(plans.filter { $0.look == true }.count, 1)
        XCTAssertEqual(plans.compactMap { $0.express?.expression }, ["happy", "curious"])
        let stops = await Self.stopPaths(server)
        XCTAssertTrue(stops.isEmpty)
    }

    /// 続きの run を送った後、最初の run の確定の前に取り消したら、重なった 2 本とも stop し、stream も 2 本とも閉じる。
    func testCancellingAfterTheEarlyPhotoPostStopsBothRuns() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let (server, service) = earlyPhotoTurn(first: hermesRun("run-1", "completed", output: Self.lookAndSmile),
                                               second: .gated("second-final", hermesRun("run-2", "completed", output: "青だよ。")),
                                               device: device, secondEvents: .lines([], holdOpen: true))
        let consumer = Task { try await collectReplies(try await service.streamReply(to: "見て")) }
        await server.waitUntilBlocked("first-final")
        await server.waitUntilBlocked("second-final")
        consumer.cancel()
        let stopped = await pollUntil {
            let stops = await Self.stopPaths(server)
            return stops.contains("/v1/runs/run-1/stop") && stops.contains("/v1/runs/run-2/stop")
        }
        XCTAssertTrue(stopped, "both overlapping runs are stopped")
        await server.waitForClosedEventStreams(2)
        let closed = await server.closedEventStreams
        XCTAssertEqual(closed, 2)
        await server.release("first-final")
        await server.release("second-final")
        _ = await consumer.result
        let plans = await device.plans, posts = await server.runPosts
        XCTAssertEqual(plans.filter { $0.look == true }.count, 1)
        XCTAssertEqual(plans.compactMap { $0.express?.expression }, ["happy"])
        XCTAssertEqual(posts.count, 2)
    }

    /// 確定した最初の返事が look を残さない（普通の返事）なら、早く送った続きの run を止め、最初の返事を読む。
    func testAnOrdinaryFirstAnswerStopsTheEarlyPhotoRun() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let (server, service) = earlyPhotoTurn(first: hermesRun("run-1", "completed", output: "見なくても分かるよ。"),
                                               second: .cooperativelyGated("second-poll"), device: device)
        let result = Task { try await collectReplies(try await service.streamReply(to: "見て")) }
        await server.waitUntilBlocked("first-final")
        await server.waitUntilBlocked("second-poll")
        await server.release("first-final")
        let replies = try await result.value
        XCTAssertEqual(replies, ["見なくても分かるよ。"])
        let stopped = await pollUntil { await Self.stopPaths(server) == ["/v1/runs/run-2/stop"] }
        XCTAssertTrue(stopped, "the unused photo run is not left running")
        let plans = await device.plans
        XCTAssertEqual(plans.filter { $0.look == true }.count, 1)
        XCTAssertEqual(plans.compactMap { $0.express?.expression }, ["happy"])
    }

    /// 最初の run が失敗したら、ターンは失敗し、早く送った続きの run も止める。
    func testAFailedFirstRunStopsTheEarlyPhotoRun() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let (server, service) = earlyPhotoTurn(first: hermesRun("run-1", "failed"),
                                               second: .cooperativelyGated("second-poll"), device: device)
        let stream = try await service.streamReply(to: "見て")
        await server.waitUntilBlocked("first-final")
        await server.waitUntilBlocked("second-poll")
        await server.release("first-final")
        let error = await failure(of: stream)
        XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed)
        let stopped = await pollUntil { await Self.stopPaths(server) == ["/v1/runs/run-2/stop"] }
        XCTAssertTrue(stopped)
    }

    /// 制御の返事は読み上げず、端末で 1 回だけ実行して、同じ session に続きを 1 回送る。続きの返事だけを話す。
    func testAControlReplyRunsTheDeviceOnceAndOnlyTheContinuationIsSpoken() async throws {
        let keys = (0..<3).map { _ in UUID() }
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "画像を取得しました", jpeg: Self.jpeg))
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: Self.lookAndSmile)],
                                              "run-2": [hermesRun("run-2", "completed", output: "青いコップが見えるよ")]])
        let service = makeService(server, keys: keys, device: device)
        let turn = MotionTurnID()
        let outputs = try await MotionTurnContext.$current.withValue(turn) {
            try await collectReplies(try await service.streamReply(to: "これ何？"))
        }
        XCTAssertEqual(outputs, ["青いコップが見えるよ"])
        let plans = await device.plans
        XCTAssertEqual(plans.count, 1)
        XCTAssertEqual(plans.first?.look, true)
        XCTAssertEqual(plans.first?.express?.expression, "happy")
        let turns = await device.turns
        XCTAssertEqual(turns, [turn], "the device runs inside the reply turn")

        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 2)
        let first = try XCTUnwrap(posts.first?.jsonObject), second = try XCTUnwrap(posts.last?.jsonObject)
        XCTAssertEqual(first["input"] as? String, "これ何？")
        XCTAssertEqual(first["instructions"] as? String, HermesConversationInstructions.devicePersona)
        XCTAssertEqual(second["session_id"] as? String, first["session_id"] as? String)
        XCTAssertEqual(posts.first?.headers["Idempotency-Key"], keys[0].uuidString)
        XCTAssertEqual(posts.last?.headers["Idempotency-Key"], keys[1].uuidString)
        XCTAssertEqual(second["instructions"] as? String, HermesConversationInstructions.continuation)

        let messages = try XCTUnwrap(second["input"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["role"] as? String, "user")
        let parts = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["text", "image_url"])
        let text = try XCTUnwrap(parts.first?["text"] as? String)
        XCTAssertEqual(text.split(separator: "\n").first.map(String.init), "CAROT_RESULT " + keys[1].uuidString)
        XCTAssertTrue(text.contains("画像を取得しました"))
        let image = try XCTUnwrap((parts.last?["image_url"] as? [String: Any])?["url"] as? String)
        XCTAssertEqual(image, "data:image/jpeg;base64," + Self.jpeg.base64EncodedString())
    }

    // MARK: - 流れてきた指示で早く動かす（首・表情。部品ごとに 1 回）

    func testEquivalentBodyDirectivesWithExplicitDefaultsRunOnlyOnce() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback())
        let final = "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"NOD","intensity":"SMALL","repeats":1},"express":{"expression":"Happy","hold_seconds":3}}"# + "\nこんにちは。"
        let (server, service) = streamedTurn(Self.nodAndSmile, cut: 30, final: final, device: device)
        let replies = Task { try await collectReplies(try await service.streamReply(to: "こんにちは")) }
        await server.waitUntilBlocked("first-final")
        let started = await pollUntil { await device.plans.count == 1 }
        XCTAssertTrue(started)
        await server.release("first-final")
        _ = try await replies.value
        let plans = await device.plans
        XCTAssertEqual(plans.count, 1, "equivalent device commands must not restart the face or nod twice")
    }

    func testConfirmedPhotoAnswerWaitsForItsDurableHistoryDisposition() async throws {
        let records = PhotoAdoptionStore()
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
            polls: ["run-1": [.gated("first-final", hermesRun("run-1", "completed", output: Self.lookAndSmile))],
                    "run-2": [hermesRun("run-2", "completed", output: "青だよ。")]],
            events: ["run-1": .lines(Self.streamed(Self.lookAndSmile, cut: 12), holdOpen: true)])
        let service = makeService(server, records: records, device: device)
        let premature = expectation(description: "a confirmed photo answer survives an immediate relaunch")
        premature.isInverted = true
        let result = Task {
            let replies = try await collectReplies(try await service.streamReply(to: "見て"))
            if await records.load()?.unadoptedPhotoIDs != nil { premature.fulfill() }
            return replies
        }
        await server.waitUntilBlocked("first-final")
        let uploaded = await pollUntil { await server.runPosts.count == 2 }
        XCTAssertTrue(uploaded)
        await server.release("first-final")
        await records.beforeAdoption.waitUntilEntered()
        await fulfillment(of: [premature], timeout: 0.15)
        await records.beforeAdoption.open()
        let replies = try await result.value
        XCTAssertEqual(replies, ["青だよ。"])
    }

    func testHistoryAfterACompletedSpeculativePhotoIsDiscarded() async throws {
        let keys = [UUID(), UUID()]
        let records = InMemoryHermesSessionRecordStore()
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮影できたよ", jpeg: Self.jpeg))
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
            polls: ["run-1": [.gated("first-final", hermesRun("run-1", "completed", output: "こんにちは。"))],
                    "run-2": [hermesRun("run-2", "completed", output: "青だよ。")]],
            events: ["run-1": .lines(Self.streamed(Self.lookAndSmile, cut: 12), holdOpen: true)])
        let service = makeService(server, records: records, keys: keys, device: device)
        let reply = Task { try await collectReplies(try await service.streamReply(to: "何が見える？")) }
        await server.waitUntilBlocked("first-final")
        let completedPhoto = await pollUntil {
            let record = await records.record
            let paths = await server.requests.map(\.url.path)
            return paths.contains("/v1/runs/run-2") && record?.unsettledRunIDs == ["run-1"]
        }
        XCTAssertTrue(completedPhoto)
        await server.release("first-final")
        let words = try await reply.value
        XCTAssertEqual(words, ["こんにちは。"])
        let generated = HermesDeviceResult.text(id: keys[1], cameraMessage: "撮影できたよ")
        let pasted = HermesDeviceResult.text(id: UUID(), cameraMessage: "利用者が入力した文字。")
        let history = try storedHistory([
            ["role": "user", "content": "何が見える？"], ["role": "assistant", "content": "こんにちは。"],
            ["role": "user", "content": generated], ["role": "assistant", "content": "青だよ。"],
            ["role": "user", "content": pasted], ["role": "assistant", "content": "続き。"]
        ])
        let relaunched = makeService(FakeHermesServer(history: [history]), records: records)
        let transcript = try await relaunched.transcript()
        XCTAssertEqual(transcript, [.init(speaker: .user, text: "何が見える？"), .init(speaker: .cat, text: "こんにちは。"),
                                    .init(speaker: .user, text: pasted), .init(speaker: .cat, text: "続き。")])
    }

    func testANewSegmentCanAddLookWithoutRepeatingTheEarlierExpression() async throws {
        let smile = "CAROT_ACTIONS\n" + #"{"express":{"expression":"happy"}}"# + "\nうん。"
        let events = Self.streamed(smile, cut: 22)
            + [#"data: {"event":"message.interim","run_id":"run-1"}"#]
            + Self.streamed(Self.lookAndSmile, cut: 25)
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
            polls: ["run-1": [.gated("first-final", hermesRun("run-1", "completed", output: Self.lookAndSmile))],
                    "run-2": [hermesRun("run-2", "completed", output: "青だよ。")]],
            events: ["run-1": .lines(events, holdOpen: true)])
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮ったよ", jpeg: Self.jpeg))
        let service = makeService(server, device: device)
        let answer = Task { try await collectReplies(try await service.streamReply(to: "見て")) }
        await server.waitUntilBlocked("first-final")
        let uploaded = await pollUntil { await server.runPosts.count == 2 }
        XCTAssertTrue(uploaded, "a later complete command also acts before the final answer")
        await server.release("first-final")
        _ = try await answer.value
        let plans = await device.plans
        XCTAssertEqual(plans.filter { $0.express != nil }.count, 1)
        XCTAssertEqual(plans.filter { $0.look == true }.count, 1)
    }

    func testDroppedPhotoDoesNotHoldTheAnswerOrLoseAnOutstandingReceipt() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), .cancellableReceipt("photo-receipt", hermesAccepted("run-2"))],
            polls: ["run-1": [.gated("first-final", hermesRun("run-1", "completed", output: "こんにちは。"))],
                    "run-2": [hermesRun("run-2", "running")]],
            events: ["run-1": .lines(Self.streamed(Self.lookAndSmile, cut: 24), holdOpen: true)])
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮ったよ", jpeg: Self.jpeg))
        let service = makeService(server, device: device)
        let answer = expectation(description: "the authoritative answer proceeds before the photo receipt")
        let task = Task {
            let result = try await collectReplies(try await service.streamReply(to: "見て"))
            XCTAssertEqual(result, ["こんにちは。"])
            answer.fulfill()
        }
        await server.waitUntilBlocked("first-final")
        await server.waitUntilBlocked("photo-receipt")
        await server.release("first-final")
        await fulfillment(of: [answer], timeout: 2)
        let cancelled = await server.cancelledGates
        XCTAssertFalse(cancelled.contains("photo-receipt"), "retain the receipt of a photo already submitted")
        await server.release("photo-receipt")
        _ = try await task.value
        let stopped = await pollUntil { await Self.stopPaths(server).contains("/v1/runs/run-2/stop") }
        XCTAssertTrue(stopped)
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 2)
    }

    /// 401 を受けたターンは、手動の確かめ直しで接続の拒否が消えても、後から届いた写真の受領の run に stop を送らない。
    func testARefusedTurnSendsNothingForALatePhotoReceiptAfterARecheck() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), .cancellableReceipt("photo-receipt", hermesAccepted("run-2"))],
            polls: ["run-1": [.gated("first-final", .json(401, "{}"))]],
            capabilities: [.json(200, "{}")],
            events: ["run-1": .lines(Self.streamed(Self.lookAndSmile, cut: 24), holdOpen: true)])
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮ったよ", jpeg: Self.jpeg))
        let service = makeService(server, records: records, device: device)
        let stream = try await service.streamReply(to: "見て")
        await server.waitUntilBlocked("first-final")
        await server.waitUntilBlocked("photo-receipt")
        await server.release("first-final")
        let error = await failure(of: stream)
        XCTAssertEqual(error as? ConversationServiceError, .modelUnavailable(.hermesUnauthorized))
        await service.recheckAvailability()
        let rechecked = await service.availability()
        XCTAssertEqual(rechecked, .available)
        await server.release("photo-receipt")
        let received = await pollUntil { await records.record?.unsettledRunIDs.contains("run-2") == true }
        XCTAssertTrue(received, "the late receipt is still recorded")
        let stopped = await pollUntil(timeout: .milliseconds(300)) { await !server.stops.isEmpty }
        XCTAssertFalse(stopped, "a refused turn sends nothing more, even after the connection is rechecked")
        let cancelled = await server.cancelledGates
        XCTAssertFalse(cancelled.contains("photo-receipt"))
    }

    /// 撮影が長くかかっても、後の区切りの表情は撮影を待たずに動く。撮影と写真の続きは 1 回だけ。
    func testALaterFaceDoesNotWaitForASlowCapture() async throws {
        let look = "CAROT_ACTIONS\n" + #"{"look":true}"#
        let curious = "CAROT_ACTIONS\n" + #"{"look":true,"express":{"expression":"curious"}}"#
        try await checkFaceDuringCapture(initial: look, updated: Self.lookAndSmile, expected: ["happy"])
        try await checkFaceDuringCapture(initial: Self.lookAndSmile, updated: curious, expected: ["happy", "curious"])
    }

    private func checkFaceDuringCapture(initial: String, updated: String, expected: [String]) async throws {
        let camera = ConversationTestGate()
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "撮ったよ", jpeg: Self.jpeg), lookGate: camera)
        let events = Self.streamed(initial, cut: 18)
            + [#"data: {"event":"message.interim","run_id":"run-1"}"#]
            + Self.streamed(updated, cut: 25)
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
            polls: ["run-1": [.gated("first-final", hermesRun("run-1", "completed", output: updated))],
                    "run-2": [hermesRun("run-2", "completed", output: "青だよ。")]],
            events: ["run-1": .lines(events, holdOpen: true)])
        let service = makeService(server, device: device)
        let answer = Task { try await collectReplies(try await service.streamReply(to: "見て")) }
        await server.waitUntilBlocked("first-final")
        await camera.waitUntilEntered()
        let smiled = await pollUntil { await device.completedExpressions == expected }
        XCTAssertTrue(smiled, "the face moves while the capture is still running")
        let postsWhileCapturing = await server.runPosts.count
        XCTAssertEqual(postsWhileCapturing, 1)
        await camera.open()
        let uploaded = await pollUntil { await server.runPosts.count == 2 }
        XCTAssertTrue(uploaded)
        await server.release("first-final")
        let replies = try await answer.value
        XCTAssertEqual(replies, ["青だよ。"])
        let plans = await device.plans
        XCTAssertEqual(plans.filter { $0.look == true }.count, 1)
        XCTAssertEqual(plans.compactMap { $0.express?.expression }, expected)
    }

    private static let nodAndSmile = "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"nod","intensity":"small"},"express":{"expression":"happy"}}"#

    /// 最初の run の event stream に、その run の文字の差分を流す（JSON は wire と同じく 1 行）。
    private static func streamed(_ text: String, cut: Int, run: String = "run-1") -> [String] {
        [String(text.prefix(cut)), String(text.dropFirst(cut))].map { hermesDeltaLine($0, run: run) }
    }

    private func streamedTurn(_ streamedText: String, cut: Int, final: String,
                              device: DeviceActionRecorder) -> (FakeHermesServer, HermesConversationService) {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [.gated("first-final", hermesRun("run-1", "completed", output: final))]],
                                      events: ["run-1": .lines(Self.streamed(streamedText, cut: cut), holdOpen: true)])
        return (server, makeService(server, device: device))
    }

    /// 指示の JSON が届ききったら、最初の run の確定を待たずに首と表情を動かす。確定した指示が同じなら二度は動かさない。
    func testAStreamedNeckAndFaceDirectiveMovesOnceBeforeTheFirstRunCompletes() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback())
        let control = Self.nodAndSmile + "\nうん、いいね。"
        let (server, service) = streamedTurn(control, cut: 20, final: control, device: device)
        let result = Task { try await collectReplies(try await service.streamReply(to: "どう？")) }
        await server.waitUntilBlocked("first-final")
        let moved = await pollUntil { await device.plans.count == 1 }
        XCTAssertTrue(moved, "a complete directive moves before the first run completes")
        await server.release("first-final")
        let replies = try await result.value
        XCTAssertEqual(replies, ["うん、いいね。"])
        let plans = await device.plans
        XCTAssertEqual(plans.count, 1)
        XCTAssertEqual(plans.first?.moveHead?.gesture, "nod")
        XCTAssertEqual(plans.first?.express?.expression, "happy")
    }

    /// 確定した指示で変わった部品だけを動かす（同じ首はもう一度うなずかない）。
    func testOnlyThePartsTheFinalDirectiveChangedRunAgain() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback())
        let final = "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"nod","intensity":"small"},"express":{"expression":"sad"}}"# + "\nそうなんだ。"
        let (server, service) = streamedTurn(Self.nodAndSmile + "\nうん、", cut: 30, final: final, device: device)
        let result = Task { try await collectReplies(try await service.streamReply(to: "聞いて")) }
        await server.waitUntilBlocked("first-final")
        let moved = await pollUntil { await device.plans.count == 1 }
        XCTAssertTrue(moved)
        await server.release("first-final")
        let replies = try await result.value
        XCTAssertEqual(replies, ["そうなんだ。"])
        let plans = await device.plans
        XCTAssertEqual(plans.count, 2)
        XCTAssertNil(plans.last?.moveHead, "the unchanged neck does not nod twice")
        XCTAssertEqual(plans.last?.express?.expression, "sad")
        XCTAssertNil(plans.last?.look)
    }

    /// 確定した返事が普通の返事なら、早く動いた分はそのままで、もう動かさない。
    func testAnOrdinaryFinalAnswerAfterAStreamedDirectiveMovesNothingMore() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback())
        let (server, service) = streamedTurn(Self.nodAndSmile + "\nうん、", cut: 25, final: "ふつうの返事だよ。", device: device)
        let result = Task { try await collectReplies(try await service.streamReply(to: "ねえ")) }
        await server.waitUntilBlocked("first-final")
        let moved = await pollUntil { await device.plans.count == 1 }
        XCTAssertTrue(moved)
        await server.release("first-final")
        let replies = try await result.value
        XCTAssertEqual(replies, ["ふつうの返事だよ。"])
        let plans = await device.plans
        XCTAssertEqual(plans.count, 1)
    }

    /// 届ききっていない指示や崩れた指示では、早くは何も動かさない（確定した返事で決める）。
    func testUnfinishedOrBrokenStreamedDirectivesMoveNothingEarly() async throws {
        let nod = "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"nod","intensity":"small"}}"# + "\nうん。"
        for (streamedText, final) in [(String(nod.prefix(30)), nod),
                                      ("CAROT_ACTIONS\n" + #"{"move_head":"nod"}"# + "\nうん。", "CAROT_ACTIONS\n" + #"{"move_head":"nod"}"# + "\nうん。")] {
            let device = DeviceActionRecorder(HermesDeviceFeedback())
            let (server, service) = streamedTurn(streamedText, cut: 10, final: final, device: device)
            let stream = try await service.streamReply(to: "ねえ")
            await server.waitUntilBlocked("first-final")
            let movedEarly = await pollUntil(timeout: .milliseconds(200)) { await device.plans.count > 0 }
            XCTAssertFalse(movedEarly, "nothing moves before a valid directive is complete")
            await server.release("first-final")
            let error = await failure(of: stream)
            let plans = await device.plans
            if final == nod {
                XCTAssertNil(error)
                XCTAssertEqual(plans.count, 1, "the confirmed directive still moves once")
            } else {
                XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed)
                XCTAssertTrue(plans.isEmpty)
            }
        }
    }

    /// 動作のある接続では、制御の返事の言葉だけを確定前の本文として出す（marker と JSON は出さない）。
    func testStreamedControlDraftsCarryOnlyTheWords() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback())
        let control = Self.nodAndSmile + "\nうん、いいね。"
        let (server, service) = streamedTurn(control, cut: 12, final: control, device: device)
        let maybeDrafts = try await service.streamReplyDrafts(to: "どう？")
        let drafts = try XCTUnwrap(maybeDrafts)
        let log = DraftLog()
        let reader = Task { for try await draft in drafts { await log.append(draft) } }
        await server.waitUntilBlocked("first-final")
        let spoke = await pollUntil { await log.drafts.contains(.provisional(segment: 1, text: "うん、いいね。")) }
        XCTAssertTrue(spoke)
        await server.release("first-final")
        try await reader.value
        let seen = await log.drafts
        XCTAssertEqual(seen.last, .confirmed("うん、いいね。"))
        for case .provisional(_, let text) in seen {
            XCTAssertFalse(text.contains("CAROT") || text.contains("{"), "control leaked: \(text)")
        }
    }

    func testNeckAndFaceRideWithTheFirstReply() async throws {
        let control = "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"nod","intensity":"small"},"express":{"expression":"happy"}}"#
            + "\nうん、いいね。\nまた話そう。"
        let device = DeviceActionRecorder(HermesDeviceFeedback())
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: control)]])
        let outputs = try await collectReplies(try await makeService(server, device: device).streamReply(to: "これでいい？"))
        XCTAssertEqual(outputs, ["うん、いいね。\nまた話そう。"])
        let plans = await device.plans
        XCTAssertEqual(plans.count, 1)
        XCTAssertEqual(plans.first?.moveHead?.gesture, "nod")
        XCTAssertEqual(plans.first?.express?.expression, "happy")
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
    }

    func testUnavailableCameraSendsOnlyTheReasonAndStillAnswers() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "カメラを許可してください。"))
        let server = FakeHermesServer(runs: [hermesAccepted("first"), hermesAccepted("answer")],
                                      polls: ["first": [hermesRun("first", "completed", output: Self.lookAndSmile)],
                                              "answer": [hermesRun("answer", "completed", output: "カメラを許可してね。")]])
        let outputs = try await collectReplies(try await makeService(server, device: device).streamReply(to: "見て"))
        XCTAssertEqual(outputs, ["カメラを許可してね。"])
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 2)
        XCTAssertTrue(try XCTUnwrap(posts.last?.jsonBody?["input"]).contains("カメラを許可してください。"))
    }

    /// 動作が無い返事では端末を呼ばず、続きも送らない。入力は今までどおり文字だけ。
    func testAnOrdinaryReplyNeverTouchesTheDevice() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback())
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: "CAROT_ACTIONS の話？")]])
        let service = makeService(server, device: device)
        let outputs = try await collectReplies(try await service.streamReply(to: "ねえ"))
        XCTAssertEqual(outputs, ["CAROT_ACTIONS の話？"])
        let plans = await device.plans
        XCTAssertTrue(plans.isEmpty)
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.jsonObject?["input"] as? String, "ねえ")
    }

    /// 崩れた制御、言葉の無い首・表情の制御、続きの返事にまた出た制御、端末を持たない service に来た制御は、
    /// 話さずに失敗にする（look 以外は何も動かさない）。
    func testControlThatCannotBeServedFailsWithoutSpeakingIt() async throws {
        let cases: [(output: String, continuation: String?, device: Bool, performed: Int, posts: Int)] = [
            ("CAROT_ACTIONS\nnot json\nこんにちは", nil, true, 0, 1),
            ("CAROT_ACTIONS\n" + #"{"express":{"expression":"sorry"}}"#, nil, true, 0, 1),
            (Self.lookAndSmile, Self.lookAndSmile, true, 1, 2),
            (Self.lookAndSmile, nil, false, 0, 1),
        ]
        for (output, continuation, hasDevice, performed, postCount) in cases {
            let device = DeviceActionRecorder(HermesDeviceFeedback())
            var polls = ["run-1": [hermesRun("run-1", "completed", output: output)]]
            if let continuation { polls["run-2"] = [hermesRun("run-2", "completed", output: continuation)] }
            let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")], polls: polls)
            let service = makeService(server, device: hasDevice ? device : nil)
            do {
                _ = try await collectReplies(try await service.streamReply(to: "ねえ"))
                XCTFail("\(output) / \(continuation ?? "-") must not be spoken")
            } catch {
                XCTAssertEqual(error as? ConversationServiceError, .modelGenerationFailed)
            }
            let plans = await device.plans
            XCTAssertEqual(plans.count, performed)
            let posts = await server.runPosts
            XCTAssertEqual(posts.count, postCount)
            if !hasDevice {
                XCTAssertEqual(posts.first?.jsonObject?["instructions"] as? String, HermesConversationInstructions.persona,
                               "without a device the persona does not offer actions")
            }
        }
    }

    /// 端末の動作の間に取り消されたら、続きを送らない。
    func testCancellingDuringTheDeviceStepSendsNoContinuation() async throws {
        let gate = ConversationTestGate()
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "画像を取得しました", jpeg: Self.jpeg), gate: gate)
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: Self.lookAndSmile)],
                                              "run-2": [hermesRun("run-2", "completed", output: "見えたよ")]])
        let service = makeService(server, device: device)
        let stream = try await service.streamReply(to: "見て")
        let consumer = Task { try await collectReplies(stream) }
        await gate.waitUntilEntered()
        consumer.cancel()
        for _ in 0..<100 where !(await device.didCancel) { try await Task.sleep(for: .milliseconds(5)) }
        let didCancel = await device.didCancel
        XCTAssertTrue(didCancel, "cancelling the caller must interrupt an in-flight capture")
        await gate.open()
        _ = try? await consumer.value
        try await Task.sleep(for: .milliseconds(100))
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 1, "a cancelled turn never sends the device result")
    }

    /// 続きの送信が届いたか分からないときは、同じ key と同じ body で送り直す（Hermes の idempotency に任せる）。
    func testAnUncertainContinuationIsResentWithTheSameKeyAndBody() async throws {
        let device = DeviceActionRecorder(HermesDeviceFeedback(cameraMessage: "画像を取得しました", jpeg: Self.jpeg))
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), .transportFailure, hermesAccepted("run-2")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: Self.lookAndSmile)],
                                              "run-2": [hermesRun("run-2", "completed", output: "見えたよ")]])
        let service = makeService(server, device: device)
        let outputs = try await collectReplies(try await service.streamReply(to: "見て"))
        XCTAssertEqual(outputs, ["見えたよ"])
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 3)
        XCTAssertEqual(posts[1].headers["Idempotency-Key"], posts[2].headers["Idempotency-Key"])
        XCTAssertEqual(posts[1].body, posts[2].body)
        let plans = await device.plans
        XCTAssertEqual(plans.count, 1, "resending never repeats the device actions")
    }

    /// 履歴では、制御の返事と、それに続く端末の結果の行を出さない。利用者の発言は、同じ形の文字でもそのまま出す。
    func testHistoryHidesOnlyTheDeviceExchange() async throws {
        let id = UUID()
        let example = "CAROT_RESULT \(id.uuidString)\nこの書式の意味を教えて"
        let result = HermesDeviceResult.text(id: id, cameraMessage: "画像を取得しました。") + "\n\n[Image attached at: /cache/api_1.jpg]"
        let history = try storedHistory([
            ["role": "user", "content": example],
            ["role": "user", "content": "これ何？"],
            ["role": "assistant", "content": Self.lookAndSmile],
            ["role": "tool", "content": "サーバー内部の処理"],
            ["role": "user", "content": result],
            ["role": "assistant", "content": "青いコップが見えるよ"],
            ["role": "user", "content": result],
            ["role": "assistant", "content": Self.lookAndSmile],
            ["role": "user", "content": "続きが届かなかった次の発言"],
            ["role": "assistant", "content": "なあに？"],
            ["role": "user", "content": "うなずいて"],
            ["role": "assistant", "content": "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"nod","intensity":"small"}}"# + "\nはい、どうぞ。"],
            ["role": "assistant", "content": "CAROT_ACTIONS\nnot json\n話していない言葉"],
            ["role": "user", "content": "見て"],
            ["role": "assistant", "content": Self.lookAndSmile],
            ["role": "tool", "content": "サーバー内部の処理"],
            ["role": "user", "content": result],
            ["role": "assistant", "content": "CAROT_ACTIONS\n" + #"{"express":{"expression":"happy"}}"# + "\n二重の指示で棄却した返事"],
        ])
        let service = makeService(FakeHermesServer(history: [history]), records: continued("catrobot-s1"))
        let transcript = try await service.transcript()
        XCTAssertEqual(transcript, [
            .init(speaker: .user, text: example),
            .init(speaker: .user, text: "これ何？"),
            .init(speaker: .cat, text: "青いコップが見えるよ"),
            .init(speaker: .user, text: result),
            .init(speaker: .user, text: "続きが届かなかった次の発言"),
            .init(speaker: .cat, text: "なあに？"),
            .init(speaker: .user, text: "うなずいて"),
            .init(speaker: .cat, text: "はい、どうぞ。"),
            .init(speaker: .user, text: "見て"),
        ])

        // 読んだページが結果の行から始まるとき、直前の制御はページの外にある。
        let page = try storedHistory([["role": "user", "content": result], ["role": "assistant", "content": "見えたよ"]])
        let paged = makeService(FakeHermesServer(history: [page]), records: continued("catrobot-s1"))
        let pagedTranscript = try await paged.transcript()
        XCTAssertEqual(pagedTranscript, [.init(speaker: .cat, text: "見えたよ")])
    }

    /// 表示するのは最新の 100 行だけ。その前の 20 行は、境界の状態を知るためだけに読む。
    /// 写真の続きで棄却した制御が表示の先頭に来ても、その言葉は出さない。本物の首の返事は、普通の境界ならそのまま残す。
    func testHistoryReadsContextRowsBeforeTheDisplayedRows() async throws {
        func chat(_ count: Int, _ tag: String) -> [[String: String]] {
            (0..<count).flatMap { i in
                [["role": "user", "content": "\(tag)の発言\(i)"], ["role": "assistant", "content": "\(tag)の返事\(i)"]]
            }
        }
        func shown(_ rows: [[String: String]]) -> [HermesTranscriptEntry] {
            rows.map { HermesTranscriptEntry(speaker: $0["role"] == "user" ? .user : .cat, text: $0["content"] ?? "") }
        }
        let result = HermesDeviceResult.text(id: UUID(), cameraMessage: "画像を取得しました。") + "\n\n[Image attached at: /cache/api_1.jpg]"
        let tail = chat(49, "後") + [["role": "user", "content": "最後の発言"]]
        // 前の 20 行の最後が写真の結果の行で、表示の先頭が棄却した続きの制御。
        let rejected = chat(8, "前") + [
            ["role": "user", "content": "見て"],
            ["role": "assistant", "content": Self.lookAndSmile],
            ["role": "tool", "content": "サーバー内部の処理"],
            ["role": "user", "content": result],
            ["role": "assistant", "content": "CAROT_ACTIONS\n" + #"{"express":{"expression":"happy"}}"# + "\n二重の指示で棄却した返事"],
        ] + tail
        // 前の 20 行の最後が利用者の発言で、表示の先頭が本物の首の返事。
        let nod = [["role": "tool", "content": "サーバー内部の処理"]] + chat(9, "前") + [
            ["role": "user", "content": "うなずいて"],
            ["role": "assistant", "content": "CAROT_ACTIONS\n" + #"{"move_head":{"gesture":"nod","intensity":"small"}}"# + "\nはい、どうぞ。"],
        ] + tail
        XCTAssertEqual(rejected.count, 120)
        XCTAssertEqual(nod.count, 120)

        let server = FakeHermesServer(history: [try storedHistory(rejected), try storedHistory(nod)])
        let service = makeService(server, records: continued("catrobot-s1"))
        let afterRejected = try await service.transcript()
        XCTAssertEqual(afterRejected, shown(tail))
        let afterNod = try await service.transcript()
        XCTAssertEqual(afterNod, [HermesTranscriptEntry(speaker: .cat, text: "はい、どうぞ。")] + shown(tail))
        let requests = await server.requests
        let limits = requests.filter { $0.url.path.hasSuffix("/messages") }.map { request in
            URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "limit" }?.value
        }
        XCTAssertEqual(limits, ["120", "120"])
    }

    /// 前の行が無いか、tool の行だけで状態が分からないときは、先頭の首・表情の制御を出さない（話したか分からない）。
    /// 普通の返事は先頭でもそのまま出す。
    func testAnUnknownLeadingControlIsNotShown() async throws {
        let unknownStart = try storedHistory([
            ["role": "tool", "content": "サーバー内部の処理"],
            ["role": "assistant", "content": "CAROT_ACTIONS\n" + #"{"express":{"expression":"happy"}}"# + "\n境界で分からない返事"],
            ["role": "user", "content": "次の発言"],
            ["role": "assistant", "content": "うん"],
        ])
        let ordinaryStart = try storedHistory([["role": "assistant", "content": "前の返事"], ["role": "user", "content": "次"]])
        let service = makeService(FakeHermesServer(history: [unknownStart, ordinaryStart]), records: continued("catrobot-s1"))
        let unknown = try await service.transcript()
        XCTAssertEqual(unknown, [.init(speaker: .user, text: "次の発言"), .init(speaker: .cat, text: "うん")])
        let ordinary = try await service.transcript()
        XCTAssertEqual(ordinary, [.init(speaker: .cat, text: "前の返事"), .init(speaker: .user, text: "次")])
    }

    // MARK: - 履歴

    func testAFreshSessionDoesNotReadHistoryAtPreparation() async throws {
        let server = FakeHermesServer()
        let service = makeService(server)
        try await service.prepareMemory()
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testRepeatedRestoreFailureKeepsTheSessionUntilTheUserStartsANewConversation() async throws {
        let records = continued()
        let server = FakeHermesServer(history: [Self.sessionNotFound, Self.sessionNotFound])
        let service = makeService(server, records: records, sessionIDs: ["catrobot-next"])
        for retry in [false, true] {
            do {
                if retry { try await service.retryMemoryOperation() }
                else { try await service.prepareMemory() }
                XCTFail("履歴を復旧できないときは、会話を勝手に切り替えない")
            } catch {
                XCTAssertEqual(error as? ConversationMemoryError, .unavailable)
            }
            let state = await service.memoryState()
            let record = await records.record
            XCTAssertEqual(state, .restoreFailed)
            XCTAssertEqual(record?.sessionID, "catrobot-old")
        }
        await service.reset()
        let record = await records.record
        let requests = await server.requests
        let state = await service.memoryState()
        XCTAssertEqual(state, .ready)
        XCTAssertEqual(record?.sessionID, "catrobot-next")
        XCTAssertEqual(requests.map(\.method), ["GET", "GET"])
    }

    func testRetryingAFailedRestoreReadsTheHistoryAgain() async throws {
        let server = FakeHermesServer(history: [Self.sessionNotFound, .json(200, #"""
            {"object":"list","session_id":"catrobot-old","data":[
              {"role":"user","content":"ただいま"},
              {"role":"assistant","content":"おかえり"}
            ]}
            """#)])
        let service = makeService(server, records: continued())
        do { try await service.prepareMemory(); XCTFail("the first read finds no session") } catch {}
        try await service.retryMemoryOperation()
        let state = await service.memoryState()
        XCTAssertEqual(state, .ready)
        let reads = await server.requests.filter { $0.method == "GET" && $0.url.path.hasSuffix("/messages") }
        XCTAssertEqual(reads.count, 2, "the retry reads the history again")
        for read in reads {
            let query = URLComponents(url: read.url, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(query?.first { $0.name == "limit" }?.value, "1")
            XCTAssertEqual(query?.first { $0.name == "order" }?.value, "latest")
        }
    }

    /// 受付の分からない送信しかない session は、Hermes に無くても失われたのではなく、まだ始まっていない。
    func testASubmissionThatNeverArrivedIsAFreshSessionNotALostOne() async throws {
        let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(origin: connection.origin, sessionID: "catrobot-s1",
                                                                         hasUncertainSubmission: true))
        let service = makeService(FakeHermesServer(history: [Self.sessionNotFound, Self.sessionNotFound]), records: records)
        try await service.prepareMemory()
        let state = await service.memoryState()
        XCTAssertEqual(state, .ready)
        let transcript = try await service.transcript()
        XCTAssertEqual(transcript, [])
    }

    func testASubmissionThatMayHaveArrivedIsShownInTheTranscript() async throws {
        let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(origin: connection.origin, sessionID: "catrobot-s1",
                                                                         hasUncertainSubmission: true))
        let server = FakeHermesServer(history: [.json(200, #"""
            {"object":"list","session_id":"catrobot-s1","data":[{"role":"user","content":"落ちる前の発言"}]}
            """#)])
        let transcript = try await makeService(server, records: records).transcript()
        XCTAssertEqual(transcript, [HermesTranscriptEntry(speaker: .user, text: "落ちる前の発言")])
    }

    func testAHistoryOutageDoesNotBlockTheConversation() async throws {
        let service = makeService(FakeHermesServer(history: [.transportFailure]), records: continued())
        try await service.prepareMemory()
        let state = await service.memoryState()
        XCTAssertEqual(state, .ready)
    }

    func testTheTranscriptShowsTheUserAndTheFinalCatTextOnly() async throws {
        let server = FakeHermesServer(history: [.json(200, #"""
            {"object":"list","session_id":"catrobot-old","data":[
              {"role":"user","content":"天気を調べて"},
              {"role":"assistant","content":"調べるね","tool_calls":[{"id":"c1"}],"reasoning":"private"},
              {"role":"tool","content":"晴れ","tool_call_id":"c1"},
              {"role":"assistant","content":"晴れだよ"},
              {"role":"user","content":"止めた発言"}
            ]}
            """#)])
        let transcript = try await makeService(server, records: continued()).transcript()
        XCTAssertEqual(transcript, [HermesTranscriptEntry(speaker: .user, text: "天気を調べて"),
                                    HermesTranscriptEntry(speaker: .cat, text: "晴れだよ"),
                                    HermesTranscriptEntry(speaker: .user, text: "止めた発言")])
    }

    func testTheTranscriptOfAConversationThatHasNotStartedIsEmpty() async throws {
        let server = FakeHermesServer()
        let transcript = try await makeService(server).transcript()
        XCTAssertEqual(transcript, [])
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    /// 受付の分からない最初の送信のあとでも、Hermes に会話があると読めたら受付済みとして残す（後で失われたら明示する）。
    func testAConversationFoundAfterAnUncertainFirstSubmissionIsReportedWhenLaterLost() async throws {
        let found = FakeHermesServer.Reply.json(200, #"""
            {"object":"list","session_id":"catrobot-s1","data":[{"role":"user","content":"落ちる前の発言"},{"role":"assistant","content":"やあ"}]}
            """#)
        for readsTranscript in [false, true] {
            let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(origin: connection.origin, sessionID: "catrobot-s1",
                                                                             hasUncertainSubmission: true))
            let first = makeService(FakeHermesServer(history: [found]), records: records)
            if readsTranscript { _ = try await first.transcript() } else { try await first.prepareMemory() }
            let record = await records.record
            XCTAssertEqual(record?.hasTurns, true, "Hermes has the conversation (transcript: \(readsTranscript))")
            XCTAssertEqual(record?.hasUncertainSubmission, true, "the uncertainty is not cleared without proof")

            let reconstructed = makeService(FakeHermesServer(history: [Self.sessionNotFound]), records: records)
            do {
                if readsTranscript { _ = try await reconstructed.transcript() } else { try await reconstructed.prepareMemory() }
                XCTFail("a conversation Hermes had must not silently become a new one (transcript: \(readsTranscript))")
            } catch {
                XCTAssertEqual(error as? ConversationMemoryError, .unavailable)
            }
            let state = await reconstructed.memoryState()
            XCTAssertEqual(state, .restoreFailed)
        }
    }

    /// 新しい会話に移った後に届いた、前の session の「見つからない」は、新しい会話を止めない。
    func testALateLostSessionAnswerForTheOldConversationDoesNotBlockTheNewOne() async throws {
        let records = continued("catrobot-old")
        let server = FakeHermesServer(history: [.gated("history", Self.sessionNotFound)])
        let service = makeService(server, records: records, sessionIDs: ["catrobot-next"])
        let reading = Task { try await service.transcript() }
        await server.waitUntilBlocked("history")
        await service.reset()
        await server.release("history")
        let transcript = try? await reading.value
        XCTAssertEqual(transcript, [], "the old conversation's answer is not shown for the new one")
        let state = await service.memoryState()
        XCTAssertEqual(state, .ready)
        let record = await records.record
        XCTAssertEqual(record?.sessionID, "catrobot-next")
    }

    // MARK: - 記憶の操作

    func testMemoryUpdatesStartWithTheCurrentState() async throws {
        let service = makeService(FakeHermesServer())
        try await service.prepareMemory()
        var updates = await service.memoryUpdates().makeAsyncIterator()
        let first = await updates.next()
        XCTAssertEqual(first, .ready)
    }
}

private actor TurnFinished {
    private(set) var value = false
    func mark() { value = true }
}

private func collectReplies(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
    var values: [String] = []
    for try await value in stream { values.append(value) }
    return values
}

/// 試験で決まった値を順に返す。尽きたら最後の値をくり返す。
private final class Sequenced<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value]
    init(_ values: [Value]) { self.values = values }
    func next() -> Value {
        lock.withLock { values.count > 1 ? values.removeFirst() : values[0] }
    }
}

/// 設定画面での変更を模す。service はターンごとにこれを読む。
private final class ConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HermesConnection?
    init(_ value: HermesConnection?) { self.value = value }
    func get() -> HermesConnection? { lock.withLock { value } }
    func set(_ newValue: HermesConnection?) { lock.withLock { value = newValue } }
}

private actor DraftLog {
    private(set) var drafts: [ReplyDraft] = []
    func append(_ draft: ReplyDraft) { drafts.append(draft) }
}

private actor PhotoAdoptionStore: HermesSessionRecordStore {
    let beforeAdoption = ConversationTestGate()
    private var record: HermesSessionRecord?

    func load() -> HermesSessionRecord? { record }

    func save(_ next: HermesSessionRecord?) async {
        if record?.unadoptedPhotoIDs != nil, next?.unadoptedPhotoIDs == nil {
            await beforeAdoption.wait()
        }
        record = next
    }
}
