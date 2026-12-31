import Foundation

/// 1 ターンの中の 1 回の run（発話か、端末の結果を渡す続き）。届いたか分からない送信は同じ key と同じ body で送り直す。
struct HermesTurnLeg {
    let input: String
    let image: Data?
    let key: UUID
    let instructions: String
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
    func markTerminal(_ id: String) { lock.withLock { liveRuns.removeAll { $0 == id } } }
    /// まだ終端も stop も見ていない run を全部（それぞれ 1 回だけ）。
    func claimStops() -> [String] {
        lock.withLock {
            defer { liveRuns.removeAll() }
            return liveRuns
        }
    }
}
