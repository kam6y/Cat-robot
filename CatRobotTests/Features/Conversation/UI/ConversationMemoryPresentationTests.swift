import XCTest
@testable import CatRobot

final class ConversationMemoryPresentationTests: XCTestCase {
    func testPreparingAndReadyAllowConversationWithoutWarnings() {
        for state in [ConversationMemoryState.unprepared, .ready] {
            let presentation = ConversationMemoryPresentation(state: state)
            XCTAssertFalse(presentation.blocksConversation)
            XCTAssertNil(presentation.message)
        }
    }

    /// Hermes に前の会話が無いときの出口は「新しい会話を始める」。新しい会話は削除や忘却を意味しない。
    func testRestoreFailureOffersANewConversationWithoutClaimingDeletion() {
        let failed = ConversationMemoryPresentation(state: .restoreFailed)
        XCTAssertTrue(failed.blocksConversation)
        let message = failed.message ?? ""
        XCTAssertTrue(message.contains("再試行"), message)
        XCTAssertTrue(message.contains("新しい会話"), message)
        XCTAssertFalse(message.contains("消") || message.contains("削除"), message)
    }

    func testWarningIsAnnouncedOnlyOnceNotForEveryCaption() {
        var old = ConversationViewState.idle
        old.phase = .paused
        var changed = old
        changed.memoryState = .restoreFailed
        XCTAssertNotNil(ConversationAnnouncementPolicy.announcement(from: old, to: changed))
        old = changed
        changed.caption = "次の文字"
        XCTAssertNil(ConversationAnnouncementPolicy.announcement(from: old, to: changed))
    }
}
