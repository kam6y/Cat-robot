struct ConversationMemoryPresentation {
    let state: ConversationMemoryState

    var blocksConversation: Bool {
        state == .restoreFailed
    }

    var message: String? {
        guard blocksConversation else { return nil }
        return "前の会話を読み込めませんでした。再試行するか、新しい会話を始めてください"
    }
}
