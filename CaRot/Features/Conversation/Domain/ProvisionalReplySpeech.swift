import Foundation

/// 確定前の本文（区切りごとの累積）から先に読んでよい文を取り出し、確定した本文と突き合わせる。
/// 文を出すのは、続きの文字が来たときか、文末で終わった完成した文のとき（引用・URL・コードの中は待つ）。すぐに出す。
/// 後から閉じ括弧などが続いたら次の文の頭に付く（確定した本文との比較では端の記号を無視するので、繰り返さない）。
/// 確定した本文は、今の区切りで出した文と先頭から位置で比べ、一致しなくなった文から後ろを出す（出した文は取り消さない）。
/// 比べるときに無視するのは、端の空白と、端の文末・閉じ括弧の記号だけ。文の中の句読点や空白は意味を変えうるので比べる。
struct ProvisionalReplySpeech {
    private var segment: Int?
    private var consumed = ""
    private var heard: [String] = []
    private var ordinal = 0

    /// まだ出していない完成した文を返す。
    /// 区切りが変わったか、前の版の続きでなければ、新しい系列として数え直す（前に出した文はもう比べない）。
    mutating func receive(segment: Int, text: String) -> [SpeechSentence] {
        var output: [SpeechSentence] = []
        if self.segment != segment || !text.hasPrefix(consumed) {
            self.segment = segment
            consumed = ""
            heard = []
        }
        var pending = String(text.dropFirst(consumed.count))
        while true {
            var parser = ReplySentenceBuffer()
            if let first = try? parser.receive(pending) {
                output.append(take(first))
                pending.removeFirst(first.count)
                continue
            }
            if parser.endsWithCompleteSentence { output.append(take(pending)) }
            return output
        }
    }

    /// 確定した本文のうち、まだ出していない文。
    mutating func reconcile(_ final: String, replacingDrafts: Bool = false) throws -> [SpeechSentence] {
        if replacingDrafts { heard.removeAll() }
        let sentences = try ReplySentenceBuffer.sentences(in: final)
        var matched = 0
        while matched < min(heard.count, sentences.count),
              Self.comparable(heard[matched]) == Self.comparable(sentences[matched]) {
            matched += 1
        }
        var output: [SpeechSentence] = []
        for sentence in sentences.dropFirst(matched) { output.append(take(sentence)) }
        return output
    }

    static func comparable(_ sentence: String) -> Substring {
        var text = Substring(sentence)
        while let first = text.first, first.isWhitespace || ReplySentenceBuffer.comparisonEdgeMarks.contains(first) { text.removeFirst() }
        while let last = text.last, last.isWhitespace || ReplySentenceBuffer.comparisonEdgeMarks.contains(last) { text.removeLast() }
        return text
    }

    private mutating func take(_ sentence: String) -> SpeechSentence {
        consumed += sentence
        heard.append(sentence)
        defer { ordinal += 1 }
        return SpeechSentence(ordinal: ordinal, original: sentence)
    }
}
