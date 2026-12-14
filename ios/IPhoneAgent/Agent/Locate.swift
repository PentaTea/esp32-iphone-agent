import Foundation
import ImageIO

/// Manina's Locate API (manina.ai/docs/api-locate): a screenshot and a plain description of one thing on it, in any
/// language, give its point. The fast loop uses it when Settings has a Manina key: the model names what to tap
/// ("green + of the ¥21 strawberry") instead of picking a number from the element list.
///
/// Why (2026-12-14, 44 targets hand-labeled on the foldable's recorded screens): 10 of the 44 were not in the
/// element list at all (text fields, small icons, popup buttons), and the model's own x, y for those missed about
/// half the time. On the 18 targets whose screens could be sent out, Locate hit 18, the list 15, the model's own
/// x, y 11; Locate answered in ~140 ms on the server. Manina reports 94.8% on ScreenSpot-v2 mobile for this model.
enum Locate {
    static let url = URL(string: "https://llm.manina.ai/v1/locate")!
    /// The server scales each upload to 540 px wide before it looks: sending that size saves upload time and nothing else.
    static let width = 540

    /// Where the target is, as a fraction of the screen; nil when Locate says it is not on screen.
    struct Hit: Equatable, Sendable {
        var point: CGPoint?
        var present: Double, confidence: Double, serverMS: Int

        var note: String {
            String(format: "p %.2f, conf %.2f, %d ms", present, confidence, serverMS)
        }
    }

    /// An answer the run can't go on from (a refused key, no balance, the service busy or down): the run stops with it
    /// (CLAUDE.md: never retried in a loop or reported as something else).
    struct ServiceError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The screen as Locate takes it: `width` px wide (or as it is, when narrower), JPEG at quality 0.35.
    static func picture(_ jpeg: Data, frame: (Int, Int)) -> (jpeg: Data, width: Int, height: Int)? {
        let (w, h) = frame
        guard w > 0, h > 0 else { return nil }
        if w <= width { return (jpeg, w, h) }
        return ScreenElements.small(jpeg, longSide: max(width, Int((Double(width) * Double(max(w, h)) / Double(w)).rounded())))
    }

    /// One locate call: `text` on `picture`. A target it says is not on screen is a Hit without a point.
    static func find(_ text: String, on picture: (jpeg: Data, width: Int, height: Int), key: String) async throws -> Hit {
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "image": "data:image/jpeg;base64," + picture.jpeg.base64EncodedString(), "text": text])
        let (data, response) = try await session.data(for: req, delegate: NetTimings(label: "locate"))
        return try hit(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0, width: picture.width, height: picture.height)
    }

    static var session: URLSession { NetPool.session(request: 10, resource: 15) }

    /// Open the connection before the first tap needs it.
    static func warm() { NetPool.warm(url, on: session) }

    /// The answer read: its point (pixels of the `width` x `height` picture sent) as a fraction of the screen.
    static func hit(_ data: Data, status: Int, width: Int, height: Int) throws -> Hit {
        guard status == 200 else {
            let body = String(data: data, encoding: .utf8).map { String($0.prefix(200)) } ?? ""
            switch status {
            case 401, 403: throw ServiceError(message: "Manina refused the key (\(status)): check the Manina key in Settings › Fast loop. \(body)")
            case 402: throw ServiceError(message: "The Manina key has no balance left (402): top it up at manina.ai, or clear the key to tap by the element list.")
            case 503: throw ServiceError(message: "Manina's Locate is busy (503): try the task again in a moment.")
            default: throw ServiceError(message: "Manina's Locate answered \(status): \(body)")
            }
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError(message: "Manina's Locate sent an answer that is not JSON")
        }
        let num = { (k: String) in (json[k] as? NSNumber)?.doubleValue }
        var hit = Hit(point: nil, present: num("present_prob") ?? 0, confidence: num("confidence") ?? 0,
                      serverMS: (json["latency_ms"] as? NSNumber)?.intValue ?? 0)
        if json["on_screen"] as? Bool ?? false, let p = json["point"] as? [String: Any],
           let x = (p["x"] as? NSNumber)?.doubleValue, let y = (p["y"] as? NSNumber)?.doubleValue, width > 0, height > 0 {
            hit.point = CGPoint(x: min(max(x / Double(width), 0), 1), y: min(max(y / Double(height), 0), 1))
        }
        return hit
    }

    /// The targets of one model call, looked up together as soon as the call arrives (one picture, calls in parallel),
    /// so a call with several taps waits for one round trip, not one per tap.
    @MainActor final class Finder {
        private let picture: (jpeg: Data, width: Int, height: Int), key: String
        private var tasks: [String: Task<Hit, Error>] = [:]

        init(picture: (jpeg: Data, width: Int, height: Int), key: String) {
            self.picture = picture
            self.key = key
        }

        func start(_ texts: [String]) {
            for text in texts where !text.isEmpty && tasks[text] == nil {
                let picture = picture, key = key
                tasks[text] = Task.detached { try await Locate.find(text, on: picture, key: key) }
            }
        }

        func find(_ text: String) async throws -> Hit {
            start([text])
            return try await tasks[text]!.value
        }
    }
}
