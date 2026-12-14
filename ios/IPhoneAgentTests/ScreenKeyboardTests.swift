import XCTest
@testable import IPhoneAgent

/// ScreenKeyboard on two screens of a Duo run (2026-12-14), as ScreenElements reads them (the elements from the
/// keyboard's top down): Sogou's split keyboard, where G and V stand on both halves and 12 keys read no letter, and
/// the English keyboard, which Vision read as "9" for q and g and "0" for o, and whose K and L the detector did not
/// box. The expected centers are where the keys stand on those screenshots (720x1024).
final class ScreenKeyboardTests: XCTestCase {
    private func keys(_ name: String) throws -> [Character: CGPoint] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let elements = try XCTUnwrap(json["elements"] as? [[String: Any]]).map { e -> ScreenElement in
            let b = (e["box"] as? [NSNumber] ?? []).map(\.doubleValue)
            return ScreenElement(id: (e["id"] as? NSNumber)?.intValue ?? 0, text: e["text"] as? String ?? "",
                                 box: CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1]))
        }
        return ScreenKeyboard.keys(elements, width: 720, height: 1024)
    }

    private func assertNear(_ found: [Character: CGPoint], _ expected: [Character: (Double, Double)],
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(found.count, 26, "letters found: \(String(found.keys.sorted()))", file: file, line: line)
        for (c, (x, y)) in expected {
            guard let p = found[c] else { XCTFail("no key for \(c)", file: file, line: line); continue }
            XCTAssertLessThan(hypot(Double(p.x) - x, Double(p.y) - y), 8, "key \(c) at \(p)", file: file, line: line)
        }
    }

    func testTheSplitSogouKeyboardHasEveryLetterOnItsOwnHalf() throws {
        assertNear(try keys("keyboard-elements-sogou-split.json"),
                   ["q": (47, 736), "t": (253, 736), "y": (465, 736), "p": (671, 736), "g": (278, 796),
                    "v": (278, 856), "k": (595, 796), "l": (646, 796), "m": (595, 856)])
    }

    func testKeysTheDetectorMissedArePlacedFromTheLettersRead() throws {
        assertNear(try keys("keyboard-elements-english.json"),
                   ["q": (48, 712), "t": (325, 712), "y": (394, 712), "p": (670, 712), "g": (359, 781),
                    "v": (359, 850), "k": (568, 778), "l": (636, 781), "m": (567, 850)])
    }

    func testALoneLetterIsNoKeyboard() {
        let w = ScreenElement(id: 1, text: "W", box: CGRect(x: 397, y: 544, width: 66, height: 66))
        XCTAssertTrue(ScreenKeyboard.keys([w], width: 720, height: 1024).isEmpty)
    }

    func testChineseIsTypedAsItsPinyinAndTheRestIsLeftOut() {
        XCTAssertEqual(ScreenKeyboard.letters("caomei").letters, "caomei")
        XCTAssertEqual(ScreenKeyboard.letters("草莓").letters, "caomei")
        XCTAssertEqual(ScreenKeyboard.letters("西安").letters, "xian")
        let mixed = ScreenKeyboard.letters("iPhone 15")
        XCTAssertEqual(mixed.letters, "iphone")
        XCTAssertEqual(mixed.left, " 15")
    }
}
