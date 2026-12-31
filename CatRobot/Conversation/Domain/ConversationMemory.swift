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
    func prepareMemory() async throws
    func memoryState() async -> ConversationMemoryState
    func memoryUpdates() async -> AsyncStream<ConversationMemoryState>
    func retryMemoryOperation() async throws
    func resolveInterruptedRun(_ id: UUID) async throws
}
