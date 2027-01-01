import Foundation

/// Splits at most once. The emitted prefix is immutable; the remaining text may change.
struct ReplySentenceBuffer {
    private var sent: String?
    /// The latest snapshot ends with a complete sentence. A later snapshot may still append closing marks to it.
    private(set) var endsWithCompleteSentence = false
    private static let endings: Set<Character> = ["。", "！", "？", "!", "?"]
    private static let pairs: [Character: Character] = ["「": "」", "『": "』", "（": "）", "(": ")", "“": "”", "\"": "\""]
    // Matching ASCII closing quotes are consumed by the stack before a split
    // becomes ready. Once ready, an ASCII quote opens the following sentence.
    private static let closers = Set(pairs.values).subtracting(["\""])
    static let comparisonEdgeMarks = endings.union(pairs.values).union(["、", ",", "…"])

    mutating func receive(_ snapshot: String) throws -> String? {
        endsWithCompleteSentence = false
        if let sent {
            guard snapshot.hasPrefix(sent) else { throw ConversationServiceError.modelGenerationFailed }
            return nil
        }
        var stack: [Character] = []
        var candidate: String.Index?
        var ready: String.Index?
        var hasContent = false
        var escaped = false
        var isURL = false
        var codeDelimiter: Int?
        var codeRunEnd: String.Index?
        for index in snapshot.indices {
            let character = snapshot[index]
            let next = snapshot.index(after: index)
            let content = Self.isContent(character)
            if let boundary = ready {
                if content {
                    let prefix = String(snapshot[..<boundary])
                    sent = prefix
                    return prefix
                }
                // Only adjacent closing marks, terminators and whitespace belong
                // to the first sentence. An opening quote belongs to the next one.
                if candidate == index, character.isWhitespace || Self.endings.contains(character) || Self.closers.contains(character) {
                    ready = next
                    candidate = next
                } else { candidate = nil }
                continue
            }
            if let codeRunEnd, index < codeRunEnd { continue }
            if character == "`" {
                var end = index
                var length = 0
                while end < snapshot.endIndex, snapshot[end] == "`" {
                    length += 1; end = snapshot.index(after: end)
                }
                if codeDelimiter == length { codeDelimiter = nil }
                else if codeDelimiter == nil { codeDelimiter = length }
                codeRunEnd = end
                candidate = nil
                continue
            }
            if codeDelimiter != nil {
                if content { hasContent = true }
                continue
            }
            if character.isWhitespace { isURL = false }
            // A URL need not be separated from Japanese text by whitespace.
            // Conservatively protect through the next whitespace; delaying a
            // split is safer than speaking a query delimiter as a sentence end.
            if character == "h" || character == "H",
               snapshot[index...].prefix(8).lowercased().hasPrefix("https://") || snapshot[index...].prefix(7).lowercased().hasPrefix("http://") {
                isURL = true
            }
            if escaped {
                escaped = false
                if content { hasContent = true; candidate = nil }
                continue
            }
            if character == "\\" { escaped = true; continue }
            if stack.last == character {
                stack.removeLast()
                if candidate != nil {
                    candidate = next
                    if stack.isEmpty, hasContent { ready = next }
                }
            } else if let closing = Self.pairs[character] {
                stack.append(closing)
                candidate = nil
            } else if Self.endings.contains(character), !isURL {
                candidate = next
                if stack.isEmpty, hasContent { ready = next }
            } else if content {
                hasContent = true
                candidate = nil
            }
        }
        endsWithCompleteSentence = ready == snapshot.endIndex
        return nil
    }

    /// Splits a complete reply. The remaining text is its own sentence even without an ending mark.
    static func sentences(in text: String) throws -> [String] {
        guard text.count <= 2000 else { throw ConversationServiceError.inputTooLong }
        var output: [String] = []
        var pending = text
        while true {
            var parser = ReplySentenceBuffer()
            guard let first = try parser.receive(pending) else { break }
            output.append(first)
            pending.removeFirst(first.count)
        }
        if pending.contains(where: isContent) { output.append(pending) }
        return output
    }

    static func isContent(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character.unicodeScalars.contains {
            $0.properties.isEmojiPresentation
        }
    }
}
