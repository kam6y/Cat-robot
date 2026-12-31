import XCTest
@testable import CatRobot

/// 一文字ずつ届く本文を先に読み、確定した本文で残りを読む。つなげると元の本文に戻る。
final class ProvisionalReplySpeechTests: XCTestCase {
    func testSnapshotsPreserveEveryCharacterAcrossMultipleSentences() throws {
        for text in ["一文目。二文目。終わり", "「はい。」（次です！）最後。", "3.14とU.S.A.です。次。", "https://a.test/?q=a! 次。終わり", "```\niPhone。Bluetooth。\n```です。次。", "前。`閉じない。次。", "👩🏽‍🚀です。猫。終わり"] {
            let output = try speakCharacterByCharacter(text)
            XCTAssertEqual(output.map(\.original).joined(), text)
            XCTAssertEqual(output.map(\.ordinal), Array(0..<output.count))
        }
    }
    func testMixedCaseURLRemainsProtectedAcrossSentenceSplits() throws {
        for scheme in ["HTTPS", "HtTp", "https"] {
            let original = "確認してね。\(scheme)://example.test/?q=iPhone&device=Bluetooth 次。最後。"
            let output = try speakCharacterByCharacter(original).map(\.original)
            XCTAssertEqual(output, ["確認してね。", "\(scheme)://example.test/?q=iPhone&device=Bluetooth 次。", "最後。"])
        }
    }
    func testProtectsCodeAndSpeaksOnlyTheUnheardRevision() throws {
        var speech = ProvisionalReplySpeech()
        XCTAssertEqual(speech.receive(segment: 0, text: "前。`iPhone。Bluetooth。`次。後").map(\.original), ["前。", "`iPhone。Bluetooth。`次。"])
        XCTAssertEqual(try speech.reconcile("前。`iPhone。Bluetooth。`次。別").map(\.original), ["別"])
        var unclosed = ProvisionalReplySpeech()
        XCTAssertTrue(unclosed.receive(segment: 0, text: "`iPhone。Bluetooth。次").isEmpty)
        var long = ProvisionalReplySpeech()
        XCTAssertThrowsError(try long.reconcile(String(repeating: "猫", count: 2001))) {
            XCTAssertEqual($0 as? ConversationServiceError, .inputTooLong)
        }
    }

    private func speakCharacterByCharacter(_ text: String) throws -> [SpeechSentence] {
        var speech = ProvisionalReplySpeech()
        var output: [SpeechSentence] = []
        for index in text.indices { output += speech.receive(segment: 0, text: String(text[...index])) }
        return try output + speech.reconcile(text)
    }
}
