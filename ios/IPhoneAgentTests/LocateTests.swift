import XCTest
import UIKit
@testable import IPhoneAgent

/// Locate (Manina's Locate API) as the fast loop uses it: the answer read into a point on the screen, the answers
/// that end a run, the picture's size, and the tools a run with a Manina key gives the model.
@MainActor final class LocateTests: XCTestCase {
    func testAnAnswerIsAPointOnTheScreen() throws {
        let ok = #"{"id":"loc_1","point":{"x":270,"y":384},"box":[250,370,290,400],"on_screen":true,"present_prob":0.97,"confidence":0.91,"image":{"width":540,"height":768},"latency_ms":141,"model":"manina-locate-1"}"#
        let hit = try Locate.hit(Data(ok.utf8), status: 200, width: 540, height: 768)
        XCTAssertEqual(hit.point, CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(hit.note, "p 0.97, conf 0.91, 141 ms")
        let off = #"{"point":{"x":10,"y":10},"on_screen":false,"present_prob":0.1,"confidence":0.2,"latency_ms":120}"#
        XCTAssertNil(try Locate.hit(Data(off.utf8), status: 200, width: 540, height: 768).point, "not on screen: nowhere to tap")
        let edge = #"{"point":{"x":600,"y":-5},"on_screen":true}"#
        XCTAssertEqual(try Locate.hit(Data(edge.utf8), status: 200, width: 540, height: 768).point, CGPoint(x: 1, y: 0))
    }

    func testARefusedKeyOrABusyServiceEndsTheRunWithWhy() {
        for (status, words) in [(401, "refused the key"), (402, "no balance"), (503, "busy"), (500, "answered 500")] {
            XCTAssertThrowsError(try Locate.hit(Data("{}".utf8), status: status, width: 540, height: 768)) {
                XCTAssertTrue($0 is Locate.ServiceError)
                XCTAssertTrue($0.localizedDescription.contains(words), "\(status): \($0.localizedDescription)")
            }
        }
        XCTAssertThrowsError(try Locate.hit(Data("not json".utf8), status: 200, width: 540, height: 768))
    }

    func testThePictureIs540Wide() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 720, height: 1024), format: {
            let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { _ in }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.5))
        let p = try XCTUnwrap(Locate.picture(jpeg, frame: (720, 1024)))
        XCTAssertEqual(p.width, 540)
        XCTAssertEqual(p.height, 768)
        XCTAssertEqual(Locate.picture(jpeg, frame: (500, 900))?.width, 500, "a narrower screen goes as it is")
    }

    func testWithAKeyTapsNameTheirTarget() throws {
        let tools = AgentLoop.fastTools(540, 768, numbered: true, located: true)
        let phone = try XCTUnwrap(tools.first?["function"] as? [String: Any])
        let params = try XCTUnwrap(phone["parameters"] as? [String: Any])
        let actions = try XCTUnwrap((params["properties"] as? [String: Any])?["actions"] as? [String: Any])
        let fields = try XCTUnwrap((actions["items"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertNotNil(fields["target"])
        XCTAssertNil(fields["box"], "no element numbers to pick from")
        XCTAssertTrue((phone["description"] as? String ?? "").contains("naming the target"))
        let text = (fields["text"] as? [String: Any])?["description"] as? String ?? ""
        XCTAssertTrue(text.contains("on-screen keyboard"), "the screen is still read, so type taps the keys")
        let listed = AgentLoop.fastTools(540, 768, numbered: true)
        let listedFields = (((listed.first?["function"] as? [String: Any])?["parameters"] as? [String: Any])?["properties"]
            as? [String: Any]).flatMap { ($0["actions"] as? [String: Any])?["items"] as? [String: Any] }?["properties"] as? [String: Any]
        XCTAssertNotNil(listedFields?["box"])
        XCTAssertNil(listedFields?["target"])
    }
}
