import XCTest
@testable import CatRobot

/// 同じ会話が回復しないときの出口。通常の画面から「新しい会話を始める」で新しい Hermes の session へ移れる。
/// 新しい会話は session id を替えるだけで、前の run の停止・履歴の削除・忘却を意味しない。
@MainActor
final class HermesConversationExitTests: XCTestCase {
    private let connection = HermesConnection(endpoint: URL(string: "https://hermes.test:8443")!,
                                              credential: HermesCredential(apiKey: "client-key"))

    private func makeService(_ server: FakeHermesServer, records: InMemoryHermesSessionRecordStore) -> HermesConversationService {
        let resolved = connection
        let ids = ExitTestSequence(["catrobot-s1", "catrobot-s2", "catrobot-s3"])
        return HermesConversationService(connection: { resolved }, transport: server, records: records, clock: SteppingHermesClock(),
                                         timing: HermesConversationTiming(pollInterval: .seconds(1), turnDeadline: .seconds(5),
                                                                          submitRetryDelay: .seconds(1)),
                                         makeSessionID: { ids.next() }, makeIdempotencyKey: { UUID() })
    }

    private func makeCoordinator(_ harness: ConversationHarness) -> ConversationAppCoordinator {
        ConversationAppCoordinator(viewModel: harness.sut,
                                   wakeLock: ConversationScreenWakeLock(readIdleTimerDisabled: { false }, writeIdleTimerDisabled: { _ in }))
    }

    private static let unknown = FakeHermesServer.Reply.json(200,
        #"{"run_id":"stalled","status":"unknown","session_id":"catrobot-s1","admission_id":"adm_abc","execution_generation":7}"#)

    func testClosingSettingsAfterSwitchingProfilesLeavesOldRecoveryAndReplyBehind() async throws {
        let root = connection.endpoint.absoluteString
        for (blocked, sleep) in [(true, false), (true, true), (false, false)] {
            let suite = "profile-switch-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let keys = HermesKeyStoresFake()
            let profile = root + "/p/catrobot"
            let delayed = DelayedProfileStore()
            let settings = HermesConnectionSettings(defaults: defaults, credentials: { origin in
                if origin == profile { return delayed }
                return keys.store(for: origin)
            })
            try await settings.save(endpointText: root, apiKey: "client-key")
            let server = FakeHermesServer(runs: [hermesAccepted("first"), hermesAccepted("stalled")],
                polls: ["first": [hermesRun("first", "completed", output: "以前の返事")], "stalled": [Self.unknown]])
            let records = InMemoryHermesSessionRecordStore()
            let ids = ExitTestSequence(["catrobot-s1", "catrobot-s2"])
            let service = HermesConversationService(connection: { await settings.connection() }, transport: server,
                records: records, clock: SteppingHermesClock(), makeSessionID: { ids.next() })
            let h = ConversationHarness(replyOverride: service, memory: service)
            let clock = ManualRobotClock()
            let app = ConversationAppCoordinator(viewModel: h.sut,
                wakeLock: TestIdleTimerStorage(initialValue: false).makeWakeLock(),
                idleSettings: ConversationIdleSettings(defaults: defaults), idleClock: clock)
            app.beginConversation()
            await app.waitForOperations()
            await h.sut.submitTypedText("こんにちは")
            XCTAssertEqual(h.sut.viewState.accessibleReply, "以前の返事")

            app.openVoiceSettings(category: .hermesConnection)
            await app.waitForOperations()
            try await settings.save(endpointText: root + "/", apiKey: "rotated-key")
            app.closeVoiceSettings()
            await app.waitForOperations()
            XCTAssertEqual(h.sut.viewState.accessibleReply, "以前の返事")
            let original = await records.record
            XCTAssertEqual(original?.sessionID, "catrobot-s1")
            if blocked {
                await h.sut.submitTypedText("続き")
                XCTAssertTrue(h.sut.viewState.memoryState.blocksConversation)
            }
            let count = await server.requests.count
            app.openVoiceSettings(category: .hermesConnection)
            await app.waitForOperations()
            if sleep { await clock.advance(by: 600) }
            var draft = HermesConnectionSettings.Draft(endpointText: profile)
            draft.apiKey = "robot-key"
            let save = settings.beginSave(draft: draft)
            await delayed.gate.waitUntilEntered()
            app.closeVoiceSettings()
            var finished = false
            let closing = Task {
                await app.waitForOperations()
                finished = true
            }
            let early = await pollUntil(timeout: .milliseconds(50)) { finished }
            XCTAssertFalse(early)
            await delayed.gate.open()
            try await save.value
            await closing.value
            if sleep {
                XCTAssertEqual(app.inactivity.state, .sleeping)
                XCTAssertEqual(h.sut.viewState.phase, .paused)
                XCTAssertFalse(h.sut.viewState.memoryState.blocksConversation)
                app.makeActions(openSettings: {}).toggleListening()
                await app.waitForOperations()
            }
            XCTAssertEqual(h.sut.viewState.phase, .listening)
            XCTAssertFalse(h.sut.viewState.memoryState.blocksConversation)
            XCTAssertTrue(h.sut.viewState.allowsTypedSubmission)
            XCTAssertNil(h.sut.viewState.accessibleReply)
            let selected = await records.record
            XCTAssertEqual(selected?.sessionID, "catrobot-s2")
            XCTAssertEqual(selected?.origin, root + "/p/catrobot")
            let requests = await server.requests
            XCTAssertEqual(requests.count, count)
            await h.sut.shutdown()
        }
    }

    func testUnknownRunPausesOnFirstResponseWithoutDiscardingTheConversation() async {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("stalled")], polls: ["stalled": [Self.unknown]])
        let service = makeService(server, records: records)
        let h = ConversationHarness(replyOverride: service, memory: service)
        await h.sut.submitTypedText("続き")
        let state = h.sut.viewState
        XCTAssertEqual(state.phase, .paused)
        XCTAssertTrue(state.memoryPresentation.blocksConversation)
        XCTAssertTrue(state.memoryPresentation.message?.contains("保留") == true)
        let requests = await server.requests
        XCTAssertEqual(requests.filter { $0.method == "GET" }.count, 1)
        XCTAssertEqual(requests.filter { $0.method == "POST" }.count, 1, "do not stop, resolve or repeat the request")
        let saved = await records.record
        XCTAssertEqual(saved?.sessionID, "catrobot-s1")
        XCTAssertEqual(saved?.unsettledRunIDs, ["stalled"])
        await h.sut.shutdown()
    }

    func testAnUnknownPredecessorBlocksSubmissionWithoutLosingTheDraft() async {
        let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(
            origin: connection.origin, sessionID: "catrobot-s1", hasTurns: true, unsettledRunIDs: ["stalled"]))
        let server = FakeHermesServer(polls: ["stalled": [Self.unknown]])
        let service = makeService(server, records: records)
        let h = ConversationHarness(replyOverride: service, memory: service)
        h.sut.updateTypedText("次の質問")
        await h.sut.submitTypedText("次の質問")
        let posts = await server.runPosts
        XCTAssertTrue(posts.isEmpty)
        XCTAssertTrue(h.sut.viewState.memoryPresentation.blocksConversation)
        XCTAssertEqual(h.sut.viewState.typedText, "次の質問")
        await h.sut.shutdown()
    }

    private static let ended = FakeHermesServer.Reply.json(200,
        #"{"run_id":"stalled","session_id":"catrobot-s1","status":"cancelled"}"#)
    private static let receipt = FakeHermesServer.Reply.json(200, #"{"run_id":"stalled","status":"terminal","admission_id":"adm_abc","execution_generation":7}"#)

    private func resolutionID(_ state: ConversationMemoryState) -> UUID? {
        guard case .interrupted(let id) = state else { return nil }
        return id
    }

    func testRetryOnlyChecksAndExplicitResolutionContinuesSameConversationOnce() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("stalled"), hermesAccepted("next")],
            polls: ["stalled": [Self.unknown, Self.unknown, Self.unknown, Self.ended],
                    "next": [hermesRun("next", "completed", output: "続き")]], resolutions: [Self.receipt])
        let service = makeService(server, records: records)
        let h = ConversationHarness(replyOverride: service, memory: service)
        let app = makeCoordinator(h)
        let actions = app.makeActions(openSettings: {})
        h.sut.updateTypedText("こんばんは")
        await h.sut.submitTypedText("こんばんは")
        XCTAssertEqual(h.sut.viewState.typedText, "", "accepted text must not become a draft")
        actions.retryMemory()
        await app.waitForOperations()
        let reads = await server.requests.map(\.method)
        XCTAssertEqual(reads, ["POST", "GET", "GET"])
        let id = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
        actions.requestResolution(id)
        XCTAssertEqual(app.pendingResolution, id)
        app.confirmResolution(id)
        app.confirmResolution(id)
        await app.waitForOperations()
        let requests = await server.requests
        XCTAssertEqual(requests.filter { !$0.url.path.hasSuffix("messages") }.map(\.method),
                       ["POST", "GET", "GET", "GET", "POST", "GET"])
        let post = try XCTUnwrap(requests.first { $0.url.path == "/v1/runs/stalled/resolve-unknown" })
        XCTAssertEqual(post.headers["Content-Type"], "application/json")
        let body = try XCTUnwrap(post.jsonObject)
        XCTAssertEqual(Set(body.keys), ["admission_id", "execution_generation"])
        XCTAssertEqual(body["admission_id"] as? String, "adm_abc")
        XCTAssertEqual(body["execution_generation"] as? Int, 7)
        XCTAssertEqual(h.sut.viewState.memoryState, .ready)
        let saved = await records.record
        XCTAssertEqual(saved?.unsettledRunIDs, [])
        await h.sut.submitTypedText("その続きは？")
        let posts = await server.runPosts
        XCTAssertEqual(posts.compactMap { $0.jsonBody?["session_id"] }, ["catrobot-s1", "catrobot-s1"])
        XCTAssertEqual(h.sut.viewState.caption, "続き")
        await h.sut.shutdown()
    }

    func testSleepingDismissesConfirmationAndCannotResolveOnWake() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("stalled")], polls: ["stalled": [Self.unknown]])
        let service = makeService(server, records: InMemoryHermesSessionRecordStore())
        let h = ConversationHarness(replyOverride: service, memory: service)
        let app = makeCoordinator(h)
        let actions = app.makeActions(openSettings: {})
        await h.sut.submitTypedText("ねえ")
        let id = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
        actions.requestResolution(id)
        XCTAssertEqual(app.pendingResolution, id)
        app.inactivity.sleep()
        await app.waitForOperations()
        XCTAssertNil(app.pendingResolution)
        app.inactivity.wake()
        app.confirmResolution(id)
        await app.waitForOperations()
        let requests = await server.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "GET"])
        await h.sut.shutdown()
    }

    func testUnknownRunChangedDuringConfirmationNeverResolvesTheNewOwner() async throws {
        for fresh in [
            #"{"run_id":"stalled","status":"unknown","session_id":"catrobot-s1","admission_id":"adm_abc","execution_generation":8}"#,
            #"{"run_id":"stalled","status":"unknown","session_id":"catrobot-s1","admission_id":"different","execution_generation":7}"#,
            #"{"run_id":"stalled","status":"unknown","session_id":"other","admission_id":"adm_abc","execution_generation":7}"#,
            #"{"run_id":"stalled","status":"unknown","session_id":"catrobot-s1","admission_id":"adm_abc","execution_generation":"7"}"#
        ] {
            let records = InMemoryHermesSessionRecordStore()
            let server = FakeHermesServer(runs: [hermesAccepted("stalled")], polls: ["stalled": [Self.unknown, .json(200, fresh)]])
            let service = makeService(server, records: records)
            let h = ConversationHarness(replyOverride: service, memory: service)
            await h.sut.submitTypedText("ねえ")
            let id = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
            try? await service.resolveInterruptedRun(id)
            let state = await service.memoryState()
            XCTAssertTrue(state.blocksConversation)
            XCTAssertNotEqual(resolutionID(state), id)
            try? await service.resolveInterruptedRun(id)
            let requests = await server.requests
            XCTAssertEqual(requests.map(\.method), ["POST","GET","GET"])
            await h.sut.shutdown()
        }
    }

    func testUnknownWithoutEvidenceCanBeRecheckedOrLeftBehind() async {
        let incomplete = FakeHermesServer.Reply.json(200, #"{"run_id":"stalled","status":"unknown","session_id":"catrobot-s1"}"#)
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("stalled"), hermesAccepted("next")],
            polls: ["stalled": [incomplete], "next": [hermesRun("next", "completed", output: "やあ")]])
        let service = makeService(server, records: records)
        let h = ConversationHarness(replyOverride: service, memory: service)
        await h.sut.submitTypedText("ねえ")
        await h.sut.retryMemoryOperation()
        XCTAssertEqual(h.sut.viewState.memoryState, .interrupted(resolutionID: nil))
        await h.sut.startNewConversation()
        await h.sut.submitTypedText("別の質問")
        let posts = await server.runPosts
        XCTAssertEqual(posts.compactMap { $0.jsonBody?["session_id"] }, ["catrobot-s1", "catrobot-s2"])
        await h.sut.shutdown()
    }

    func testResolutionRequiresTerminalProofEvenAfterSuccessOrLostReceipt() async throws {
        for result in [Self.receipt, .transportFailure] {
            let records = InMemoryHermesSessionRecordStore()
            let server = FakeHermesServer(runs: [hermesAccepted("stalled")],
                polls: ["stalled": [Self.unknown, Self.unknown, .transportFailure, Self.ended]], resolutions: [result])
            let service = makeService(server, records: records)
            let h = ConversationHarness(replyOverride: service, memory: service)
            await h.sut.submitTypedText("ねえ")
            let id = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
            try? await service.resolveInterruptedRun(id)
            let blocked = await service.memoryState()
            XCTAssertEqual(blocked, .interrupted(resolutionID: nil))
            let saved = await records.record
            XCTAssertEqual(saved?.unsettledRunIDs, ["stalled"])
            try? await service.resolveInterruptedRun(id)
            try await service.retryMemoryOperation()
            let state = await service.memoryState()
            XCTAssertEqual(state, .ready)
            let requests = await server.requests
            XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/resolve-unknown") }.count, 1)
            await h.sut.shutdown()
        }
    }

    func testRecoveryAcceptsCompletedOrForgottenRunsAndReloadsHistoryWithoutResending() async throws {
        let done = FakeHermesServer.Reply.json(200,
            #"{"run_id":"stalled","session_id":"catrobot-s1","status":"completed","output":"やあ"}"#)
        let forgotten = FakeHermesServer.Reply.json(404, #"{"error":{"code":"run_not_found"}}"#)
        for (next, expectsPost) in [(done, false), (Self.unknown, true), (forgotten, false)] {
            let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(
                origin: connection.origin, sessionID: "catrobot-s1", hasTurns: true, unsettledRunIDs: ["stalled"]))
            let server = FakeHermesServer(polls: ["stalled": [Self.unknown, next, done]], resolutions: [Self.receipt])
            let service = makeService(server, records: records)
            let h = ConversationHarness(replyOverride: service, memory: service)
            await h.sut.submitTypedText("未送信")
            let id = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
            await server.enqueueHistory(.json(200, #"{"session_id":"new-tip","data":[]}"#))
            try? await service.resolveInterruptedRun(id)
            let saved = await records.record
            XCTAssertEqual(saved?.sessionID, "new-tip")
            XCTAssertEqual(saved?.unsettledRunIDs, [])
            let requests = await server.requests
            XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/resolve-unknown") }.count, expectsPost ? 1 : 0)
            let posts = await server.runPosts
            XCTAssertTrue(posts.isEmpty)
            await h.sut.shutdown()
        }
    }

    func testResolutionRefusalPreventsFurtherRequestsEvenOnRetry() async throws {
        let records = InMemoryHermesSessionRecordStore()
        let server = FakeHermesServer(runs: [hermesAccepted("stalled")], polls: ["stalled": [Self.unknown]],
                                      resolutions: [.json(401, "{}")])
        let service = makeService(server, records: records)
        let h = ConversationHarness(replyOverride: service, memory: service)
        await h.sut.submitTypedText("保留")
        let id = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
        try? await service.resolveInterruptedRun(id)
        try? await service.retryMemoryOperation()
        let requests = await server.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "GET", "GET", "POST"])
        let availability = await service.availability()
        XCTAssertEqual(availability, .hermesUnauthorized)
        await h.sut.shutdown()
    }

    func testRejectedCleanupAndCancelledCleanupLeaveUnsentDraftIntact() async {
        for cancel in [false, true] {
            let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(
                origin: connection.origin, sessionID: "catrobot-s1", hasTurns: true, unsettledRunIDs: ["old"]))
            let server = FakeHermesServer(stops: ["old": [.gated("cleanup", .json(401, "{}"))]])
            let service = makeService(server, records: records)
            let h = ConversationHarness(replyOverride: service, memory: service)
            h.sut.updateTypedText("  次の質問  ")
            let send = Task { await h.sut.submitTypedText("  次の質問  ") }
            await server.waitUntilBlocked("cleanup")
            XCTAssertEqual(h.sut.viewState.typedText, "  次の質問  ")
            if cancel { await h.sut.sceneBecameInactive() }
            await server.release("cleanup")
            await send.value
            XCTAssertEqual(h.sut.viewState.typedText, "  次の質問  ")
            let posts = await server.runPosts
            XCTAssertTrue(posts.isEmpty)
            await h.sut.shutdown()
        }
    }

    func testFirstExplicitRefusalRestoresOnlyUnchangedDraft() async {
        for replies in [[FakeHermesServer.Reply.json(401, "{}")], [.json(503, "{}")], [.transportFailure, .json(401, "{}")]] {
            let server = FakeHermesServer(runs: replies)
            let service = makeService(server, records: InMemoryHermesSessionRecordStore())
            let h = ConversationHarness(replyOverride: service, memory: service)
            h.sut.updateTypedText("  質問  ")
            await h.sut.submitTypedText("  質問  ")
            XCTAssertEqual(h.sut.viewState.typedText, replies.count == 1 ? "  質問  " : "")
            await h.sut.shutdown()
        }
    }

    func testUnknownOnRotatedTipUsesStableRootReportedByTheSameRun() async throws {
        let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(
            origin: connection.origin, sessionID: "tip", hasTurns: true))
        let server = FakeHermesServer(runs: [hermesAccepted("stalled")],
            polls: ["stalled": [Self.unknown, Self.unknown, Self.ended]], resolutions: [Self.receipt])
        let service = makeService(server, records: records)
        let h = ConversationHarness(replyOverride: service, memory: service)
        await h.sut.submitTypedText("続き")
        let id = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
        try await service.resolveInterruptedRun(id)
        let saved = await records.record
        XCTAssertEqual(saved?.sessionID, "tip")
        XCTAssertEqual(saved?.unsettledRunIDs, [])
        await h.sut.shutdown()
    }

    func testNoRestorationWhenTheQuestionWasSentButTheReceiptWasLost() async {
        let server = FakeHermesServer(runs: [.gated("post", .transportFailure)])
        let service = makeService(server, records: InMemoryHermesSessionRecordStore())
        let h = ConversationHarness(replyOverride: service, memory: service)
        h.sut.updateTypedText("質問")
        let send = Task { await h.sut.submitTypedText("質問") }
        await server.waitUntilBlocked("post")
        let cleared = await h.waitUntil { h.sut.viewState.typedText.isEmpty }
        XCTAssertTrue(cleared)
        h.sut.updateTypedText("次の下書き")
        await server.release("post")
        await send.value
        XCTAssertEqual(h.sut.viewState.typedText, "次の下書き")
        await h.sut.shutdown()
    }

    func testKnownPendingReceiptWithoutSessionDoesNotPermitSubmissionOrResolution() async {
        let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(
            origin: connection.origin, sessionID: "catrobot-old", hasTurns: true, unsettledRunIDs: ["stalled"],
            currentRunIDs: ["stalled"]))
        let missing = FakeHermesServer.Reply.json(200,
            #"{"run_id":"stalled","status":"unknown","admission_id":"adm_abc","execution_generation":7}"#)
        let server = FakeHermesServer(runs: [hermesAccepted("next")],
            polls: ["stalled": [missing], "next": [hermesRun("next", "completed", output: "やあ")]])
        let service = makeService(server, records: records)
        let h = ConversationHarness(replyOverride: service, memory: service)
        h.sut.updateTypedText("次の質問")
        await h.sut.submitTypedText("次の質問")
        let first = await server.runPosts
        XCTAssertTrue(first.isEmpty)
        XCTAssertEqual(h.sut.viewState.typedText, "次の質問")
        XCTAssertEqual(h.sut.viewState.memoryState, .interrupted(resolutionID: nil))
        await h.sut.startNewConversation()
        await h.sut.submitTypedText("次の質問")
        let posts = await server.runPosts
        XCTAssertEqual(posts.compactMap { $0.jsonBody?["session_id"] }, ["catrobot-s1"])
        await h.sut.shutdown()
    }

    func testTerminalReceiptWithoutSessionClearsOnlyTheKnownPendingRun() async {
        let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(
            origin: connection.origin, sessionID: "tip", hasTurns: true,
            unsettledRunIDs: ["stalled"], currentRunIDs: ["stalled"]))
        let server = FakeHermesServer(runs: [], polls: ["stalled": [
            .json(200, #"{"run_id":"stalled","status":"unknown"}"#),
            .json(200, #"{"run_id":"stalled","status":"cancelled"}"#)
        ]])
        let service = makeService(server, records: records)
        let h = ConversationHarness(replyOverride: service, memory: service)
        await h.sut.submitTypedText("続き")
        XCTAssertEqual(h.sut.viewState.memoryState, .interrupted(resolutionID: nil))
        await h.sut.retryMemoryOperation()
        let saved = await records.record
        XCTAssertEqual(saved?.unsettledRunIDs, [])
        XCTAssertEqual(saved?.sessionID, "tip")
        XCTAssertEqual(h.sut.viewState.memoryState, .ready)
        let requests = await server.requests
        XCTAssertEqual(requests.filter { $0.method == "POST" }.map(\.url.path), ["/v1/runs/stalled/stop"])
        await h.sut.shutdown()
    }

    func testResubmittingTheSameTextDuringRefusalGuidanceKeepsTheSecondSubmissionCleared() async {
        let server = FakeHermesServer(runs: [.json(503, "{}"), hermesAccepted("next")],
            polls: ["next": [hermesRun("next", "completed", output: "届いたよ")]])
        let service = makeService(server, records: InMemoryHermesSessionRecordStore())
        let h = ConversationHarness(replyOverride: service, memory: service, speakerAutomaticallyFinishes: false)
        h.sut.updateTypedText("質問")
        let original = Task { await h.sut.submitTypedText("質問") }
        let restored = await h.waitUntil {
            h.sut.viewState.isSpeakingFailureGuidance && h.sut.viewState.typedText == "質問"
        }
        XCTAssertTrue(restored)
        if restored {
            let retry = Task { await h.sut.submitTypedText("質問") }
            let accepted = await h.waitUntil { await server.runPosts.count == 2 }
            XCTAssertTrue(accepted)
            let cleared = await h.waitUntil { h.sut.viewState.typedText.isEmpty }
            XCTAssertTrue(cleared)
            await h.sut.shutdown()
            await retry.value
        } else {
            await h.sut.shutdown()
        }
        await original.value
        let posts = await server.runPosts
        XCTAssertEqual(Set(posts.compactMap { $0.headers["Idempotency-Key"] }).count, 2)
        XCTAssertEqual(h.sut.viewState.typedText, "")
    }

    func testExplicitRetryAfterRefusalChecksTheKeyAndReadsWithoutResolving() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("stalled")],
            polls: ["stalled": [Self.unknown, .json(401, "{}"), Self.unknown]],
            capabilities: [.json(200, "{}")])
        let service = makeService(server, records: InMemoryHermesSessionRecordStore())
        let h = ConversationHarness(replyOverride: service, memory: service, modelAvailabilityOverride: service)
        await h.sut.submitTypedText("保留")
        let initial = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
        await h.sut.retryMemoryOperation(confirming: initial)
        XCTAssertNil(resolutionID(h.sut.viewState.memoryState))
        await h.sut.retryMemoryOperation()
        let fresh = try XCTUnwrap(resolutionID(h.sut.viewState.memoryState))
        XCTAssertNotEqual(initial, fresh)
        let paths = await server.requests.map(\.url.path)
        XCTAssertEqual(paths, ["/v1/runs","/v1/runs/stalled","/v1/runs/stalled","/v1/capabilities","/v1/runs/stalled"])
        await h.sut.shutdown()
    }

    /// A long running turn still has the normal deadline and exit.
    func testAnUnansweredTurnOffersANewConversationThatMovesToAFreshSession() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-1"), hermesAccepted("run-2")],
                                      polls: ["run-1": [hermesRun("run-1", "running")],
                                              "run-2": [hermesRun("run-2", "completed", output: "やあ")]])
        let records = InMemoryHermesSessionRecordStore()
        let hermes = makeService(server, records: records)
        let harness = ConversationHarness(replyOverride: hermes, memory: hermes)
        let coordinator = makeCoordinator(harness)
        let actions = coordinator.makeActions(openSettings: { XCTFail("the iOS Settings app is not the exit") })

        await harness.sut.submitTypedText("ねえ")
        let failed = await harness.waitUntil(timeout: .seconds(3)) { harness.sut.viewState.phase == .failed(.replyTimedOut) }
        XCTAssertTrue(failed, "\(harness.sut.viewState.phase)")
        let exit = try XCTUnwrap(harness.sut.viewState.recoveries.first { $0.action == .startNewConversation })
        XCTAssertEqual(exit.title, "新しい会話を始める")

        actions.performRecovery(exit.action)
        await coordinator.waitForOperations()
        let notice = try XCTUnwrap(harness.sut.viewState.memoryNotice)
        XCTAssertFalse(notice.contains("削除") || notice.contains("消"), "a new conversation does not claim deletion: \(notice)")

        await harness.sut.submitTypedText("もう一度")
        let answered = await harness.waitUntil(timeout: .seconds(3)) { harness.sut.viewState.caption == "やあ" }
        XCTAssertTrue(answered, harness.sut.viewState.caption)
        let posts = await server.runPosts
        XCTAssertEqual(posts.compactMap { $0.jsonBody?["session_id"] }, ["catrobot-s1", "catrobot-s2"])
        let record = await records.record
        XCTAssertEqual(record?.unsettledRunIDs, ["run-1"], "the old run is not claimed stopped")
        await harness.sut.shutdown()
    }

    func testRepeatedMissingSessionDuringSleepCanBeReplacedAfterWaking() async {
        let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(origin: connection.origin, sessionID: "catrobot-old", hasTurns: true))
        let server = FakeHermesServer(history: Array(repeating: .json(404, #"{"error":{"code":"session_not_found"}}"#), count: 2))
        let hermes = makeService(server, records: records)
        let harness = ConversationHarness(replyOverride: hermes, memory: hermes)
        let clock = ManualRobotClock()
        let coordinator = ConversationAppCoordinator(viewModel: harness.sut,
            wakeLock: TestIdleTimerStorage(initialValue: false).makeWakeLock(), idleClock: clock)
        let actions = coordinator.makeActions(openSettings: {})
        coordinator.beginConversation()
        await coordinator.waitForOperations()
        XCTAssertEqual(harness.sut.viewState.memoryState, .restoreFailed)
        await clock.advance(by: Double(coordinator.inactivity.settings.sleepingMinutes) * 60)
        await coordinator.waitForOperations()
        actions.retryMemory()
        await coordinator.waitForOperations()
        XCTAssertEqual(coordinator.inactivity.state, .sleeping)
        XCTAssertEqual(harness.sut.viewState.memoryState, .restoreFailed)
        actions.toggleListening()
        await coordinator.waitForOperations()
        XCTAssertEqual(coordinator.inactivity.state, .awake)
        XCTAssertFalse(harness.calls.values.contains(.startRecognizer))
        let previous = await records.record
        XCTAssertEqual(previous?.sessionID, "catrobot-old")
        actions.startNewConversation()
        await coordinator.waitForOperations()
        let next = await records.record
        XCTAssertEqual(next?.sessionID, "catrobot-s1")
        XCTAssertEqual(harness.sut.viewState.phase, .listening)
        await harness.sut.shutdown()
    }

    /// Hermes に前の session が無い（restoreFailed）ときも、同じ出口で新しい session へ移って会話を続けられる。
    func testALostSessionOffersANewConversationThatUnblocksTheConversation() async throws {
        let records = InMemoryHermesSessionRecordStore(HermesSessionRecord(origin: connection.origin, sessionID: "catrobot-old", hasTurns: true))
        let server = FakeHermesServer(runs: [hermesAccepted("run-1")],
                                      polls: ["run-1": [hermesRun("run-1", "completed", output: "はじめまして")]],
                                      history: [.json(404, #"{"error":{"code":"session_not_found"}}"#)])
        let hermes = makeService(server, records: records)
        let harness = ConversationHarness(replyOverride: hermes, memory: hermes)
        let coordinator = makeCoordinator(harness)

        await harness.sut.submitTypedText("こんにちは")
        let blocked = await harness.waitUntil(timeout: .seconds(3)) { harness.sut.viewState.memoryState == .restoreFailed }
        XCTAssertTrue(blocked, "\(harness.sut.viewState.memoryState)")
        let presentation = harness.sut.viewState.memoryPresentation
        XCTAssertTrue(presentation.blocksConversation)
        let message = try XCTUnwrap(presentation.message)
        XCTAssertFalse(message.contains("削除") || message.contains("消"), message)

        coordinator.makeActions(openSettings: {}).startNewConversation()
        await coordinator.waitForOperations()
        XCTAssertEqual(harness.sut.viewState.memoryState, .ready)
        XCTAssertFalse(harness.sut.viewState.memoryPresentation.blocksConversation)

        await harness.sut.submitTypedText("はじめまして")
        let answered = await harness.waitUntil(timeout: .seconds(3)) { harness.sut.viewState.caption == "はじめまして" }
        XCTAssertTrue(answered, harness.sut.viewState.caption)
        let posts = await server.runPosts
        XCTAssertEqual(posts.compactMap { $0.jsonBody?["session_id"] }, ["catrobot-s1"], "the lost session is never sent again")
        await harness.sut.shutdown()
    }
}

private final class ExitTestSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String]
    init(_ values: [String]) { self.values = values }
    func next() -> String { lock.withLock { values.count > 1 ? values.removeFirst() : values[0] } }
}
