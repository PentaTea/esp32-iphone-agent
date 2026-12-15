import XCTest
@testable import IPhoneAgent

/// How the fast loop tells the model what its last actions were to show and that they did nothing: each phone call's
/// expect, restated on the next screen's first line, and the stuck note when the screen reads as before them.
@MainActor final class FastCheckTests: XCTestCase {
    private func screen(_ texts: [String]) -> [ScreenElement] {
        texts.enumerated().map { ScreenElement(id: $0.offset + 1, text: $0.element, box: .zero) }
    }

    func testEveryPhoneCallSaysWhatItExpects() throws {
        for (numbered, located) in [(true, false), (true, true), (false, false)] {
            let phone = try XCTUnwrap(AgentLoop.fastTools(540, 768, numbered: numbered, located: located).first?["function"] as? [String: Any])
            let parameters = try XCTUnwrap(phone["parameters"] as? [String: Any])
            XCTAssertEqual(parameters["required"] as? [String], ["actions", "expect"])
            XCTAssertNotNil((parameters["properties"] as? [String: Any])?["expect"])
        }
        XCTAssertTrue(AgentLoop.fastSystem.contains("call done now"))
        XCTAssertTrue(AgentLoop.fastSystem.contains("do it once"), "an add or a send is checked, not repeated")
        XCTAssertFalse(AgentLoop.stuckNote.contains("did not work"), "a badge can be the whole result: the note states what the texts show")
    }

    func testTheStepLineCarriesTheExpectationAndTheStuckNote() {
        XCTAssertEqual(AgentLoop.stepLine(1, expected: "", stuck: false), "Step 1. Current screen:")
        XCTAssertEqual(AgentLoop.stepLine(2, expected: "the search page", stuck: false),
                       "Step 2. You expected: the search page\nCurrent screen:")
        XCTAssertEqual(AgentLoop.stepLine(3, expected: "", stuck: true), "Step 3.\n" + AgentLoop.stuckNote + "\nCurrent screen:")
    }

    func testScreenWordsLeaveOutKeysNumbersAndTheClock() {
        let words = AgentLoop.screenWords(screen(["搜索 历史", "Q", "w", "65%", "23:23", "12", "", "草莓", "Safari 北京"]))
        XCTAssertEqual(words, ["搜索历史", "草莓", "safari北京"])
    }

    func testAScreenThatReadsAsBeforeIsStuck() {
        let before = AgentLoop.screenWords(screen(["搜索历史", "西瓜", "草莓", "恰巴塔", "儿菜", "鸡胸肉", "限时尝鲜", "我常买", "智利车厘子4J 250g", "完成"]))
        let same = AgentLoop.screenWords(screen(["搜索历史", "西瓜", "草莓", "恰巴塔", "儿菜", "鸡胸肉", "限时尝鲜", "我常买", "智利车厘子4J 250g", "完成", "粘贴"]))
        let results = AgentLoop.screenWords(screen(["草莓", "综合", "销量", "价格", "章姬奶油草莓500g", "¥33.16", "加入购物车成功"]))
        XCTAssertTrue(AgentLoop.stuck(same, recent: [results, before][...]), "a paste menu over the same page is the same page")
        XCTAssertFalse(AgentLoop.stuck(results, recent: [before][...]))
        XCTAssertFalse(AgentLoop.stuck([], recent: [[]][...]), "a screen with no text (no detector) is never stuck")
    }
}
