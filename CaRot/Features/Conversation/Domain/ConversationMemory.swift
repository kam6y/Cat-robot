import Foundation

enum ConversationMemoryError: Error, Equatable, Sendable {
    case unavailable
}

enum ConversationMemoryState: Equatable, Sendable {
    case unprepared, ready, restoreFailed, refreshFailed
    case interrupted(resolutionID: UUID?)

    var blocksConversation: Bool {
        switch self {
        case .ready, .unprepared: false
        case .restoreFailed, .refreshFailed, .interrupted: true
        }
    }
}

protocol ConversationMemoryManaging: Sendable {
    /// 設定を閉じたとき、接続先が変わっていれば新しい会話を選ぶ。
    func selectChangedConnection() async -> Bool
    func prepareMemory() async throws
    func memoryState() async -> ConversationMemoryState
    func memoryUpdates() async -> AsyncStream<ConversationMemoryState>
    func retryMemoryOperation() async throws
    func resolveInterruptedRun(_ id: UUID) async throws
}
