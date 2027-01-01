import Foundation

/// 1 ターンの中の 1 回の run（発話か、端末の結果を渡す続き）。届いたか分からない送信は同じ key と同じ body で送り直す。
struct HermesTurnLeg {
    let input: String
    let image: Data?
    let key: UUID
    let instructions: String

    /// Hermes の API server は body を 10 MB までしか受けない。base64 で 4/3 倍になる分と本文の余裕を残す。
    private static let maximumImageBytes = 6_000_000

    static func followUp(with feedback: HermesDeviceFeedback, key: UUID) -> HermesTurnLeg {
        let oversized = (feedback.jpeg?.count ?? 0) > Self.maximumImageBytes
        let message = oversized ? "画像が大きすぎるため送れませんでした。" : (feedback.cameraMessage ?? "画像を取得できませんでした。")
        return HermesTurnLeg(input: HermesDeviceResult.text(id: key, cameraMessage: message),
                             image: oversized ? nil : feedback.jpeg, key: key, instructions: HermesConversationInstructions.continuation)
    }
}

struct HermesRecordSelection: Sendable {
    let record: HermesSessionRecord
    let epoch: UInt64
    let originEpoch: UInt64
    let tipRevision: UInt64
}

/// onTermination can run off the service actor. Its cancellation, live runs (each stop claimed once), watchers and refusal
/// are lock protected (no stream callback runs under the lock).
final class HermesReplyOperation: @unchecked Sendable {
    let isVoice = ReplyInputContext.isVoice
    /// ターンの起点。期限はここから数える。
    let start: Date
    let client: HermesRunClient
    let connection: HermesConnection
    let selection: HermesRecordSelection
    /// そのターンのモデルと effort（ターンの初めに固定）。
    let options: HermesRunOptions?
    private let lock = NSLock()
    private var cancelled = false
    /// 受け付けて、まだ終端も stop も見ていない run。写真の続きは前の run と重なることがある。
    private var liveRuns: [String] = []
    /// Accessed only on the conversation-service actor. A photo's idempotency key also identifies its history row.
    var speculativePhotoID: UUID?
    private var eventWatchers: [UUID: Task<Void, Never>] = [:]
    private var refused = false
    /// 首・表情と撮影は並んで動くことがある。
    private var deviceTasks: [UUID: Task<HermesDeviceFeedback, Error>] = [:]
    init(start: Date, client: HermesRunClient, connection: HermesConnection, selection: HermesRecordSelection,
         options: HermesRunOptions? = nil) {
        self.start = start
        self.client = client
        self.connection = connection
        self.selection = selection
        self.options = options
    }
    var sessionID: String { selection.record.sessionID }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() {
        let (devices, watchers) = lock.withLock {
            cancelled = true
            return (Array(deviceTasks.values), Array(eventWatchers.values))
        }
        for device in devices { device.cancel() }
        for watcher in watchers { watcher.cancel() }
    }

    /// run ごとの event stream の watcher。取り消し済みなら、登録したときに止める。
    func addEventWatcher(_ watcher: Task<Void, Never>) -> UUID {
        let token = UUID()
        let alreadyCancelled = lock.withLock {
            eventWatchers[token] = watcher
            return cancelled
        }
        if alreadyCancelled { watcher.cancel() }
        return token
    }

    func removeEventWatcher(_ token: UUID) { lock.withLock { eventWatchers[token] = nil } }

    // 手動の接続確認で次の会話を再開しても、401 を受けたこのターンは終了し、もう要求を送らない（遅れて届く受領の stop も）。
    func markRefused() { lock.withLock { refused = true } }
    func checkRefusal() throws {
        if lock.withLock({ refused }) { throw ConversationServiceError.modelUnavailable(.hermesUnauthorized) }
    }

    /// 中断をカメラにも届ける。HTTP の送信中は、遅れて返る run ID を受け取って停止できるようにしておく。
    func performDevice(_ action: @escaping @Sendable () async throws -> HermesDeviceFeedback) async throws -> HermesDeviceFeedback {
        let token = UUID()
        let task = try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            let task = Task {
                try Task.checkCancellation()
                return try await action()
            }
            deviceTasks[token] = task
            return task
        }
        defer { lock.withLock { deviceTasks[token] = nil } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// 同じターンの続きの run も受け付ける。前の run がまだ終わっていなくても、どちらも stop の対象に残す。
    func accept(_ id: String) { lock.withLock { if !liveRuns.contains(id) { liveRuns.append(id) } } }
    func stopTracking(_ id: String) { lock.withLock { liveRuns.removeAll { $0 == id } } }
    /// まだ終端も stop も見ていない run を全部（それぞれ 1 回だけ）。
    func claimStops() -> [String] {
        lock.withLock {
            defer { liveRuns.removeAll() }
            return liveRuns
        }
    }
}

/// 受け付けたターン（`beginTurn`）。operation は active に置いてある。
struct HermesTurnStart {
    let prompt: String
    let operation: HermesReplyOperation
}

/// 確定した返事。adoptsEarlyPhoto は、早く送った写真の答えを使ったこと。replacesDrafts は、途中まで出した本文を置き換えること。
struct HermesConfirmedReply {
    let text: String
    var adoptsEarlyPhoto = false
    var replacesDrafts = false

    /// 音量を変えたと確認できるまでは、成功を前提にした返事を読まない。
    static func speechAfterVolume(_ speech: String, request: VolumeRequest?, result: VolumeResult?,
                                  isVoice: Bool, allowed: Bool) -> String {
        guard let request else { return speech }
        guard isVoice else { return "音量を変えるときは、声で頼んでね。" }
        guard request != .invalid else { return "音量をどう変えるか、もう一度教えてくれる？" }
        guard allowed else { return "音量はそのままだよ。もう一度頼んでくれる？" }
        switch result {
        case .changed: return speech
        case .atLimit: return "もうこれ以上は変えられない音量だよ。"
        case .alreadyNear: return "もうそのくらいの音量だよ。"
        case .unavailable: return "音量リモコンがまだ使えないみたい。"
        case .unconfirmed, nil: return "音量が変わったか確認できなかったよ。"
        }
    }

    var speechPrefix: String {
        guard text.count > 2_000 else { return text }
        let prefix = String(text.prefix(2_000))
        guard let end = prefix.lastIndex(where: { "。！？!?\n".contains($0) }) else { return prefix }
        return String(prefix[...end])
    }
}

/// 1 ターンの返事の出口。provisional は確定前の本文（区切りの番号と累積。nil なら出さない）、confirmed は確定した返事。
struct HermesReplySink: Sendable {
    let provisional: (@Sendable (Int, String) -> Void)?
    let confirmed: @Sendable (String, Bool) -> Void
    let finish: @Sendable (Error?) -> Void
}

/// 別の Task で送る要求について、送り出すのと取り消されるののどちらが先かを 1 回だけ決める。
final class HermesSendGate: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: Bool?

    /// 送り出してよければ true（もう取り消されない）。
    func commit() -> Bool {
        lock.withLock {
            if sent == nil { sent = true }
            return sent == true
        }
    }

    /// まだ送り出していなければ、もう送らない。
    func close() { lock.withLock { if sent == nil { sent = false } } }
}
