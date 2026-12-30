import AVFAudio
import Foundation
import UIKit
import XCTest
@testable import CatRobot

#if DEBUG
/// Only the dedicated runner opts into real HTTP. Offline tests below exercise the
/// fault fixture against the normal service without touching a device or network.
actor HermesConversationFaultTransport: HermesTransport {
    enum Fault: Sendable { case none, loseAcceptedReceipt, holdCompletedPoll }
    struct Proof: Sendable {
        var droppedOnce = false
        var sameKeyAndBody = false
        var replayed = false
        var uniqueRunCount = 0
        var heldRunID: String?
        var stopObserved = false
        var gateTimedOut = false
    }
    private let upstream: any HermesTransport
    private(set) var proof = Proof()
    private var fault = Fault.none
    private var submissions: [(key: String?, body: Data?)] = []
    private var accepted: Set<String> = []
    private var gate: CheckedContinuation<Void, Never>?
    private var watchdog: Task<Void, Never>?
    init(_ upstream: any HermesTransport) { self.upstream = upstream }
    func arm(_ fault: Fault) {
        releaseHeld()
        self.fault = fault
        proof = Proof()
        submissions = []
        accepted = []
    }
    func readLines(_ request: HermesHTTPRequest, until stop: @Sendable (String) -> Bool) async throws -> Bool? {
        try await upstream.readLines(request, until: stop)
    }

    func send(_ request: HermesHTTPRequest) async throws -> HermesHTTPResponse {
        // A stop request observation is not a stop ACK or proof of termination.
        if request.method == "POST", request.url.path.hasSuffix("/stop") { proof.stopObserved = true }
        let isSubmission = request.method == "POST" && request.url.path == "/v1/runs"
        if isSubmission, case .loseAcceptedReceipt = fault {
            submissions.append((request.headers["Idempotency-Key"], request.body))
        }
        let response = try await upstream.send(request)
        let payload = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
        if isSubmission, response.statusCode == 202, let id = payload?["run_id"] as? String,
           case .loseAcceptedReceipt = fault {
            accepted.insert(id)
            proof.uniqueRunCount = accepted.count
            proof.replayed = proof.replayed || payload?["replayed"] as? Bool == true
            if let first = submissions.first {
                proof.sameKeyAndBody = submissions.count >= 2 && first.key != nil && first.body != nil
                    && submissions.allSatisfy { $0.key == first.key && $0.body == first.body }
            }
            if !proof.droppedOnce {
                proof.droppedOnce = true
                throw HermesClientError.transport("acceptance: accepted response lost")
            }
        }
        if case .holdCompletedPoll = fault, request.method == "GET", request.url.path.hasPrefix("/v1/runs/"),
           response.statusCode == 200, payload?["status"] as? String == "completed",
           let id = payload?["run_id"] as? String, let output = payload?["output"] as? String, !output.isEmpty {
            fault = .none
            proof.heldRunID = id
            // A test failure must not strand the production worker forever.
            watchdog = Task {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                self.expireGate()
            }
            await withCheckedContinuation { gate = $0 }
        }
        return response
    }
    func waitForHeld(seconds: Double = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while gate == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return gate != nil
    }
    func releaseHeld() {
        watchdog?.cancel()
        watchdog = nil
        gate?.resume()
        gate = nil
    }
    private func expireGate() {
        proof.gateTimedOut = true
        releaseHeld()
    }
}

/// Uses the production composition, reply service, persistence, history and pinned
/// HTTP. Only hardware and transport failure timing are test dependencies.
@MainActor
final class HermesConversationLiveTests: XCTestCase {
    private enum Failure: Error { case criterion }
    private var receipt: [String: Any] = [:]
    private var phase = "bootstrap"

    /// Opt-in on the phone, using its saved HTTPS endpoint and Keychain credential. Use a separate
    /// preferences suite and session so this check doesn't change the user's selection or conversation.
    func testSavedConnectionOffersAndUsesSelectedModel() async throws {
#if targetEnvironment(simulator)
        throw XCTSkip("Run the selected-model live test on an iPhone")
#else
        let env = ProcessInfo.processInfo.environment
        guard env["HERMES_MODEL_PICKER_LIVE"] == "1", env["HERMES_CONVERSATION_LIVE"] == "1" else {
            throw XCTSkip("The live model-picker check requires explicit opt-in")
        }
        let endpoint = try XCTUnwrap(HermesConnectionSettings().endpoint, "実機に Hermes の接続先が保存されていません")
        let suite = "com.kamby.CatRobot.model-picker-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = ModelChoiceLiveTransport()
        let settings = HermesConnectionSettings(defaults: defaults, transport: recorder)
        try await settings.save(endpointText: endpoint.absoluteString, apiKey: "")
        let connection = await settings.connection()
        XCTAssertNotNil(connection?.origin, "実機の接続先に保存されたキーがありません")
        guard connection != nil else { return }
        await settings.refreshModels(force: false)
        let catalog = try XCTUnwrap(settings.models.catalog, "実機でのモデル一覧の取得結果: \(settings.models.phase)")
        let candidates = catalog.providers.flatMap { provider in
            provider.models.map { (provider.slug, $0) }
        }
        print("HERMES_MODEL_LIVE providers=\(catalog.providers.count) count=\(candidates.count)")
        let reasoning = candidates.filter { $0.1.reasoning == true }
        let candidate = reasoning.first { $0.0 == catalog.defaultProvider && $0.1.id != catalog.defaultModel }
            ?? reasoning.first { $0.0 != catalog.defaultProvider || $0.1.id != catalog.defaultModel }
            ?? reasoning.first ?? candidates.first
        let (provider, model) = try XCTUnwrap(candidate, "サーバーが選択可能なモデルを公開していません")
        settings.models.select(model: .init(provider: provider, model: model.id))
        let effort: HermesReasoningEffort? = settings.models.effortChoices.contains(.low) ? .low : nil
        settings.models.select(effort: effort)
        let composition = makeComposition(defaults, settings, InMemoryHermesSessionRecordStore(),
                                          FakeRobotTransport(), FakeFaceCaptureSource(authorization: .denied),
                                          RobotPreferences(defaults: defaults))
        let output = try await collect(try await service(composition).streamReply(to: "外部ツールは使わず「にゃ」と一言だけ返してください。"))
        XCTAssertFalse(output.joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let sent = await recorder.sent
        XCTAssertEqual(sent?.model, model.id)
        XCTAssertEqual(sent?.provider, provider)
        XCTAssertEqual(sent?.effort, effort?.rawValue)
        let acknowledged = await recorder.acknowledged
        if let acknowledged { XCTAssertEqual(acknowledged, model.id) }
        let served = await recorder.served
        if let served { XCTAssertEqual(served, model.id) }
        print("HERMES_MODEL_LIVE requested=\(model.id) effort=\(effort?.rawValue ?? "default") acknowledged=\(acknowledged ?? "not reported") served=\(served ?? "not reported")")
#endif
    }

    /// Times an already transcribed utterance through real audio playback. Each sample uses a fresh
    /// server session and the phone's selected model/voice. Only a generated blue square can be sent.
    func testSavedConnectionReplyLatency() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["HERMES_LATENCY_LIVE"] == "1", env["HERMES_CONVERSATION_LIVE"] == "1" else {
            throw XCTSkip("Opt in to the saved-connection latency benchmark")
        }
        let settings = HermesConnectionSettings()
        let savedConnection = await settings.connection()
        let connection = try XCTUnwrap(savedConnection, "実機に Hermes の接続先とキーが必要です")
        let options = settings.models.options(for: connection.origin)
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        let engine = SupertonicEngine(root: resources.appendingPathComponent("Supertonic"),
                                      manifest: resources.appendingPathComponent("supertonic-manifest.json"))
        let preset = SpeechVoiceSettings().selected
        let speaker = SupertonicSentenceSpeaker(engine: engine, voice: { preset })
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: format)
            .jpegData(withCompressionQuality: 0.75) { context in
                UIColor.blue.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
            }
        try await ResponseLatencyDeviceBenchmark.waitForForeground()
        let screenWasHeld = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = screenWasHeld }
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback)
        try audio.setActive(true)
        defer { try? audio.setActive(false) }
        try await speaker.prepare()
        for try await _ in try await speaker.speak("こんにちは。") {}

        for sample in 1...3 {
            for asksToLook in (sample.isMultiple(of: 2) ? [true, false] : [false, true]) {
                let sink = RecordingReplyTraceSink()
                let trace = ReplyTrace(sink: sink, now: { ProcessInfo.processInfo.systemUptime })
                let service = HermesConversationService(connection: { connection }, runOptions: { _ in options },
                    transport: settings.transport, records: InMemoryHermesSessionRecordStore(), deviceActions: { actions in
                        guard actions.look == true else { return HermesDeviceFeedback() }
                        return await ReplyTraceContext.withTool(.look) {
                            HermesDeviceFeedback(cameraMessage: "前面カメラのテスト画像です。", jpeg: photo)
                        }
                    })
                let prompt: String
                if env["HERMES_LATENCY_MULTISENTENCE"] == "1" {
                    prompt = asksToLook ? "目の前を見て。最初の一文で色を答え、その色から連想するものをあと二文で教えて。"
                                        : "「こんにちは。」で始めて、そのあと朝の挨拶を二文続けて話して。"
                } else {
                    prompt = asksToLook ? "目の前を見て、何色か一言で答えて。" : "短く「こんにちは」と一言だけ挨拶して。"
                }
                let playback = ReplyPlaybackCoordinator(reply: service, speaker: speaker, motion: NoopRobotMotionController())
                let answer = try await playback.run(prompt: prompt, trace: trace) { _ in }
                if asksToLook {
                    XCTAssertTrue(["青", "あお", "ブルー"].contains(where: answer.contains), "the answer must identify the test image")
                }
                let events = sink.events
                let photos = events.filter { $0.point == .toolStarted && $0.tool == .look }.count
                XCTAssertEqual(photos, asksToLook ? 1 : 0, "compare only turns with matching photo behavior")
                let start = try XCTUnwrap(events.first { $0.point == .request }?.at)
                let caption = try XCTUnwrap(events.first { $0.point == .firstCaption }?.at)
                let final = try XCTUnwrap(events.first { $0.point == .streamFinished }?.at)
                let voice = try XCTUnwrap(events.first { $0.point == .speechStarted }?.at)
                print("HERMES_REPLY_LATENCY sample=\(sample) photos=\(photos) replyMS=\(Int((caption - start) * 1000)) voiceMS=\(Int((voice - start) * 1000)) finalMS=\(Int((final - start) * 1000))")
                let runTools: [ReplyTraceTool?] = asksToLook ? [nil, .look] : [nil]
                for tool in runTools {
                    func time(_ point: ReplyTracePoint) -> TimeInterval? {
                        events.first { $0.point == point && $0.tool == tool }?.at
                    }
                    let post = try XCTUnwrap(time(.hermesPostStarted))
                    let accepted = try XCTUnwrap(time(.hermesRunAccepted))
                    let firstLine = time(.hermesFirstEventLine)
                    let openMS = firstLine.map { String(Int(($0 - accepted) * 1000)) } ?? "missing"
                    let delta = time(.hermesFirstDelta)
                    let rawMS = delta.map { String(Int(($0 - accepted) * 1000)) } ?? "missing"
                    print("HERMES_FIRST_TEXT sample=\(sample) photos=\(photos) leg=\(tool == nil ? "initial" : "photo") postAtMS=\(Int((post - start) * 1000)) acceptedAfterPostMS=\(Int((accepted - post) * 1000)) firstLineAfterAcceptMS=\(openMS) deltaAfterAcceptMS=\(rawMS)")
                }
            }
        }
    }

    /// Use only fixed test inputs and a separate session. Record actions without sending them to the robot.
    func testSavedConnectionVolumeInstructions() async throws {
#if targetEnvironment(simulator)
        throw XCTSkip("Requires a configured iPhone")
#else
        let env = ProcessInfo.processInfo.environment
        guard env["HERMES_CONVERSATION_LIVE"] == "1", env["CAROT_VOLUME_INTENT"] == "1" else {
            throw XCTSkip("Opt in to the volume intent test")
        }
        let settings = HermesConnectionSettings()
        let saved = await settings.connection()
        let connection = try XCTUnwrap(saved, "Hermes is not configured")
        let options = settings.models.options(for: connection.origin)
        let device = DeviceActionRecorder(.init(volume: .changed))
        let service = HermesConversationService(connection: { connection }, runOptions: { _ in options },
            transport: settings.transport, records: InMemoryHermesSessionRecordStore(), deviceActions: device.perform)
        let cases: [(String, VolumeRequest?)] = [
            ("声をもう少し大きくして", .steps(1)), ("もう少し下げて", .steps(-1)),
            ("ボリュームを3段階下げて", .steps(-3)), ("音量を50%にして", .percent(50)),
            ("音量を10%上げて", .points(10)), ("音量を上げないで", nil),
            ("テレビの音量を上げて", nil), ("「音量を上げて」って英語で何？", nil),
            ("うるさい", nil), ("音量を30段階上げて", nil), ("音量を最大にして", .percent(100))
        ]
        for (index, item) in cases.enumerated() {
            let offset = await device.plans.count
            let drafts = try await ReplyInputContext.$isVoice.withValue(true) {
                try await service.streamReplyDrafts(to: item.0)
            }
            var final = ""
            for try await draft in try XCTUnwrap(drafts) {
                if case .confirmed(let text) = draft { final = text }
            }
            let requests = await device.plans.dropFirst(offset).compactMap(\.volume)
            print("CAROT_HERMES case=\(index) actions=\(requests) words=\(final.count)")
            XCTAssertEqual(requests, item.1.map { [$0] } ?? [], "case \(index)")
            XCTAssertFalse(final.isEmpty)
            XCTAssertNotEqual(final, "音量をどう変えるか、もう一度教えてくれる？")
            XCTAssertNotEqual(final, "音量はそのままだよ。もう一度頼んでくれる？")
        }
#endif
    }

    /// A fixed request checks the gesture instructions against the saved model without moving hardware.
    func testSavedConnectionGestureInstructions() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["HERMES_LATENCY_LIVE"] == "1", env["HERMES_CONVERSATION_LIVE"] == "1" else {
            throw XCTSkip("Opt in to the saved-connection latency benchmark")
        }
        let settings = HermesConnectionSettings()
        let savedConnection = await settings.connection()
        let connection = try XCTUnwrap(savedConnection)
        let options = settings.models.options(for: connection.origin)
        let device = DeviceActionRecorder(HermesDeviceFeedback())
        let service = HermesConversationService(connection: { connection }, runOptions: { _ in options },
            transport: settings.transport, records: InMemoryHermesSessionRecordStore(), deviceActions: device.perform)
        let replies = try await collect(try await service.streamReply(to: "小さく一度うなずいて、嬉しい顔で返事して。"))
        let actions = await device.plans
        XCTAssertEqual(actions.compactMap { $0.moveHead?.gesture }, ["nod"])
        XCTAssertEqual(actions.compactMap { $0.express?.expression }, ["happy"])
        XCTAssertFalse(actions.contains { $0.look == true })
        XCTAssertFalse(replies.last?.isEmpty ?? true)
    }

    func testNormalConversationLifecycle() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["HERMES_CONVERSATION_LIVE"] == "1",
              let id = env["HERMES_CONVERSATION_RUN_ID"], UUID(uuidString: id) != nil,
              let source = env["HERMES_CONVERSATION_SOURCE_SHA256"], source.count == 64 else {
            throw XCTSkip("Use run_hermes_conversation_live_test.py after the UI-complete final freeze")
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent("HermesConversation/\(id)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let result = directory.appendingPathComponent("results.json")
        let suite = "com.kamby.CatRobot.hermes-conversation-live.\(id)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
#if targetEnvironment(simulator)
        let target = "simulator"
        let bootstrap = URL(fileURLWithPath: try XCTUnwrap(env["HERMES_CONVERSATION_BOOTSTRAP"]))
#else
        let target = "device"
        let bootstrap = documents.appendingPathComponent("hermes-conversation-bootstrap.json")
#endif
        receipt = ["schemaVersion": 1, "runID": id, "sourceInputSHA256": source, "target": target,
                   "startedAt": ISO8601DateFormatter().string(from: Date()), "physicalOperations": false,
                   "normalComposition": false, "processRestart": false, "outcome": "failed"]
        var credentials: KeychainHermesCredentialStore?
        var fault: HermesConversationFaultTransport?
        var recordsForCleanup: UserDefaultsHermesSessionRecordStore?
        var compositions: [ConversationComposition] = []
        let radio = FakeRobotTransport(), camera = FakeFaceCaptureSource(authorization: .denied)
        do {
            try require(CatRobotApp(environment: env).composition == nil)
            struct Endpoint: Decodable { let endpoint: URL }
            let endpoint = try JSONDecoder().decode(Endpoint.self, from: Data(contentsOf: bootstrap)).endpoint
            let origin = HermesConnection.origin(of: endpoint)
            let store = KeychainHermesCredentialStore(service: suite, account: origin)
            credentials = store
            let configurations = HermesProbeConfigurationStore(defaults: defaults)
            let imported = await HermesBootstrapImporter(file: bootstrap, credentials: store, configurations: configurations).import()
            try require(imported == .imported)
            let configuration = try XCTUnwrap(configurations.load())
            let storedCredential = try await store.load()
            let credential = try XCTUnwrap(storedCredential)
            receipt["bootstrapRemoved"] = !FileManager.default.fileExists(atPath: bootstrap.path)
            let pinned = PinnedURLSessionTransport(configuration: configuration)
            let transport = HermesConversationFaultTransport(pinned)
            fault = transport
            let settings = HermesConnectionSettings(defaults: defaults, credentials: {
                KeychainHermesCredentialStore(service: suite, account: $0)
            }, transport: transport)
            try await settings.save(endpointText: configuration.endpoint.absoluteString, apiKey: "")
            let records = UserDefaultsHermesSessionRecordStore(defaults: defaults)
            recordsForCleanup = records
            let preferences = RobotPreferences(defaults: defaults)
            preferences.trackingEnabled = false
            preferences.idleEnabled = false
            let first = makeComposition(defaults, settings, records, radio, camera, preferences)
            compositions.append(first)
            let firstService = try service(first)
            receipt["normalComposition"] = true

            phase = "twoTurns"
            let nonce = "cat" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let prompt = "会話の確認です。合言葉は \(nonce) です。覚えたら短く返事をしてください。"
            _ = try await collect(try await first.dependencies.reply.streamReply(to: prompt))
            let ignored = first.dependencies.addresseePolicy.route("山田さん、明日の打ち合わせは何時にしましょうか",
                at: 0, engagement: .inactive, wakePhrase: first.dependencies.wakePhrase()) == .ignore
            try require(ignored)
            // No nonce and no local transcript in turn two: only the server can supply the context.
            let recalled = try await collect(try await first.dependencies.reply.streamReply(to: "さっき教えた合言葉を、そのまま答えてください。"))
            let history = try await transcript(first, users: 2)
            let two = counts(history)
            receipt["twoTurns"] = ["ignoredWithoutWakePhrase": ignored,
                                   "contextMatched": recalled.joined().contains(nonce),
                                   "userRows": two.users, "assistantRows": two.assistants]
            try require(recalled.joined().contains(nonce) && two.users == 2 && two.assistants == 2)
            let storedRecord = await records.load()
            let saved = try XCTUnwrap(storedRecord)
            receipt["sessionID"] = saved.sessionID

            phase = "reconstruction"
            // A new consumer and store instances over persisted IDs; this is not a claim of a process restart.
            await first.dependencies.serviceTeardown()
            let restoredDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let restoredSettings = HermesConnectionSettings(defaults: restoredDefaults, credentials: {
                KeychainHermesCredentialStore(service: suite, account: $0)
            }, transport: transport)
            let restoredRecords = UserDefaultsHermesSessionRecordStore(defaults: restoredDefaults)
            let restored = makeComposition(restoredDefaults, restoredSettings, restoredRecords, radio, camera, preferences)
            compositions.append(restored)
            let restoredService = try service(restored)
            try require(restoredService !== firstService)
            try await restored.dependencies.memory.prepareMemory()
            let restoredHistory = try await transcript(restored, users: 2)
            let restoredID = await restoredRecords.load()?.sessionID
            receipt["reconstruction"] = ["sameSession": restoredID == saved.sessionID, "historyMatched": restoredHistory == history]
            try require(restoredID == saved.sessionID && restoredHistory == history)

            phase = "cancellation"
            await transport.arm(.holdCompletedPoll)
            let cancelPrompt = "取り消しの確認です。短く返事をしてください。"
            let cancelledStream = try await restored.dependencies.reply.streamReply(to: cancelPrompt)
            let consumer = Task { try await collect(cancelledStream) }
            guard await transport.waitForHeld(seconds: 70) else {
                consumer.cancel()
                _ = try? await consumer.value
                throw Failure.criterion
            }
            consumer.cancel() // Invalidates the real service's local generation before delivering the held result.
            let cancelledOutput = (try? await consumer.value) ?? []
            let stopDeadline = Date().addingTimeInterval(5)
            while !(await transport.proof.stopObserved), Date() < stopDeadline { try await Task.sleep(for: .milliseconds(10)) }
            await transport.releaseHeld()
            let cancelProof = await transport.proof
            let runID = try XCTUnwrap(cancelProof.heldRunID)
            let client = HermesRunClient(endpoint: configuration.endpoint, credential: credential, transport: pinned)
            let terminal = try await client.awaitTerminal(id: runID, deadline: .seconds(15))
            receipt["cancellation"] = ["runID": runID, "terminal": terminal.status.rawValue,
                                       "lateOutputRejected": cancelledOutput.isEmpty,
                                       "stopObserved": cancelProof.stopObserved, "gateTimedOut": cancelProof.gateTimedOut]
            try require(cancelledOutput.isEmpty && cancelProof.stopObserved && !cancelProof.gateTimedOut && terminal.status.isTerminal)

            phase = "reconnect"
            await transport.arm(.loseAcceptedReceipt)
            _ = try await collect(try await restored.dependencies.reply.streamReply(to: "再接続の確認です。一言だけ返事をしてください。"))
            let finalHistory = try await transcript(restored, users: 4)
            let finalCounts = counts(finalHistory)
            let replay = await transport.proof
            // The app keeps no local copy of turns. A late output is rejected when the cancelled stream yields nothing.
            let lateRejected = cancelledOutput.isEmpty
            var cancellation = receipt["cancellation"] as? [String: Any] ?? [:]
            cancellation["lateOutputRejected"] = lateRejected
            receipt["cancellation"] = cancellation
            receipt["reconnect"] = ["fault": "accepted-response-loss", "droppedOnce": replay.droppedOnce,
                                    "sameKeyAndBody": replay.sameKeyAndBody, "replayed": replay.replayed,
                                    "uniqueRunCount": replay.uniqueRunCount, "userRows": finalCounts.users,
                                    "assistantRows": finalCounts.assistants]
            try require(lateRejected && replay.droppedOnce && replay.sameKeyAndBody
                        && replay.replayed && replay.uniqueRunCount == 1 && finalCounts.users == 4 && finalCounts.assistants == 4)
            try require(radio.starts == 0 && radio.writtenData.isEmpty && camera.requests == 0
                        && camera.starts.isEmpty && camera.snapshotRequests.isEmpty)
            receipt["outcome"] = "success"
        } catch {
            // Fixed phase only: underlying errors can contain URLs or HTTP data.
            receipt["failurePhase"] = phase
        }
        await fault?.releaseHeld()
        for composition in compositions { await composition.dependencies.serviceTeardown() }
        // Preserve nonsecret recovery identifiers before removing this test's local state, including on failure.
        if let record = await recordsForCleanup?.load() {
            receipt["persistedSessionID"] = record.sessionID
            receipt["unsettledRunIDs"] = record.unsettledRunIDs
            receipt["uncertainSubmission"] = record.hasUncertainSubmission
        }
        do { try await credentials?.delete() } catch { receipt["outcome"] = "failed" }
        defaults.removePersistentDomain(forName: suite)
        let keyRemoved: Bool
        do { keyRemoved = try await credentials?.load() == nil } catch { keyRemoved = false }
        receipt["taskStateRemoved"] = keyRemoved && (defaults.persistentDomain(forName: suite) ?? [:]).isEmpty
        if receipt["taskStateRemoved"] as? Bool != true { receipt["outcome"] = "failed" }
        receipt["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: result, options: .atomic)
        XCTAssertEqual(receipt["outcome"] as? String, "success", "normal conversation acceptance failed at \(phase)")
    }

    private func makeComposition(_ defaults: UserDefaults, _ settings: HermesConnectionSettings,
                                 _ records: any HermesSessionRecordStore,
                                 _ radio: FakeRobotTransport, _ camera: FakeFaceCaptureSource, _ preferences: RobotPreferences) -> ConversationComposition {
        ConversationComposition.live(voiceSettings: SpeechVoiceSettings(defaults: defaults), connectionSettings: settings,
            sessionRecords: records, robotTransport: radio,
            robotPreferences: preferences, faceCaptureSource: camera)
    }
    private func service(_ composition: ConversationComposition) throws -> HermesConversationService {
        guard let service = composition.history as? HermesConversationService,
              let reply = composition.dependencies.reply as? MotionReplyGenerator,
              (reply.base as? HermesConversationService) === service,
              (composition.dependencies.memory as? HermesConversationService) === service,
              (composition.dependencies.modelAvailability as? HermesConversationService) === service else { throw Failure.criterion }
        return service
    }
    private func transcript(_ composition: ConversationComposition, users: Int) async throws -> [HermesTranscriptEntry] {
        var history: [HermesTranscriptEntry] = []
        for _ in 0..<40 {
            history = try await composition.history.transcript()
            let count = counts(history)
            if count.users == users && count.assistants == users { return history }
            try await Task.sleep(for: .milliseconds(250))
        }
        return history
    }
    private func counts(_ history: [HermesTranscriptEntry]) -> (users: Int, assistants: Int) {
        (history.filter { $0.speaker == .user }.count, history.filter { $0.speaker == .cat }.count)
    }
    private func require(_ condition: Bool) throws { if !condition { throw Failure.criterion } }
}

@MainActor
final class HermesConversationLiveSupportTests: XCTestCase {
    func testNormalConversationAcceptanceHasItsOwnInertAppHost() {
        let app = CatRobotApp(environment: ["HERMES_CONVERSATION_LIVE": "1"])
        XCTAssertNil(app.composition, "a real app scene must not start audio/camera/BLE alongside the fixture")
        XCTAssertFalse(app.isHermesProbe, "normal conversation acceptance is separate from the diagnostic bridge probe")
    }

    func testLostAcceptedReceiptRetriesSameBodyAndKeyAndAdoptsOnlyOnce() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-one"), .json(202, #"{"run_id":"run-one","status":"started","replayed":true}"#)],
                                      polls: ["run-one": [hermesRun("run-one", "completed", output: "一度だけ")]])
        let transport = HermesConversationFaultTransport(server)
        await transport.arm(.loseAcceptedReceipt)
        let service = makeService(transport)
        let output = try await collect(try await service.streamReply(to: "質問"))
        XCTAssertEqual(output, ["一度だけ"])
        let posts = await server.runPosts
        XCTAssertEqual(posts.count, 2, "the fixture must really lose the accepted response")
        let proof = await transport.proof
        XCTAssertTrue(proof.droppedOnce)
        XCTAssertTrue(proof.sameKeyAndBody)
        XCTAssertTrue(proof.replayed)
        XCTAssertEqual(proof.uniqueRunCount, 1)
    }

    func testCancellationRejectsAHeldCompletedResponseAndSendsTheRealStop() async throws {
        let server = FakeHermesServer(runs: [hermesAccepted("run-late")],
                                      polls: ["run-late": [hermesRun("run-late", "completed", output: "遅い返事")]])
        let transport = HermesConversationFaultTransport(server)
        await transport.arm(.holdCompletedPoll)
        let service = makeService(transport)
        let stream = try await service.streamReply(to: "取り消す")
        let consumer = Task { try await collect(stream) }
        guard await transport.waitForHeld() else {
            _ = try? await consumer.value
            XCTFail("completed HTTP response was delivered instead of being held for local cancellation")
            return
        }
        consumer.cancel()
        let adopted = (try? await consumer.value) ?? []
        await transport.releaseHeld()
        await server.waitForRequest { $0.url.path.hasSuffix("/stop") }
        XCTAssertTrue(adopted.isEmpty)
        let proof = await transport.proof
        XCTAssertEqual(proof.heldRunID, "run-late")
        XCTAssertTrue(proof.stopObserved)
        XCTAssertFalse(proof.gateTimedOut)
    }

    private func makeService(_ transport: any HermesTransport) -> HermesConversationService {
        let connection = HermesConnection(endpoint: URL(string: "https://hermes.test")!, credential: HermesCredential(apiKey: "dummy"))
        return HermesConversationService(connection: { connection }, transport: transport, records: InMemoryHermesSessionRecordStore(),
                                         clock: SteppingHermesClock(), makeSessionID: { "catrobot-fixture" })
    }
}

/// Records only selection fields, never headers, conversation text or raw responses.
private actor ModelChoiceLiveTransport: HermesTransport {
    struct Selection: Sendable {
        let model: String?
        let provider: String?
        let effort: String?
    }
    private let upstream = HermesURLSessionTransport()
    private(set) var sent: Selection?
    private(set) var acknowledged: String?
    private(set) var served: String?

    func readLines(_ request: HermesHTTPRequest, until stop: @Sendable (String) -> Bool) async throws -> Bool? {
        try await upstream.readLines(request, until: stop)
    }

    func send(_ request: HermesHTTPRequest) async throws -> HermesHTTPResponse {
        if request.method == "POST", request.url.path == "/v1/runs", let body = request.body,
           let payload = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let options = payload["model_options"] as? [String: Any]
            let reasoning = options?["reasoning"] as? [String: Any]
            sent = Selection(model: payload["model"] as? String, provider: payload["provider"] as? String,
                             effort: reasoning?["effort"] as? String)
        }
        let response = try await upstream.send(request)
        if request.method == "GET", request.url.path.hasPrefix("/v1/runs/"),
           let payload = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
           let runtime = payload["runtime"] as? [String: Any] {
            if let requested = runtime["requested"] as? [String: Any], let id = requested["model"] as? String, !id.isEmpty {
                acknowledged = id
            }
            if let id = runtime["model"] as? String, !id.isEmpty { served = id }
        }
        return response
    }
}

private func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
    var values: [String] = []
    for try await value in stream { values.append(value) }
    return values
}
#endif
