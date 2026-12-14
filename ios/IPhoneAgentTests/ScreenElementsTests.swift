import XCTest
@testable import IPhoneAgent

/// ScreenElements.merge and listing: the detector's boxes and Vision's lines as the numbered list the fast loop sends.
final class ScreenElementsTests: XCTestCase {
    // A 720x1024 screen like Meituan's search history (2026-12-14): the 搜索历史 heading, the 草莓 chip under it, a
    // trash icon, a whole card, the pointer's dot, and the chip boxed twice.
    let boxes = [CGRect(x: 84, y: 142, width: 60, height: 40),    // 草莓 chip
                 CGRect(x: 86, y: 144, width: 57, height: 37),    // the same chip again
                 CGRect(x: 678, y: 108, width: 24, height: 24),   // trash icon
                 CGRect(x: 104, y: 108, width: 18, height: 18),   // the pointer's dot
                 CGRect(x: 20, y: 460, width: 680, height: 560)]  // a whole card, over 15% of the screen
    let lines: [(text: String, box: [Int])] = [("搜索历史", [11, 111, 85, 131]), ("草莓", [86, 153, 129, 171])]

    func testMergeNumbersWhatCanBeTapped() {
        let els = ScreenElements.merge(boxes, lines: lines, width: 720, height: 1024, pointer: CGPoint(x: 113.0 / 720, y: 117.0 / 1024))
        XCTAssertEqual(els.map(\.text), ["搜索历史", "", "草莓"])  // heading (text alone), trash, chip; no dot, card or twin
        XCTAssertEqual(els.map(\.id), [1, 2, 3])
        XCTAssertEqual(els[2].center, CGPoint(x: 114, y: 162))
    }

    func testMergeKeepsTheDotWhenThePointerIsUnknown() {
        let els = ScreenElements.merge(boxes, lines: lines, width: 720, height: 1024, pointer: nil)
        XCTAssertEqual(els.count, 4)
    }

    func testListingUsesTheSentScreenshotsPixels() {
        let els = ScreenElements.merge(boxes, lines: lines, width: 720, height: 1024, pointer: CGPoint(x: 113.0 / 720, y: 117.0 / 1024))
        let list = ScreenElements.listing(els, frame: CGSize(width: 720, height: 1024), sent: CGSize(width: 270, height: 384))
        XCTAssertEqual(list, "1 搜索历史 18,45\n2 icon 259,45\n3 草莓 43,61")
    }

    /// The top of Meituan's search results on the foldable iPhone (2026-12-14, Fixtures/screen-top-fold-meituan.json):
    /// the back button and search field on the left, and in the same row on the right the status capsule: the clock,
    /// Wi-Fi, the recording's dot and FastPhone's Live Activity ("开始"), which the model once tapped as a cart.
    func testTheStatusCapsuleBesideTheAppsButtonsIsLeftOut() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/screen-top-fold-meituan.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let boxes = try XCTUnwrap(json["boxes"] as? [[NSNumber]]).map { b in
            CGRect(x: b[0].doubleValue, y: b[1].doubleValue, width: b[2].doubleValue - b[0].doubleValue, height: b[3].doubleValue - b[1].doubleValue)
        }
        let lines = try XCTUnwrap(json["lines"] as? [[String: Any]]).map {
            (text: $0["text"] as? String ?? "", box: ($0["box"] as? [NSNumber] ?? []).map(\.intValue))
        }
        XCTAssertEqual(ScreenElements.statusArea(lines, width: 720, height: 1024), CGRect(x: 485, y: 0, width: 235, height: 70))
        let els = ScreenElements.merge(boxes, lines: lines, width: 720, height: 1024, pointer: nil)
        XCTAssertEqual(els.map(\.text), ["", "", "＜Q草莓✕", "", "综合", "销量", "价格：", ""])
        XCTAssertFalse(els.contains { $0.center.x >= 485 && $0.center.y < 70 })
    }

    /// A status bar across the top (the clock on the left): the whole row goes, the navigation bar under it stays.
    func testAStatusBarAcrossTheTopIsLeftOut() {
        let boxes = [CGRect(x: 290, y: 22, width: 140, height: 44),   // the Dynamic Island
                     CGRect(x: 610, y: 32, width: 60, height: 26),    // battery
                     CGRect(x: 20, y: 120, width: 44, height: 44)]    // the app's back button
        let lines: [(text: String, box: [Int])] = [("9:41", [60, 32, 130, 62]), ("设置", [320, 126, 400, 158])]
        let els = ScreenElements.merge(boxes, lines: lines, width: 720, height: 1560, pointer: nil)
        XCTAssertEqual(els.map(\.text), ["", "设置"])
    }

    func testOnlyALoneTimeNearTheTopIsTheClock() {
        for (text, box) in [("¥19.90", [500, 30, 600, 60]), ("23:23", [485, 200, 534, 220]),
                            ("3:00 PM 会议", [300, 30, 500, 60]), ("2323", [485, 53, 534, 70])] {
            XCTAssertNil(ScreenElements.statusArea([(text: text, box: box)], width: 720, height: 1024), text)
        }
    }

    func testSuppressMergesOverlapsBestFirst() {
        guard #available(iOS 18.0, *) else { return }
        let kept = ElementDetector.suppress([(CGRect(x: 0, y: 0, width: 10, height: 10), 0.5),
                                             (CGRect(x: 1, y: 1, width: 10, height: 10), 0.9),
                                             (CGRect(x: 50, y: 50, width: 10, height: 10), 0.2)], limit: 300)
        XCTAssertEqual(kept, [CGRect(x: 1, y: 1, width: 10, height: 10), CGRect(x: 50, y: 50, width: 10, height: 10)])
    }
}
