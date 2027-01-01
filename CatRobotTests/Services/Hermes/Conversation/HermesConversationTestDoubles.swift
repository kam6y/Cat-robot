import Foundation
@testable import CatRobot

/// Hermes API の fake。path で振り分け、run の作成・poll・stop・履歴を台本どおりに返す。
/// gated は test が release するまで応答を止める（取消と遅延応答の順序を固定するため）。
actor FakeHermesServer: HermesTransport {
    indirect enum Reply: Sendable {
        case json(Int, String)
        case transportFailure
        case gated(String, Reply)
        case cancellableReceipt(String, Reply)
        case cooperativelyGated(String)
    }

    private(set) var requests: [HermesHTTPRequest] = []
    private var runReplies: [Reply]
    private var pollReplies: [String: [Reply]]
    private var stopReplies: [String: [Reply]]
    private var resolutions: [Reply]
    private var historyReplies: [Reply]
    private var capabilityReplies: [Reply]
    private(set) var cancelledGates: Set<String> = []
    private var releasedEarly: Set<String> = []
    private var blocked: Set<String> = []
    private var gates: [String: CheckedContinuation<Void, Never>] = [:]

    /// run の event stream（GET /v1/runs/{id}/events）の台本。台本の無い run は未対応（nil）として、poll だけで進む。
    enum EventScript: Sendable {
        case unavailable
        case unauthorized
        case gatedRefusal(String)
        case gatedLine(String, String)
        /// 行を順に渡す。holdOpen なら、渡し終えても読む側が閉じるまで（取消まで）開いたままにする。
        case lines([String], holdOpen: Bool)
    }
    private var eventScripts: [String: EventScript]
    /// event stream の要求は `requests` に入れない（poll と送信の数・順序の試験を変えないため）。
    private(set) var eventRequests: [HermesHTTPRequest] = []
    private(set) var closedEventStreams = 0
    /// polls と stops は run id ごと。最後の 1 件はくり返す。stops の既定は installed Hermes の stopping 応答。
    init(runs: [Reply] = [], polls: [String: [Reply]] = [:], stops: [String: [Reply]] = [:], history: [Reply] = [],
         capabilities: [Reply] = [], events: [String: EventScript] = [:], resolutions: [Reply] = []) {
        self.resolutions = resolutions
        runReplies = runs
        pollReplies = polls
        stopReplies = stops
        historyReplies = history
        capabilityReplies = capabilities
        eventScripts = events
    }

    /// 台本の行を `stop` が true を返すまで渡す。nil は未対応、true は stop で読み終えた、false は stream が終わった。
    func readLines(_ request: HermesHTTPRequest, until stop: @Sendable (String) -> Bool) async throws -> Bool? {
        let parts = request.url.path.split(separator: "/")
        guard request.method == "GET", parts.count >= 2, parts.last == "events" else { return nil }
        eventRequests.append(request)
        switch eventScripts[String(parts[parts.count - 2])] ?? .unavailable {
        case .unavailable:
            return nil
        case let .gatedLine(name, line):
            await waitAtGate(name)
            defer { closedEventStreams += 1 }
            return stop(line)
        case let .gatedRefusal(name):
            await waitAtGate(name)
            throw HermesClientError.unauthorized
        case .unauthorized:
            throw HermesClientError.unauthorized
        case let .lines(lines, holdOpen):
            defer { closedEventStreams += 1 }
            for line in lines where stop(line) { return true }
            guard holdOpen else { return false }
            try await Task.sleep(for: .seconds(120))
            return false
        }
    }

    /// 実時間で待つ。2 秒で諦める。
    func waitForClosedEventStreams(_ count: Int) async {
        for _ in 0..<400 where closedEventStreams < count { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func enqueueHistory(_ reply: Reply) { historyReplies.append(reply) }

    func send(_ request: HermesHTTPRequest) async throws -> HermesHTTPResponse {
        requests.append(request)
        let path = request.url.path
        let reply: Reply
        if request.method == "POST", path.hasSuffix("/v1/runs") {
            reply = runReplies.isEmpty ? .transportFailure : runReplies.removeFirst()
        } else if request.method == "POST", path.hasSuffix("/resolve-unknown") {
            reply = resolutions.isEmpty ? .transportFailure : resolutions.removeFirst()
        } else if request.method == "POST", path.hasSuffix("/stop") {
            let id = String(path.split(separator: "/").dropLast().last ?? "")
            reply = Self.next(&stopReplies, id) ?? .json(200, #"{"run_id":"\#(id)","status":"stopping"}"#)
        } else if request.method == "GET", path.contains("/v1/runs/") {
            let id = String(path.split(separator: "/").last ?? "")
            reply = Self.next(&pollReplies, id) ?? .transportFailure
        } else if request.method == "GET", path.hasSuffix("/messages") {
            reply = historyReplies.isEmpty ? .transportFailure : historyReplies.removeFirst()
        } else if request.method == "GET", path.hasSuffix("/v1/capabilities") {
            reply = capabilityReplies.isEmpty ? .transportFailure : capabilityReplies.removeFirst()
        } else {
            reply = .json(404, #"{"detail":"not routed"}"#)
        }
        return try await respond(reply)
    }

    private static func next(_ queues: inout [String: [Reply]], _ id: String) -> Reply? {
        guard var queue = queues[id], let first = queue.first else { return nil }
        if queue.count > 1 { queue.removeFirst() }
        queues[id] = queue
        return first
    }

    private func respond(_ reply: Reply) async throws -> HermesHTTPResponse {
        switch reply {
        case .json(let status, let body):
            return HermesHTTPResponse(statusCode: status, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        case .transportFailure:
            throw HermesClientError.transport("NSURLErrorDomain -1005")
        case .gated(let name, let next):
            await waitAtGate(name)
            return try await respond(next)
        case .cancellableReceipt(let name, let accepted):
            await withTaskCancellationHandler {
                await waitAtGate(name)
            } onCancel: {
                Task { await self.cancelGate(name) }
            }
            try Task.checkCancellation()
            return try await respond(accepted)
        case .cooperativelyGated(let name):
            await withTaskCancellationHandler {
                await waitAtGate(name)
            } onCancel: {
                Task { await self.cancelGate(name) }
            }
            try Task.checkCancellation()
            throw HermesClientError.transport("released without acceptance")
        }
    }

    private func waitAtGate(_ name: String) async {
        if releasedEarly.remove(name) != nil { return }
        blocked.insert(name)
        await withCheckedContinuation { gates[name] = $0 }
    }

    private func cancelGate(_ name: String) {
        cancelledGates.insert(name)
        release(name)
    }

    func release(_ name: String) {
        blocked.remove(name)
        if let gate = gates.removeValue(forKey: name) { gate.resume() }
        else { releasedEarly.insert(name) }
    }

    func isBlocked(_ name: String) -> Bool { blocked.contains(name) }

    /// 実時間で待つ（worker は消費側と独立に進むため）。2 秒で諦める。
    func waitUntilBlocked(_ name: String) async {
        for _ in 0..<400 where !blocked.contains(name) { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func waitForRequest(_ matches: @Sendable (HermesHTTPRequest) -> Bool) async {
        for _ in 0..<400 where !requests.contains(where: matches) { try? await Task.sleep(for: .milliseconds(5)) }
    }

    var runPosts: [HermesHTTPRequest] { requests.filter { $0.method == "POST" && $0.url.path.hasSuffix("/v1/runs") } }
    var stops: [HermesHTTPRequest] { requests.filter { $0.url.path.hasSuffix("/stop") } }
}

actor InMemoryHermesSessionRecordStore: HermesSessionRecordStore {
    private(set) var record: HermesSessionRecord?
    init(_ record: HermesSessionRecord? = nil) { self.record = record }
    func load() -> HermesSessionRecord? { record }
    func save(_ record: HermesSessionRecord?) { self.record = record }

    /// 消費側と独立に進む worker の書き込みを実時間で待つ。2 秒で諦める。
    func waitUntil(_ matches: @Sendable (HermesSessionRecord?) -> Bool) async {
        for _ in 0..<400 where !matches(record) { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// sleep を test が起こすまで止める仮想時計（poll の待ちの途中で取り消す順序を固定するため）。時刻は起こしたときに進む。
actor GatedSleepHermesClock: HermesClock {
    private var current = Date(timeIntervalSince1970: 10_000)
    private var sleeper: CheckedContinuation<Void, Never>?
    func now() -> Date { current }
    func sleep(for duration: Duration) async throws {
        await withCheckedContinuation { sleeper = $0 }
        current += Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
    func wake() {
        sleeper?.resume()
        sleeper = nil
    }

    /// 実時間で待つ（worker は消費側と独立に進むため）。2 秒で諦める。
    func waitUntilAsleep() async {
        for _ in 0..<400 where sleeper == nil { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// 1 秒単位で進む仮想時計（sleep は即座に返り、時刻だけ進む）。
actor SteppingHermesClock: HermesClock {
    private var current = Date(timeIntervalSince1970: 10_000)
    func now() -> Date { current }
    func sleep(for duration: Duration) async throws {
        current = current.addingTimeInterval(TimeInterval(duration.components.seconds)
            + TimeInterval(duration.components.attoseconds) / 1e18)
        await Task.yield()
    }
}

extension HermesHTTPRequest {
    var jsonBody: [String: String]? {
        jsonObject as? [String: String]
    }
    /// 文字以外の値（画像つきの input など）を含む body。
    var jsonObject: [String: Any]? {
        body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}

/// Hermes の返事が選んだ端末の動作を記録し、決めた結果を返す。gate があれば、そこで止まる。
actor DeviceActionRecorder {
    private(set) var didCancel = false
    private func recordCancellation() { didCancel = true }
    private(set) var plans: [HermesDeviceActions] = []
    private(set) var completedExpressions: [String] = []
    private(set) var turns: [MotionTurnID?] = []
    private let feedback: HermesDeviceFeedback
    private let gate: ConversationTestGate?
    /// 撮影を含む plan だけを止める（撮影が長くかかる場合）。
    private let lookGate: ConversationTestGate?

    init(_ feedback: HermesDeviceFeedback, gate: ConversationTestGate? = nil, lookGate: ConversationTestGate? = nil) {
        self.feedback = feedback
        self.gate = gate
        self.lookGate = lookGate
    }

    func perform(_ plan: HermesDeviceActions) async throws -> HermesDeviceFeedback {
        plans.append(plan)
        turns.append(MotionTurnContext.current)
        if plan.look == true, let lookGate { await lookGate.wait() }
        if let gate {
            await withTaskCancellationHandler { await gate.wait() } onCancel: { Task { await self.recordCancellation() } }
        }
        if let expression = plan.express?.expression { completedExpressions.append(expression) }
        return feedback
    }
}

func hermesDeltaLine(_ text: String, run: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: ["event": "message.delta", "run_id": run, "delta": text])
    return "data: " + String(decoding: data, as: UTF8.self)
}

func hermesRun(_ id: String, _ status: String, output: String? = nil) -> FakeHermesServer.Reply {
    var fields = ["run_id": id, "status": status, "session_id": "s"]
    fields["output"] = output
    let data = try! JSONSerialization.data(withJSONObject: fields)
    return .json(200, String(decoding: data, as: UTF8.self))
}

func hermesAccepted(_ id: String) -> FakeHermesServer.Reply {
    .json(202, #"{"run_id":"\#(id)","status":"started","replayed":false}"#)
}

/// method と path で応答を返す transport。指定した経路は最初の要求だけ gate で待つ。
actor RoutedHermesTransport: HermesTransport {
    private var replies: [String: [(Int, String)]]
    private var gates: [String: ConversationTestGate]
    private(set) var requests: [HermesHTTPRequest] = []

    init(_ replies: [String: [(Int, String)]], gates: [String: ConversationTestGate] = [:]) {
        self.replies = replies
        self.gates = gates
    }

    func send(_ request: HermesHTTPRequest) async throws -> HermesHTTPResponse {
        requests.append(request)
        let route = "\(request.method) \(request.url.path)"
        if let gate = gates.removeValue(forKey: route) { await gate.wait() }
        guard var queue = replies[route], !queue.isEmpty else { throw HermesClientError.transport("not routed") }
        let (status, body) = queue.removeFirst()
        replies[route] = queue
        return HermesHTTPResponse(statusCode: status, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
    }
}
