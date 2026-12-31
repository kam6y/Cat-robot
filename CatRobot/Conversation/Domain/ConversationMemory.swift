import Foundation

enum ConversationMemoryError: Error, Equatable, Sendable {
    case unavailable
}

enum ConversationMemoryState: Equatable, Sendable {
    case unprepared, ready, restoreFailed
}

protocol ConversationMemoryManaging: Sendable {
    func prepareMemory() async throws
    func memoryState() async -> ConversationMemoryState
    func memoryUpdates() async -> AsyncStream<ConversationMemoryState>
    func retryMemoryOperation() async throws
}
