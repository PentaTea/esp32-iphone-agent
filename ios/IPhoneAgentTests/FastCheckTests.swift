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

    /// One build, several brains: the endpoint picked in Settings › Model brings its token parameter and extra body
    /// into the fast loop's calls, and the extra body's "fast_loop" object stays here as the run's own switches.
    func testTheEndpointsTokenParameterAndExtraBodyGoIntoTheCall() throws {
        let plain = FastModel(baseURL: "https://api.cerebras.ai/v1", apiKey: "k", model: "inkling-2-small")
        var body = plain.body(messages: [], tools: [])
        XCTAssertEqual(body["max_tokens"] as? Int, 1024)
        XCTAssertEqual(body["reasoning_effort"] as? String, "low")
        XCTAssertEqual(body.count, 6, "as before: model, messages, tools, tool_choice, max_tokens, reasoning_effort")
        XCTAssertTrue(plain.film)

        let terra = FastModel(baseURL: "https://api.openai.com/v1", apiKey: "k", model: "gpt-6.1-terra", tokenParam: "max_completion_tokens",
                              extraBody: #"{"reasoning_effort": "none", "service_tier": "fast", "fast_loop": {"label": "terra"}}"#)
        body = terra.body(messages: [], tools: [])
        XCTAssertEqual(body["max_completion_tokens"] as? Int, 1024)
        XCTAssertNil(body["max_tokens"], "gpt-6.1-terra refuses max_tokens")
        XCTAssertEqual(body["reasoning_effort"] as? String, "none", "and function tools with any other effort")
        XCTAssertEqual(body["service_tier"] as? String, "fast")
        XCTAssertNil(body["fast_loop"], "the run's own switches are not sent")
        let setup = terra.setup(numbered: true, located: false)
        XCTAssertEqual(setup["label"]?.str, "terra")
        XCTAssertEqual(setup["host"]?.str, "api.openai.com")
        XCTAssertEqual(setup["taps"]?.str, "numbered")
        XCTAssertFalse(PyJSON.dumps(.obj(setup)).contains("\"k\""), "never the key")

        XCTAssertNil(FastModel(baseURL: "", apiKey: "", model: "", extraBody: #"{"reasoning_effort": null}"#)
            .body(messages: [], tools: [])["reasoning_effort"], "a null leaves the field out")
        let odd = FastModel(baseURL: "", apiKey: "", model: "", tokenParam: "auto", extraBody: "not json")
        XCTAssertEqual(odd.body(messages: [], tools: []).count, 6, "an extra body that is not JSON changes nothing")
        XCTAssertFalse(FastModel(baseURL: "", apiKey: "", model: "", extraBody: #"{"fast_loop": {"film": false}}"#).film)
    }

    func testTheServersLimitsAreReadFromItsHeaders() throws {
        let r = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(URL(string: "https://api.cerebras.ai")), statusCode: 200, httpVersion: nil,
                                              headerFields: ["x-ratelimit-remaining-tokens-minute": "147722", "Content-Type": "application/json",
                                                             "X-RateLimit-Remaining-Requests-Day": "1079999", "x-ratelimit-limit-tokens-minute": "150000"]))
        XCTAssertEqual(AgentLoop.limitsLeft(r), "requests-day 1079999, tokens-minute 147722")
        XCTAssertEqual(AgentLoop.limitsLeft(nil), "")
    }

    func testTheFilmKeepsWhatPassedBetweenTwoStepsButNotAStepsOwnPicture() {
        let a = FastFilm.files([.init(at: 100.25, jpeg: Data([1])), .init(at: 101.5, jpeg: Data([2]))], began: 100)
        XCTAssertEqual(a.files.map(\.name), ["film-000250.jpg", "film-001500.jpg"])
        XCTAssertEqual(a.at, .arr([.num(100.25), .num(101.5)]))
        FrameTimes.shared.add(5); FrameTimes.shared.add(7)
        XCTAssertEqual(FrameTimes.shared.since(6), [7])
    }
}
