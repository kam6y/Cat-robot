import Foundation

/// Hermes run API の最小クライアント。HTTPS だけを話す。最終出力は poll（GET /v1/runs/{id}）で受け取る。
/// run の event stream（SSE）から途中の本文と完了通知を受け取る。確定した本文には run の GET を使う。
/// 取消は stop を送って poll し、Hermes が報告した terminal をそのまま返す（cancelled を作らない）。
actor HermesRunClient {
    /// API の base（profile の path prefix を含んでよい）。各 path はこの後ろにつなぐ。
    private let endpoint: URL
    private let credential: HermesCredential
    private let transport: any HermesTransport
    private let clock: any HermesClock
    private let idempotencyKey: @Sendable () async -> UUID
    private let requestTimeout: TimeInterval
    private let pollInterval: Duration

    init(endpoint: URL,
         credential: HermesCredential,
         transport: any HermesTransport,
         clock: any HermesClock = SystemHermesClock(),
         idempotencyKey: @escaping @Sendable () async -> UUID = { UUID() },
         requestTimeout: TimeInterval = 15,
         pollInterval: Duration = .seconds(1)) {
        self.endpoint = endpoint
        self.credential = credential
        self.transport = transport
        self.clock = clock
        self.idempotencyKey = idempotencyKey
        self.requestTimeout = requestTimeout
        self.pollInterval = pollInterval
    }

    func capabilities() async throws -> HermesCapabilities {
        let response = try await send("GET", path: "v1/capabilities", expectedStatus: 200)
        return HermesCapabilities(raw: response.body)
    }

    func createRun(input: String) async throws -> HermesRunHandle {
        try await postRun(RunInput(input: input), idempotencyKey: await idempotencyKey())
    }

    /// 明示 session の続き。同じターンの再送は同じ key と同じ body にする（Hermes は body 全体で同一性を判定する）。
    /// 履歴は Hermes が session から読むので、端末の会話は送らない。
    /// instructions は Hermes の ephemeral system prompt（その run だけに重ねる）。nil なら送らない。
    /// options はその run のモデルと effort。nil（または既定）なら何も足さず、Hermes の既定で動く。
    /// image は JPEG 1 枚。あれば input を、Hermes の /v1/runs が画像として受け取る形（user の message 1 件に、
    /// text と image_url の data URL）にする。無ければ input は今までどおりの文字列。
    // Forward the caller’s isolation so its final session check and transport handoff stay on the same actor.
    func createRun(input: String, sessionID: String, idempotencyKey: UUID, instructions: String? = nil,
                   options: HermesRunOptions? = nil, image: Data? = nil,
                   onSubmit: (@Sendable () -> Void)? = nil,
                   isolation: isolated (any Actor)? = nil) async throws -> HermesRunHandle {
        guard HermesIdentifier.isValid(sessionID) else { throw HermesClientError.invalidSessionID }
        let content: RunContent = image.map { .withImage(text: input, jpeg: $0) } ?? .text(input)
        return try await postRun(ModelInput(input: content, sessionID: sessionID, instructions: instructions, options: options),
                                 idempotencyKey: idempotencyKey, onSubmit: onSubmit, isolation: isolation)
    }

    /// run が終わったこと（承認の待ちを含む）を event stream で待つ。この run の返事の文字の差分と区切りは onProgress に渡す。
    /// - settled: この run の終わりか承認の待ちを見た（状態は GET で読み直す）。
    /// - refused: stream の要求が 401（ほかの要求の 401 と同じく、接続の拒否）。
    /// - unavailable: 未対応・200 以外・切断・取消。呼び出し側は今の poll だけで進む。
    func awaitRunSignal(id: String, onProgress: @escaping @Sendable (HermesRunProgress) -> Void,
                        onFirstLine: (@Sendable () -> Void)? = nil,
                        isolation: isolated (any Actor)? = nil) async -> HermesRunSignal {
        guard HermesIdentifier.isValid(id), !Task.isCancelled else { return .unavailable }
        let request = authorizedRequest("GET", path: "v1/runs/\(id)/events", headers: ["Accept": "text/event-stream"],
                                        timeout: Self.eventStreamIdleTimeout)
        let reader = HermesRunEventReader(runID: id, onProgress: onProgress, onFirstLine: onFirstLine)
        do {
            let settled = try await transport.readLines(request, until: { reader.read($0) })
            return settled == true ? .settled : .unavailable
        } catch HermesClientError.unauthorized {
            return .refused
        } catch {
            return .unavailable
        }
    }

    /// stream の無通信の上限。Hermes は 10 秒ごとに keepalive の comment を送る（api_server.py の SSE keepalive）。
    static let eventStreamIdleTimeout: TimeInterval = 30

    /// 設定に出すモデルの候補。Hermes の native inventory（未設定の provider は含めない）を読む。
    /// 401 はほかの要求と同じ `.unauthorized`、ほかの失敗はその HTTP status。
    /// refresh は利用者が明示したときだけ（Hermes が custom provider を probe し直し、cache を捨てる）。
    func modelCatalog(refresh: Bool = false) async throws -> HermesModelCatalog {
        var query = [URLQueryItem(name: "include_unconfigured", value: "false")]
        if refresh { query.append(URLQueryItem(name: "refresh", value: "true")) }
        let response = try await exchange("GET", path: "api/model/options", query: query)
        guard response.statusCode == 200 else { throw HermesClientError.httpStatus(response.statusCode) }
        return try HermesModelCatalog.inventory(from: response.body)
    }

    /// Hermes が正本の会話履歴の最新ページ（古い順）。応答の session_id は圧縮後の tip を指すことがある。
    /// Hermes に行が無い session（初回 run 前の新しい id、または Hermes 側で消えた session）は sessionNotFound。
    func history(sessionID: String, limit: Int = 100) async throws -> HermesSessionHistory {
        guard HermesIdentifier.isValid(sessionID) else { throw HermesClientError.invalidSessionID }
        let query = [URLQueryItem(name: "order", value: "latest"), URLQueryItem(name: "limit", value: String(limit)),
                     URLQueryItem(name: "inline_images", value: "false")]
        let response = try await exchange("GET", path: "api/sessions/\(sessionID)/messages", query: query)
        if response.statusCode == 404,
           (try? JSONDecoder().decode(ErrorEnvelope.self, from: response.body))?.error.code == "session_not_found" {
            throw HermesClientError.sessionNotFound
        }
        guard response.statusCode == 200 else { throw HermesClientError.httpStatus(response.statusCode) }
        guard let payload = try? JSONDecoder().decode(HistoryPayload.self, from: response.body),
              HermesIdentifier.isValid(payload.session_id) else {
            throw HermesClientError.malformedResponse
        }
        return HermesSessionHistory(sessionID: payload.session_id, messages: payload.data)
    }

    private func postRun(_ input: some Encodable, idempotencyKey: UUID,
                         onSubmit: (@Sendable () -> Void)? = nil,
                         isolation: isolated (any Actor)? = nil) async throws -> HermesRunHandle {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let response = try await send("POST", path: "v1/runs", expectedStatus: 202,
                                      headers: ["Content-Type": "application/json", "Idempotency-Key": idempotencyKey.uuidString],
                                      body: encoder.encode(input), onSubmit: onSubmit, isolation: isolation)
        let payload = try Self.decodeRun(response.body)
        return HermesRunHandle(runID: payload.run_id, status: .init(rawValue: payload.status), replayed: payload.replayed ?? false)
    }

    func run(id: String, timeout: TimeInterval? = nil) async throws -> HermesRunState {
        guard HermesIdentifier.isValid(id) else { throw HermesClientError.invalidRunID }
        let response = try await send("GET", path: "v1/runs/\(id)", expectedStatus: 200, timeout: timeout)
        let payload = try Self.decodeRun(response.body)
        guard payload.run_id == id else { throw HermesClientError.malformedResponse }
        var result = HermesRunState(runID: id, status: .init(rawValue: payload.status),
                                    sessionID: payload.session_id, output: payload.output)
        if result.status == .unknown,
           let execution = try? JSONDecoder().decode(HermesExecution.self, from: response.body), execution.isValid {
            result.execution = execution
        }
        return result
    }

    /// Only the explicit run_not_found response settles a forgotten receipt. Other 404s are errors.
    func recoveryStatus(id: String) async throws -> HermesRunState? {
        do { return try await run(id: id) }
        catch HermesClientError.runNotFound { return nil }
    }

    /// An acknowledgement is not a terminal result. The owner must still poll this run.
    func resolveUnknown(id: String, execution: HermesExecution, isolation: isolated (any Actor)?) async throws {
        guard HermesIdentifier.isValid(id), execution.isValid else { throw HermesClientError.malformedResponse }
        let response = try await send("POST", path: "v1/runs/\(id)/resolve-unknown", expectedStatus: 200,
                                      headers: ["Content-Type": "application/json"], body: JSONEncoder().encode(execution),
                                      isolation: isolation)
        guard (try? JSONDecoder().decode(StopPayload.self, from: response.body))?.run_id == id else {
            throw HermesClientError.malformedResponse
        }
    }

    /// stop の応答が告げた status（stopping、またはすでに終わっていた run の terminal）。応答に無ければ nil。
    @discardableResult
    func stop(id: String, timeout: TimeInterval? = nil) async throws -> HermesRunStatus? {
        guard HermesIdentifier.isValid(id) else { throw HermesClientError.invalidRunID }
        let response = try await send("POST", path: "v1/runs/\(id)/stop", timeout: timeout)
        guard !response.body.isEmpty else { return nil }
        guard let payload = try? JSONDecoder().decode(StopPayload.self, from: response.body),
              payload.run_id == nil || payload.run_id == id else { throw HermesClientError.malformedResponse }
        return payload.status.map { HermesRunStatus(rawValue: $0) }
    }

    func awaitTerminal(id: String, deadline: Duration) async throws -> HermesRunState {
        let start = await clock.now()
        let limit = deadline.timeInterval
        var lastStatus: String?
        while true {
            try Task.checkCancellation()
            guard await clock.now().timeIntervalSince(start) < limit else {
                throw HermesClientError.deadlineExceeded(lastStatus: lastStatus)
            }
            let state = try await run(id: id)
            lastStatus = state.status.rawValue
            // 期限前に出した poll で観測した terminal は、応答が期限をまたいでも捨てない（取消の記録にも使う）。
            if state.status.isTerminal { return state }
            let remaining = limit - (await clock.now().timeIntervalSince(start))
            guard remaining > 0 else { throw HermesClientError.deadlineExceeded(lastStatus: lastStatus) }
            try await clock.sleep(for: min(pollInterval, .seconds(remaining)))
        }
    }

    /// 通信側の停止処理。端末の世代失効とbridgeのrevokeは呼出元が先に行う。
    func cancel(id: String, deadline: Duration) async throws -> HermesRunState {
        try await stop(id: id)
        return try await awaitTerminal(id: id, deadline: deadline)
    }

    private func send(_ method: String, path: String, expectedStatus: Int? = nil,
                      headers: [String: String] = [:], body: Data? = nil,
                      timeout: TimeInterval? = nil, onSubmit: (@Sendable () -> Void)? = nil,
                      isolation: isolated (any Actor)? = nil) async throws -> HermesHTTPResponse {
        let response = try await exchange(method, path: path, headers: headers, body: body,
                                          timeout: timeout, onSubmit: onSubmit, isolation: isolation)
        if response.statusCode == 404,
           (try? JSONDecoder().decode(ErrorEnvelope.self, from: response.body))?.error.code == "run_not_found" {
            throw HermesClientError.runNotFound
        }
        guard expectedStatus.map({ $0 == response.statusCode }) ?? (200..<300).contains(response.statusCode) else {
            throw HermesClientError.httpStatus(response.statusCode)
        }
        return response
    }

    /// 認証付きの 1 往復。401 だけはここで専用のエラーにし、他の status の判定は呼び出し側に任せる。
    private func exchange(_ method: String, path: String, headers: [String: String] = [:], body: Data? = nil,
                          query: [URLQueryItem] = [], timeout: TimeInterval? = nil,
                          onSubmit: (@Sendable () -> Void)? = nil,
                          isolation: isolated (any Actor)? = nil) async throws -> HermesHTTPResponse {
        try Task.checkCancellation()
        let request = authorizedRequest(method, path: path, headers: headers, body: body, query: query,
                                        timeout: min(timeout ?? requestTimeout, requestTimeout))
        onSubmit?()
        let response = try await transport.send(request)
        if response.statusCode == 401 { throw HermesClientError.unauthorized }
        return response
    }

    private nonisolated func authorizedRequest(_ method: String, path: String, headers: [String: String],
                                               body: Data? = nil, query: [URLQueryItem] = [], timeout: TimeInterval) -> HermesHTTPRequest {
        var authenticated = headers
        authenticated["Authorization"] = "Bearer \(credential.apiKey)"
        var url = endpoint.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        return HermesHTTPRequest(method: method, url: url, headers: authenticated, body: body, timeout: timeout)
    }

    // Cleanup combines this inactivity limit with its own wall-clock budget.
    nonisolated var maximumRequestDuration: TimeInterval { requestTimeout }

    private struct RunInput: Encodable { let input: String }
    private struct StopPayload: Decodable { let run_id: String?; let status: String? }
    /// nil の field は送らない（既定のときは、モデルの選択を足す前と同じ body）。
    private struct ModelInput: Encodable {
        let input: RunContent
        let session_id: String
        let instructions: String?
        let model: String?
        let provider: String?
        let model_options: ModelOptions?

        init(input: RunContent, sessionID: String, instructions: String?, options: HermesRunOptions?) {
            self.input = input
            session_id = sessionID
            self.instructions = instructions
            model = options?.model?.model
            provider = options?.model?.provider
            model_options = options?.effort.map(ModelOptions.init(effort:))
        }
    }
    /// run の input。Hermes が画像として読むのは、最後の message の content にある `image_url` の data URL だけ。
    private enum RunContent: Encodable {
        case text(String)
        case withImage(text: String, jpeg: Data)

        private struct Message: Encodable {
            let role: String
            let content: [Part]
        }
        private struct Part: Encodable {
            struct ImageURL: Encodable { let url: String }
            let type: String
            let text: String?
            let image_url: ImageURL?
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let text):
                try container.encode(text)
            case let .withImage(text, jpeg):
                let image = Part.ImageURL(url: "data:image/jpeg;base64," + jpeg.base64EncodedString())
                try container.encode([Message(role: "user", content: [
                    Part(type: "text", text: text, image_url: nil),
                    Part(type: "image_url", text: nil, image_url: image),
                ])])
            }
        }
    }
    /// Hermes の `model_options.reasoning`。段階は effort、オフは enabled=false。
    private struct ModelOptions: Encodable {
        struct Reasoning: Encodable {
            let effort: String?
            let enabled: Bool?
        }
        let reasoning: Reasoning

        init(effort: HermesReasoningEffort) {
            reasoning = effort == .off ? Reasoning(effort: nil, enabled: false) : Reasoning(effort: effort.rawValue, enabled: nil)
        }
    }
    private struct HistoryPayload: Decodable { let session_id: String; let data: [HermesSessionMessage] }
    private struct ErrorEnvelope: Decodable {
        struct Detail: Decodable { let code: String? }
        let error: Detail
    }
    private struct RunPayload: Decodable {
        let run_id: String
        let status: String
        let replayed: Bool?
        let session_id: String?
        let output: String?
    }

    private static func decodeRun(_ body: Data) throws -> RunPayload {
        guard let payload = try? JSONDecoder().decode(RunPayload.self, from: body), HermesIdentifier.isValid(payload.run_id) else {
            throw HermesClientError.malformedResponse
        }
        return payload
    }
}

struct HermesSessionHistory: Equatable, Sendable {
    let sessionID: String
    let messages: [HermesSessionMessage]
}

/// Hermes の会話 1 行。本文は文字列か、型付き part の配列（text part だけをつなぐ）。reasoning は読まない。
struct HermesSessionMessage: Decodable, Equatable, Sendable {
    let role: String
    let content: String?
    let displayKind: String?
    /// tool 呼び出しを運ぶ assistant 行（最終の返事ではない）。
    let hasToolCalls: Bool

    init(role: String, content: String?, displayKind: String? = nil, hasToolCalls: Bool = false) {
        self.role = role
        self.content = content
        self.displayKind = displayKind
        self.hasToolCalls = hasToolCalls
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(String.self, forKey: .role)
        displayKind = try? container.decodeIfPresent(String.self, forKey: .displayKind)
        let text: String?
        if let plain = try? container.decodeIfPresent(String.self, forKey: .content) {
            text = plain
        } else if let parts = try? container.decodeIfPresent([Part].self, forKey: .content) {
            text = parts.compactMap(\.text).joined()
        } else {
            text = nil
        }
        content = text?.isEmpty == false ? text : nil
        let calls = try? container.decodeIfPresent([Ignored].self, forKey: .toolCalls)
        hasToolCalls = !(calls ?? []).isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case role, content
        case displayKind = "display_kind"
        case toolCalls = "tool_calls"
    }

    private struct Part: Decodable {
        let text: String?
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            let type = try? container.decodeIfPresent(String.self, forKey: .type)
            text = type == "text" ? try? container.decodeIfPresent(String.self, forKey: .text) : nil
        }
        private enum Key: String, CodingKey { case type, text }
    }

    /// 形を問わず 1 要素として読み飛ばす。
    private struct Ignored: Decodable {
        init(from decoder: any Decoder) throws {}
    }
}

/// 1 本の event stream の `data:` 行を読む。ほかの run の event と、同じ seq の重なり（replay と live の境目）は捨てる。
/// 前の event が欠けたこと（replay.truncated、seq の飛び、0 から始まらない replay）は discontinuous で知らせる。
/// transport は 1 本の stream の行を順に渡すので、呼ばれるのは同時に 1 回だけ。
private final class HermesRunEventReader: @unchecked Sendable {
    private static let settlementEvents = Set(HermesRunStatus.terminal.map { "run.\($0.rawValue)" } + ["approval.request"])
    private static let segmentEvents: Set<String> = ["message.interim", "tool.started"]
    private struct Payload: Decodable {
        let event: String
        let run_id: String
        let delta: String?
        let seq: Int?
    }

    private let runID: String
    private let onProgress: @Sendable (HermesRunProgress) -> Void
    private var onFirstLine: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var lastSeq: Int?

    init(runID: String, onProgress: @escaping @Sendable (HermesRunProgress) -> Void, onFirstLine: (@Sendable () -> Void)?) {
        self.runID = runID
        self.onProgress = onProgress
        self.onFirstLine = onFirstLine
    }

    /// この run の終わりか承認の待ちなら true（読むのをやめる）。
    func read(_ line: String) -> Bool {
        // Count the opening SSE comment too. The transport delivers lines serially.
        if let onFirstLine {
            self.onFirstLine = nil
            onFirstLine()
        }
        guard line.hasPrefix("data:") else { return false }
        let data = Data(line.dropFirst(5).drop { $0 == " " }.utf8)
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data), payload.run_id == runID else { return false }
        enum Order { case repeated, next, afterGap }
        let order: Order = lock.withLock {
            guard let seq = payload.seq else { return .next }
            defer { lastSeq = max(seq, lastSeq ?? seq) }
            if let lastSeq { return seq <= lastSeq ? .repeated : (seq == lastSeq + 1 ? .next : .afterGap) }
            return seq == 0 ? .next : .afterGap
        }
        if order == .repeated { return false }
        if order == .afterGap || payload.event == "replay.truncated" { onProgress(.discontinuous) }
        if Self.settlementEvents.contains(payload.event) { return true }
        if payload.event == "message.delta", let delta = payload.delta, !delta.isEmpty {
            onProgress(.text(delta))
        } else if Self.segmentEvents.contains(payload.event) {
            onProgress(.segmentEnded)
        }
        return false
    }
}
