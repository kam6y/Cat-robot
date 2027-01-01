import Foundation

/// 会話履歴の表示用の 1 行。
struct HermesTranscriptEntry: Equatable, Sendable {
    enum Speaker: Sendable { case user, cat }
    let speaker: Speaker
    let text: String
}

/// 会話メニューの「会話の履歴」が読む会話。正本は Hermes にあり、端末は表示のたびに読み、保存しない。
protocol ConversationTranscriptReading: Sendable {
    func transcript() async throws -> [HermesTranscriptEntry]
}

extension HermesConversationService: ConversationTranscriptReading {}

extension HermesSessionHistory {
    /// 最新100行を表示。境界をまたぐ写真のやり取りを判別するため、直前の20行も取得する。
    private static let transcriptRows = 100
    static let transcriptLimit = transcriptRows + 20

    func transcript(unadoptedPhotoIDs: Set<UUID>) -> [HermesTranscriptEntry] {
        let firstShown = max(0, messages.count - Self.transcriptRows)
        var decoder = TranscriptDecoder(unadoptedPhotoIDs: unadoptedPhotoIDs)
        var entries: [HermesTranscriptEntry] = []
        for (index, message) in messages.enumerated() {
            // 表示範囲より前の行も順番に読み、写真の状態を引き継ぐ。
            if let entry = decoder.read(message), index >= firstShown { entries.append(entry) }
        }
        return entries
    }
}

/// 制御の行は表示せず、利用者の発言と猫が実際に返した言葉だけを取り出す。
private struct TranscriptDecoder {
    private enum PhotoExchange { case unknown, ordinary, awaitingResult, awaitingAnswer, discardedAnswer }
    private var photo: PhotoExchange = .unknown
    private var unadoptedPhotoIDs: Set<UUID>

    init(unadoptedPhotoIDs: Set<UUID>) {
        self.unadoptedPhotoIDs = unadoptedPhotoIDs
    }

    mutating func read(_ message: HermesSessionMessage) -> HermesTranscriptEntry? {
        guard !message.hasToolCalls, message.displayKind != "hidden",
              let text = message.content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        switch message.role {
        case "user": return readUser(text)
        case "assistant": return readAssistant(text)
        default: return nil
        }
    }

    private mutating func readUser(_ text: String) -> HermesTranscriptEntry? {
        if let key = HermesDeviceResult.id(in: text) {
            if unadoptedPhotoIDs.remove(key) != nil {
                photo = .discardedAnswer
                return nil
            }
            if photo == .unknown || photo == .awaitingResult {
                photo = .awaitingAnswer
                return nil
            }
        }
        photo = .ordinary
        return .init(speaker: .user, text: text)
    }

    private mutating func readAssistant(_ text: String) -> HermesTranscriptEntry? {
        let previous = photo
        photo = .ordinary
        guard previous != .discardedAnswer else { return nil }
        do {
            guard let control = try HermesDeviceActions.parse(text) else { return .init(speaker: .cat, text: text) }
            guard previous != .awaitingAnswer else { return nil } // 写真の答えに含まれた制御は棄却した。
            if control.actions.look == true {
                photo = .awaitingResult
                return nil
            }
            // 直前が分からない先頭の制御は、写真の答えとして棄却したものかもしれない。
            guard previous != .unknown else { return nil }
            return .init(speaker: .cat, text: control.speech)
        } catch {
            return nil
        }
    }
}
