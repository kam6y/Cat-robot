struct ConversationMemoryPresentation {
    let state: ConversationMemoryState

    var blocksConversation: Bool {
        state.blocksConversation
    }

    var message: String? {
        switch state {
        case .unprepared, .ready: nil
        case .restoreFailed: "前の会話を読み込めませんでした。再試行するか、新しい会話を始めてください"
        case .refreshFailed: "最新の会話を確認できませんでした。再試行してください"
        case .interrupted: "前の返事が保留中です。再試行で状態を確認できます"
        }
    }
}
