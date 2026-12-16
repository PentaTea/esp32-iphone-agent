import CoreGraphics
import CoreML
import Foundation
import ImageIO

/// One thing on a screenshot the fast loop can name by number: what Microsoft OmniParser's detector boxes (buttons,
/// icons, fields, chips, pictures; never blank space), with the text Apple Vision reads inside, or a line of text no
/// box holds.
struct ScreenElement: Sendable {
    let id: Int
    let text: String  // what is written in it, at most 14 characters; empty for an icon or a picture
    let box: CGRect   // screenshot pixels, origin top-left
    var center: CGPoint { CGPoint(x: box.midX, y: box.midY) }
}

/// A screen as a numbered list of its elements, for the fast loop: the model names an element's number and the tap
/// goes to that element's center. Why: on Meituan (2026-12-14) inkling-2-small read the screen right but put 7 taps
/// one row above the 草莓 chip it named and one on a product's title instead of its "+". Offline, on three of that
/// run's screens, it picked the right element 23 times of 24 given this list and a screenshot cut to 240-360 px
/// wide (the list carries the text, the picture only what icons look like), so a step sends far less than ~100 KB.
/// A screen as ScreenElements.read made it: its elements, and what they were made from (the detector's boxes,
/// Vision's lines, the pointer left out), which the run's trace keeps so a step can be replayed offline.
struct ScreenRead: Sendable {
    let elements: [ScreenElement]
    let note: String
    let boxes: [CGRect]
    let lines: [(text: String, box: [Int])]
    let pointer: CGPoint?

    /// As JSON for the trace (`frame`: the screenshot's size in pixels; `sent`: the size the model got it at).
    func json(frame: (Int, Int), sent: (Int, Int), early: Bool) -> Data? {
        let r = { (v: CGFloat) in (Double(v) * 10).rounded() / 10 }
        let rect = { (b: CGRect) -> [Double] in [r(b.minX), r(b.minY), r(b.maxX), r(b.maxY)] }
        let object: [String: Any] = [
            "frame": [frame.0, frame.1], "sent": [sent.0, sent.1], "read_while_settling": early, "note": note,
            "pointer": pointer.map { [Double($0.x), Double($0.y)] as Any } ?? NSNull(),
            "boxes": boxes.map(rect),
            "lines": lines.map { ["text": $0.text, "box": $0.box] as [String: Any] },
            "elements": elements.map { ["id": $0.id, "text": $0.text, "box": rect($0.box)] as [String: Any] }]
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

enum ScreenElements {
    /// The long side of the screenshot sent with the list (540x768 portrait, ~35 KB). At 384 px the model misread
    /// what was on screen: replaying 6 wrong steps of four runs (2026-12-14) 3 times each, it got 7 of 18 right at
    /// 384, 15 at 768 and 15 at 1024 (whether a keyboard was up, a field that already held text, a contact in the
    /// keyboard's candidate bar taken for a search result), for ~200 more input tokens a step.
    static let longSide = 768

    /// Whether screens can be read this way: the detector is bundled (scripts/fetch-detector.sh), the iPhone runs
    /// iOS 18 or later (two input sizes in one model), and it loaded. The load wants the app in front (warmUp).
    static func ready() async -> Bool {
        guard #available(iOS 18.0, *) else { return false }
        return await ElementDetector.shared() != nil
    }

    /// Start loading the detector now, while the app is in front: iOS hardly runs the load onto the Neural Engine
    /// in the background. After an install (2026-12-14) it took 190 s, started by a run with the app behind Meituan,
    /// and finished 7 s after the app came to the front.
    static func warmUp() { Task { _ = await ready() } }

    /// The elements of a screenshot, top to bottom and left to right. `pointer`: where the last action left the mouse
    /// pointer, as a fraction of the screen, if known: the detector boxes its dot like a button, so that box is left out.
    static func read(_ image: CGImage, pointer: CGPoint?) async -> ScreenRead? {
        guard #available(iOS 18.0, *), let detector = await ElementDetector.shared() else { return nil }
        let t0 = now()
        async let found = detector.boxes(image)
        async let ocr = UITreeOCR.lines(image, languages: UITreeOCR.chinese, whole: true)
        let (boxes, lines) = await (found, ocr)
        let elements = merge(boxes.rects, lines: lines, width: Double(image.width), height: Double(image.height), pointer: pointer)
        let note = String(format: "%d elements from %d boxes and %d text lines in %.0f ms (detector %.0f ms)",
                          elements.count, boxes.rects.count, lines.count, (now() - t0) * 1000, boxes.seconds * 1000)
        return ScreenRead(elements: elements, note: note, boxes: boxes.rects, lines: lines, pointer: pointer)
    }

    /// The detector's boxes and Vision's lines as one list. A box bigger than 15% of the screen is a whole card or
    /// panel whose parts are boxed too; each line goes to the smallest box holding its center, or stands alone; two
    /// boxes on one spot (the detector boxes some things twice) become one. The status area is left out (statusArea).
    static func merge(_ boxes: [CGRect], lines: [(text: String, box: [Int])], width w: Double, height h: Double,
                      pointer: CGPoint?) -> [ScreenElement] {
        let status = statusSeen.area(statusArea(lines, width: w, height: h), width: w, height: h) ?? .null
        var places: [(box: CGRect, lines: [(y: Int, x: Int, text: String)])] = []
        for r in boxes where r.width * r.height <= 0.15 * w * h && !status.contains(CGPoint(x: r.midX, y: r.midY)) {
            if let p = pointer, abs(r.midX - p.x * w) < 0.02 * w, abs(r.midY - p.y * h) < 0.02 * w, r.width < 0.045 * w { continue }
            places.append((r, []))
        }
        let boxed = places.count
        for line in lines where line.box.count == 4 {
            let b = line.box, c = CGPoint(x: Double(b[0] + b[2]) / 2, y: Double(b[1] + b[3]) / 2)
            if status.contains(c) { continue }
            let item = (y: b[1], x: b[0], text: line.text)
            if let i = places.indices.prefix(boxed).filter({ places[$0].box.contains(c) })
                .min(by: { places[$0].box.width * places[$0].box.height < places[$1].box.width * places[$1].box.height }) {
                places[i].lines.append(item)
            } else {
                places.append((CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1]), [item]))
            }
        }
        let row = 0.0137 * h  // 14 px on a 1024 px tall screen
        places.sort { (Int($0.box.midY / row), $0.box.midX) < (Int($1.box.midY / row), $1.box.midX) }
        var kept: [(box: CGRect, lines: [(y: Int, x: Int, text: String)])] = []
        for p in places {
            if let i = kept.firstIndex(where: { abs($0.box.midX - p.box.midX) < 0.011 * w && abs($0.box.midY - p.box.midY) < 0.011 * w }) {
                kept[i].lines += p.lines
            } else {
                kept.append(p)
            }
        }
        return kept.enumerated().map { i, p in
            let text = p.lines.sorted { ($0.y, $0.x) < ($1.y, $1.x) }.map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            return ScreenElement(id: i + 1, text: String(text.prefix(14)), box: p.box)
        }
    }

    /// Where the phone shows its clock, Wi-Fi, battery, the screen recording's dot and Live Activities, none of them
    /// ever part of a task, found by the clock: a time alone on a line in the top tenth of the screen. With the clock on
    /// the left (a status bar across the top) it is that whole row; with it on the right it runs from the clock to the
    /// right edge: on the foldable iPhone (iOS 27) the status sits in a capsule at the top right, beside the app's own
    /// buttons. Why: on 2026-12-14 the model tapped FastPhone's Live Activity there, taking it for Meituan's cart, and
    /// FastPhone came to the front; the dot beside it is the recording the agent sees the screen by.
    static func statusArea(_ lines: [(text: String, box: [Int])], width w: Double, height h: Double) -> CGRect? {
        for line in lines where line.box.count == 4 && Double(line.box[3]) < 0.1 * h && Double(line.box[3] - line.box[1]) < 0.05 * h {
            let text = line.text
            // the time and at most an icon or two read as text ("川断日23:25"), not an app's "3:00 PM 会议"
            guard let time = text.range(of: #"(?<![0-9])[0-9]{1,2}[:：][0-9]{2}(?![0-9])"#, options: .regularExpression),
                  text.count - text[time].count <= 4 else { continue }
            let b = line.box.map(Double.init)
            // where the time starts in the line, by its share of the characters (a line can hold an icon read as text)
            let start = b[0] + (b[2] - b[0]) * Double(text.distance(from: text.startIndex, to: time.lowerBound)) / Double(max(text.count, 1))
            let left = start + (b[2] - start) / 2 < w / 2 ? 0 : start
            return CGRect(x: left, y: 0, width: w - left, height: b[3])
        }
        return nil
    }

    /// The status area last found on a screen this size: it stays put, and the clock is not read on every screen
    /// (in four runs on 2026-12-14, on 13 screens of 51 it was missed or read as "2323").
    static let statusSeen = StatusSeen()
    final class StatusSeen: @unchecked Sendable {
        private let lock = NSLock()
        private var areas: [String: CGRect] = [:]
        func area(_ found: CGRect?, width: Double, height: Double) -> CGRect? {
            lock.lock(); defer { lock.unlock() }
            let size = "\(Int(width))x\(Int(height))"
            if let found { areas[size] = found }
            return areas[size]
        }
    }

    /// The list as the model gets it, one element a line: "29 时令章姬奶油草莓300g 177,254", or "35 icon 167,232"
    /// ("img" for a box over ~60x60 px on a 720 px wide screen), centers in the pixels of the screenshot sent with it.
    static func listing(_ elements: [ScreenElement], frame: CGSize, sent: CGSize) -> String {
        let sx = sent.width / frame.width, sy = sent.height / frame.height, big = 0.0049 * frame.width * frame.height
        return elements.map { e in
            let kind = e.text.isEmpty ? (e.box.width * e.box.height > big ? "img" : "icon") : e.text
            return "\(e.id) \(kind) \(Int((e.center.x * sx).rounded())),\(Int((e.center.y * sy).rounded()))"
        }.joined(separator: "\n")
    }

    /// The screenshot cut to `longSide` px on its long side, as a JPEG at quality 0.35, with its size.
    static func small(_ jpeg: Data, longSide: Int = ScreenElements.longSide) -> (jpeg: Data, width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: longSide] as CFDictionary)
        else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, thumb, [kCGImageDestinationLossyCompressionQuality: 0.35] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return (out as Data, thumb.width, thumb.height)
    }

    static func image(_ jpeg: Data) -> CGImage? {
        CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }
}

/// Reads the newest frame while an action's result settles, so that when the step looks, the read of the frame it
/// looks at (the detector and Vision, run together) is already under way. Only a read of that very frame is used.
/// A frame that a newer one replaced shows a screen that is gone: its read is cancelled (Vision stops: UITreeOCR.lines)
/// and the newer frame's starts at once. Why (2026-12-14, 4 runs, 51 screens): reads ran one after another, the
/// capture sends 4 frames a second while a result settles and a read took 0.26-1.28 s, so the frame the step looked
/// at was mostly not the one being read: 12 screens of 51 came from here; the other 39 were read again from the
/// start, beside a read nobody wanted (0.72 s a read, median; 0.55 s for the 12).
@MainActor final class ReadAhead {
    typealias Read = ScreenRead
    private var reading: (frame: Data, task: Task<Read?, Never>)?
    private var follower: Task<Void, Never>?
    /// The frames that came since `follow`, oldest first (the last `kept`): seconds after it, and the picture. For the
    /// log and the trace: when a result's screen stops changing is what the wait after an action has to be set by.
    private(set) var frames: [(at: Double, jpeg: Data)] = []
    static let kept = 8

    /// Read the frames `screen` shows from now on, not the one it shows now (the action's result is not on it yet).
    /// `pointer`: where the action left the mouse pointer (ScreenElements.read).
    func follow(_ screen: ScreenSource, pointer: CGPoint?) {
        stop()
        drop()
        frames = []
        let before = screen.frame, began = now()
        follower = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let jpeg = screen.frame, jpeg != before, jpeg != self.reading?.frame, let image = ScreenElements.image(jpeg) {
                    self.reading?.task.cancel()
                    self.reading = (jpeg, Task.detached(priority: .userInitiated) { await ScreenElements.read(image, pointer: pointer) })
                    self.frames = Array((self.frames + [(now() - began, jpeg)]).suffix(Self.kept))
                }
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
    }

    /// The read of `jpeg` if one was started for it, once it is done; nil if none was. Reading stops.
    func take(_ jpeg: Data) async -> Read? {
        stop()
        guard let r = reading, r.frame == jpeg else { drop(); return nil }
        reading = nil
        return await r.task.value
    }

    func stop() {
        follower?.cancel()
        follower = nil
    }

    /// Give up the read under way: its frame is not the one wanted.
    private func drop() {
        reading?.task.cancel()
        reading = nil
    }
}

/// Microsoft OmniParser v2's interactable-element detector (icon_detect_v3, YOLOv9-E, MIT), as the Core ML package
/// with 8-bit weights from 1of2/omniparser-v2-coreml-w8 (scripts/fetch-detector.sh). One class ("something you can
/// act on"); input a 1280x1280 letterbox, the screenshot in its top-left corner on gray 114; output, per grid cell of
/// strides 8, 16 and 32, a confidence logit and the box's left, top, right and bottom distances in strides. Its
/// boxes on three Meituan screens (2026-12-14, the original weights at 1280) held every history chip, "+", close
/// button and keyboard key; it also boxes the pointer's dot and whole cards (ScreenElements.merge drops those).
@available(iOS 18.0, *)
actor ElementDetector {
    /// The input size: detect_1280, not the 4x cheaper detect_640. This package's graph, run op by op in fp16 on
    /// four Meituan screens (2026-12-14), found 212 of the original's 217 boxes at 1280 (IoU 0.99; the 5 missing at
    /// confidence 0.05-0.06), and at 640 only 150, with 88 others, often a line of small text cut into pieces.
    static let side = 1280
    private let model: MLModel
    private let input: String, output: String

    private init(model: MLModel) {
        self.model = model
        input = model.modelDescription.inputDescriptionsByName.keys.contains("image") ? "image"
            : model.modelDescription.inputDescriptionsByName.keys.first ?? "image"
        output = model.modelDescription.outputDescriptionsByName.keys.contains("predictions") ? "predictions"
            : model.modelDescription.outputDescriptionsByName.keys.first ?? "predictions"
    }

    private static let loading = Task<ElementDetector?, Never> { await load() }
    static func shared() async -> ElementDetector? { await loading.value }

    /// The model Xcode compiled into the app, loaded for the Neural Engine, and run once on a blank picture: the
    /// first prediction after a load builds the Neural Engine's program and takes far longer than the rest.
    private static func load() async -> ElementDetector? {
        guard let compiled = Bundle.main.url(forResource: "OmniParserDetector", withExtension: "mlmodelc") else {
            DebugLog.write("elements: no detector in the app (run ios/scripts/fetch-detector.sh before building)")
            return nil
        }
        do {
            let t0 = now()
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            config.functionName = "detect_\(side)"
            let model = try await MLModel.load(contentsOf: compiled, configuration: config)
            let detector = ElementDetector(model: model)
            let t1 = now()
            let blank = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            if let blank { _ = await detector.boxes(blank) }
            DebugLog.write(String(format: "elements: detector loaded in %.1f s, first run %.1f s (%@ in, %@ out)",
                                  t1 - t0, now() - t1, detector.input, detector.output))
            return detector
        } catch {
            DebugLog.write("elements: the detector did not load: \(error.localizedDescription)")
            return nil
        }
    }

    /// The boxes in `image`'s pixels (confidence over 0.05, overlaps over 0.45 IoU merged, at most 300), and the
    /// seconds the detector took.
    func boxes(_ image: CGImage) -> (rects: [CGRect], seconds: Double) {
        let t0 = now()
        let S = Self.side, plane = S * S
        let scale = Double(S) / Double(max(image.width, image.height))
        // The letterbox as RGBX bytes: gray 114 everywhere, then the screenshot drawn into the top-left corner
        // (Core Graphics puts y = 0 at the bottom, and its buffer's first row at the top).
        var pixels = [UInt8](repeating: 114, count: plane * 4)
        pixels.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: S, height: S, bitsPerComponent: 8, bytesPerRow: S * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return }
            ctx.interpolationQuality = .medium
            let w = Double(image.width) * scale, h = Double(image.height) * scale
            ctx.draw(image, in: CGRect(x: 0, y: Double(S) - h, width: w, height: h))
        }
        guard let tensor = try? MLMultiArray(shape: [1, 3, NSNumber(value: S), NSNumber(value: S)], dataType: .float16)
        else { return ([], now() - t0) }
        let unit = (0..<256).map { Float16(Float($0) / 255) }
        tensor.withUnsafeMutableBytes { raw, strides in
            let dst = raw.bindMemory(to: Float16.self)
            let cs = strides[1], ys = strides[2], xs = strides[3]
            pixels.withUnsafeBufferPointer { src in
                for y in 0..<S {
                    for x in 0..<S {
                        let p = (y * S + x) * 4, o = y * ys + x * xs
                        dst[o] = unit[Int(src[p])]
                        dst[cs + o] = unit[Int(src[p + 1])]
                        dst[2 * cs + o] = unit[Int(src[p + 2])]
                    }
                }
            }
        }
        guard let out = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: [input: MLFeatureValue(multiArray: tensor)])),
              let pred = out.featureValue(for: output)?.multiArrayValue else { return ([], now() - t0) }
        var found: [(rect: CGRect, score: Float)] = []
        let shape = pred.shape.map(\.intValue)
        pred.withUnsafeBytes { raw in
            let st = pred.strides.map(\.intValue)
            let last = shape.last ?? 1
            // anchor i of channel c: [1, 5, N] or [1, 5, rows, columns] (the Neural Engine may pad rows)
            let at: (Int, Int) -> Int = shape.count == 4 ? { c, i in c * st[1] + (i / last) * st[2] + (i % last) * st[3] }
                                                          : { c, i in c * st[1] + i * st[2] }
            let value: (Int) -> Float = pred.dataType == .float16
                ? { Float(raw.load(fromByteOffset: $0 * 2, as: Float16.self)) }
                : { raw.load(fromByteOffset: $0 * 4, as: Float.self) }
            let floor = Float(log(0.05 / 0.95))  // logit of 0.05
            var i = 0
            for stride in [8, 16, 32] {
                let g = S / stride, s = Float(stride)
                for gy in 0..<g {
                    for gx in 0..<g {
                        defer { i += 1 }
                        let logit = value(at(0, i))
                        guard logit > floor else { continue }
                        let l = value(at(1, i)) * s, t = value(at(2, i)) * s, r = value(at(3, i)) * s, b = value(at(4, i)) * s
                        let cx = (Float(gx) + 0.5) * s, cy = (Float(gy) + 0.5) * s
                        let k = 1 / Float(scale)
                        found.append((CGRect(x: Double((cx - l) * k), y: Double((cy - t) * k),
                                             width: Double((l + r) * k), height: Double((t + b) * k)), 1 / (1 + exp(-logit))))
                    }
                }
            }
        }
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return (Self.suppress(found, limit: 300).map { $0.intersection(frame) }.filter { !$0.isNull && $0.width > 2 && $0.height > 2 },
                now() - t0)
    }

    /// Non-maximum suppression: best first, dropping a box that overlaps a kept one by more than 0.45 IoU.
    static func suppress(_ boxes: [(rect: CGRect, score: Float)], limit: Int) -> [CGRect] {
        var kept: [CGRect] = []
        for (r, _) in boxes.sorted(by: { $0.score > $1.score }).prefix(3000) {
            let overlaps = kept.contains { k in
                let i = k.intersection(r)
                guard !i.isNull else { return false }
                let inter = i.width * i.height
                return inter / (k.width * k.height + r.width * r.height - inter) > 0.45
            }
            if !overlaps { kept.append(r); if kept.count == limit { break } }
        }
        return kept
    }
}
