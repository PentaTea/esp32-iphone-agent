import CoreImage
import CoreMedia
import ImageIO
import UIKit
import UniformTypeIdentifiers
#if canImport(ScreenCaptureKit)
@preconcurrency import ScreenCaptureKit
#endif

struct ScreenCaptureError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The phone's own screen through ScreenCaptureKit (iOS 27+), for Screen Recording (CaptureBackend.onDevice). The
/// user starts each sharing session in the system picker; iOS shows its recording indicator while it runs and keeps
/// it going in the background only because Info.plist declares the `screen-capture` background mode. Holds only the
/// latest JPEG, like the AirPlay feed; never records a video. Started by await-ovo (PR #78).
@available(iOS 27.0, *)
@MainActor final class ScreenCaptureFeed: NSObject, ObservableObject, ScreenSource {
    @Published private(set) var frame: Data?
    private(set) var size = CGSize.zero
    private var choosing = false
    private var capturing = false
    private var note = ""
    private(set) var updated = 0.0
    private(set) var capturedAt = 0.0
    /// The board's link: the agent takes `live` as ready to act, and without the board nothing it does reaches the
    /// phone (with AirPlay, frames stop with the board; here they don't).
    private let controlLink: () -> Bool
    #if canImport(ScreenCaptureKit)
    private lazy var picker = SCContentSharingPicker.shared
    private var callbacks: CaptureCallbacks!
    private var stream: SCStream?
    private var output: CaptureOutput?
    private var generation: UUID?
    private var selection: CheckedContinuation<Void, Error>?
    private var registered = false
    #endif

    /// Built with an SDK that has ScreenCaptureKit for iOS (Xcode 27+); an older Xcode compiles the capture out.
    static var compiled: Bool {
        #if canImport(ScreenCaptureKit)
        true
        #else
        false
        #endif
    }

    static var isAvailable: Bool {
        #if canImport(ScreenCaptureKit)
        SCContentSharingPicker.shared.isAvailable
        #else
        false
        #endif
    }

    /// The picture ScreenCaptureKit is asked for: a square this many pixels on a side, so the screen fits it whole
    /// whatever its shape. The picker's display size is no guide to the screen's: a 2026 foldable (iPhone19,4, iOS
    /// 27.2.1, 2026-12-14) gave 1280x720 for its 0.70 portrait inner screen, which then filled the middle 40% of
    /// every frame. Each frame says where the screen is in it (`screenRect`), and only that part is kept. 1024: the
    /// screen comes out about 720x1024. Every agent step uploads it, and on that foldable's link to the model (0.3 s
    /// round trip) a 960x1366 picture (100-250 KB) took 1-4 s to send and answer while the model needed 0.2-0.3 s.
    static let captureSide = 1024

    /// Where the screen is in a `width` x `height` picture, in its pixels (top-left origin), from the frame's
    /// ContentRect, which ScreenCaptureKit gives in points of the picture: pixels / DisplayResolution (iPhone19,4:
    /// a 2434x1369 picture, ContentRect 245.16, 0, 321.02 x 456.33 at 3; the lit part of the frame, exactly). Rounded
    /// inwards, so no black edge is kept. Nil: the screen fills the picture, or the rect is unusable.
    nonisolated static func screenRect(content: CGRect, scale: Double, width: Int, height: Int) -> CGRect? {
        guard scale > 0, content.width > 0, content.height > 0, width > 0, height > 0 else { return nil }
        let x0 = max(0, (content.minX * scale - 0.01).rounded(.up)), y0 = max(0, (content.minY * scale - 0.01).rounded(.up))
        let x1 = min(Double(width), (content.maxX * scale + 0.01).rounded(.down))
        let y1 = min(Double(height), (content.maxY * scale + 0.01).rounded(.down))
        guard x1 - x0 >= 16, y1 - y0 >= 16 else { return nil }
        if x0 == 0, y0 == 0, x1 == Double(width), y1 == Double(height) { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// How to turn a frame so the screen is upright as the user sees it, from the orientation the frame carries
    /// (`SCStreamUpdateFrameVideoOrientation`, an EXIF value, among the sample buffer's own attachments). The
    /// picture holds the panel in its fixed direction, and that value says how the screen is turned in it: turning
    /// by its inverse makes it upright (iPhone19,4 inner screen, 2026-12-14: 3 held upright, 1 upside down, 6 and 8
    /// sideways; every turned picture was upright, and the absolute pointer's corners landed in their corners).
    nonisolated static func upright(_ stated: CGImagePropertyOrientation) -> CGImagePropertyOrientation {
        switch stated {
        case .right: return .left
        case .left: return .right
        default: return stated  // the others are their own inverse
        }
    }

    init(controlLink: @escaping () -> Bool = { true }) {
        self.controlLink = controlLink
        super.init()
        #if canImport(ScreenCaptureKit)
        callbacks = CaptureCallbacks(owner: self)
        #endif
    }
    // A quiet display need not produce new pixels. Session/status callbacks, rather
    // than the age of unchanged content, determine whether its latest image is usable.
    var live: Bool { capturing && frame != nil && controlLink() }
    var aspect: Double { size.height > 0 ? size.width / size.height : DeviceScreen.aspect }

    /// Ending sharing needs a new foreground authorization, rather than AirPlay recovery.
    func checkAvailability() throws {
        guard capturing else {
            throw ScreenCaptureError(message: note.isEmpty
                ? String(localized: "Screen sharing stopped. Start the task again to allow sharing.") : note)
        }
    }

    /// The capture sends a frame only when the screen changes, so a frame from after the gesture is its result; a
    /// gesture that changed nothing still moved the pointer, which brings one within the timeout.
    func afterAction(since: Double, ignoring spots: [CGPoint], busy: [CGRect]) async {
        await settled(ignoring: spots, busy: busy)
        _ = await fresh(since: since, timeout: 1)
    }

    /// The picker is always presented in front; a cancelled request cannot start a late stream.
    func start() async throws {
        #if canImport(ScreenCaptureKit)
        guard Self.isAvailable else {
            throw ScreenCaptureError(message: String(localized: "Screen recording is unavailable on this device. Use AirPlay instead."))
        }
        if capturing { return }
        guard !choosing, stream == nil else { throw ScreenCaptureError(message: String(localized: "Screen sharing is already starting.")) }
        // Coming to the front (a Shortcut or the harness opening the app) passes through inactive for a moment: wait
        // for it rather than refuse (2026-12-02: a run sent then was refused and never started). Background still is.
        let entered = now()
        while UIApplication.shared.applicationState == .inactive, now() - entered < 1.5 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard UIApplication.shared.applicationState == .active else {
            throw ScreenCaptureError(message: String(localized: "Open the app to allow screen sharing."))
        }
        try Task.checkCancellation()
        let id = UUID()
        generation = id; note = ""; frame = nil; updated = 0; capturedAt = 0
        let began = now()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    selection = continuation
                    var config = SCContentSharingPickerConfiguration()
                    config.showsMicrophoneControl = false
                    picker.defaultConfiguration = config
                    picker.add(callbacks); registered = true
                    choosing = true; picker.isActive = true
                    DebugLog.write("capture: presenting full-display picker")
                    // The whole display: the agent works in other apps, so this app's own windows are no use.
                    picker.present(using: .display)
                }
            } onCancel: { Task { @MainActor [weak self] in if self?.generation == id { await self?.stop() } } }
            try Task.checkCancellation()
            _ = try await image(timeout: 5)
            choosing = false
            DebugLog.write(String(format: "capture: authorized and ready in %.3f s", now() - began))
            try await backInFront()
        } catch {
            if generation == id {
                await stop()
                if !(error is CancellationError) { note = error.localizedDescription }
            }
            throw error
        }
        #else
        note = String(localized: "Screen capture requires a physical iPhone.")
        throw ScreenCaptureError(message: note)
        #endif
    }

    /// Frames start once the user taps Share, but iOS 27 keeps the sharing sheet over the app until a tap elsewhere
    /// (or a gesture) closes it; a Home swipe sent then only closes the sheet (2026-12-02, iPhone 15). Give the sheet a
    /// moment to close on its own; if it is still up, the start's departure swipes once more (AppModel.leaveApp).
    private func backInFront(most: Double = 2) async throws {
        let began = now()
        guard UIApplication.shared.applicationState != .active else { return }
        while UIApplication.shared.applicationState != .active, now() - began < most {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        DebugLog.write(String(format: "capture: the sharing sheet %@ after %.2f s",
                              UIApplication.shared.applicationState == .active ? "closed" : "is still up", now() - began))
    }

    #if canImport(ScreenCaptureKit)
    fileprivate func selected(_ filter: SCContentFilter) async {
        guard choosing, stream == nil, let id = generation else { return }
        let receiver = CaptureOutput(publish: { [weak self] image in
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.frame = image.jpeg; self.size = image.size
                self.updated = now(); self.capturedAt = image.capturedAt
            }
        }, unavailable: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.invalidateFrame()
            }
        })
        guard filter.style == .display else {
            await failed(ScreenCaptureError(message: String(localized: "Share the entire screen, not only this app. Start the task again.")))
            return
        }
        let content = filter.contentRect.size
        guard content.width > 0, content.height > 0 else {
            await failed(ScreenCaptureError(message: String(localized: "No screen image arrived. Stop sharing and try again.")))
            return
        }
        let side = Self.captureSide
        DebugLog.write(String(format: "capture: picker display %.0fx%.0f; asking for a %dx%d picture, cut to the screen in each frame",
                              content.width, content.height, side, side))
        let config = SCStreamConfiguration()
        config.width = side
        config.height = side
        config.capturesAudio = false
        let next = SCStream(filter: filter, configuration: config, delegate: callbacks)
        output = receiver; stream = next
        do {
            try next.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: receiver.queue)
            try await next.startCapture()
            guard generation == id else { try? await next.stopCapture(); return }
            capturing = true
            let continuation = selection; selection = nil
            continuation?.resume()
            DebugLog.write("capture: stream started")
        } catch { await failed(error, stream: next) }
    }

    fileprivate func cancelledSelection() async {
        // Cancelling a picker update must not revoke a stream that was already authorized.
        guard choosing, stream == nil else { return }
        await failed(ScreenCaptureError(message: String(localized: "Screen sharing was cancelled. Start again and allow sharing, or choose AirPlay in Settings.")))
    }

    #endif

    func stop() async {
        choosing = false; capturing = false
        #if canImport(ScreenCaptureKit)
        generation = nil
        output?.disable(); output = nil
        let previous = stream; stream = nil
        let continuation = selection; selection = nil
        continuation?.resume(throwing: CancellationError())
        if registered { picker.isActive = false; picker.remove(callbacks); registered = false }
        #endif
        // A stopped session must never supply a cached screenshot to a later run.
        invalidateFrame()
        #if canImport(ScreenCaptureKit)
        try? await previous?.stopCapture()
        #endif
    }

    #if canImport(ScreenCaptureKit)
    fileprivate func failed(_ error: Error, stream stopped: SCStream? = nil) async {
        if let stopped, stream !== stopped { return }
        let message = Self.message(error)
        let continuation = selection; selection = nil
        continuation?.resume(throwing: error is ScreenCaptureError ? error : ScreenCaptureError(message: message))
        await stop()
        note = message
        let ns = error as NSError
        DebugLog.write("capture: stopped (\(ns.domain) \(ns.code)): \(ns.localizedDescription)")
    }

    /// What the user reads when sharing ends by itself or does not start, with what to do next.
    static func message(_ error: Error) -> String {
        if let error = error as? ScreenCaptureError { return error.message }
        guard let error = error as? SCStreamError else { return error.localizedDescription }
        switch error.code {
        case .userDeclined:
            return String(localized: "Screen sharing was not allowed. Start the task again and allow it, or choose AirPlay in Settings.")
        case .userStopped:
            return String(localized: "Screen sharing stopped. Start the task again to allow sharing.")
        case .missingBackgroundMode:
            // A build without the `screen-capture` background mode; CaptureBackend.Support hides the choice there.
            return String(localized: "This build can't share the screen in the background. Choose AirPlay in Settings.")
        default:
            return error.localizedDescription
        }
    }

    #endif

    /// Settings › Screen geometry check (GeometryCheckView): save whole pictures to `folder`, each time their shape
    /// changes and when asked (`saveGeometry`); nil stops.
    func recordGeometry(_ folder: URL?) {
        #if canImport(ScreenCaptureKit)
        output?.recordGeometry(folder)
        #endif
    }

    func saveGeometry(_ label: String) {
        #if canImport(ScreenCaptureKit)
        output?.saveLatest(label)
        #endif
    }

    func invalidateFrame() {
        frame = nil; size = .zero; updated = 0; capturedAt = 0
    }

    func image(timeout: Double) async throws -> Data {
        let deadline = now() + timeout
        while true {
            try Task.checkCancellation()
            try checkAvailability()
            if let frame { return frame }
            guard now() < deadline else {
                throw ScreenCaptureError(message: String(localized: "No screen image arrived. Stop sharing and try again."))
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

#if canImport(ScreenCaptureKit)
@available(iOS 27.0, *)
private final class CaptureCallbacks: NSObject, SCContentSharingPickerObserver, SCStreamDelegate, @unchecked Sendable {
    weak var owner: ScreenCaptureFeed?
    init(owner: ScreenCaptureFeed) { self.owner = owner }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor [weak self] in await self?.owner?.selected(filter) }
    }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor [weak self] in await self?.owner?.cancelledSelection() }
    }
    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak self] in await self?.owner?.failed(error) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in await self?.owner?.failed(error, stream: stream) }
    }
}

/// Serialize conversion; retain the newest frame when JPEG output is rate-limited.
@available(iOS 27.0, *)
private final class CaptureOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    struct Image: Sendable { let jpeg: Data; let size: CGSize; let capturedAt: Double }
    /// A frame on its way to JPEG: its pixels, where the screen is in them (nil: all of them), how to turn that part
    /// upright (ScreenCaptureFeed.upright), and when it was shown.
    struct Frame { let pixels: CVImageBuffer; let screen: CGRect?; let turn: CGImagePropertyOrientation; let capturedAt: Double }
    static let quality = 0.5  // JPEG quality of the published picture (convert)
    static let contentRectKey = SCStreamFrameInfo(rawValue: "SCStreamUpdateFrameContentRect")
    static let resolutionKey = SCStreamFrameInfo(rawValue: "SCStreamUpdateFrameDisplayResolution")
    let queue = DispatchQueue(label: "screen.capture", qos: .userInitiated)
    private let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private let publish: @Sendable (Image) -> Void
    private let unavailable: @Sendable () -> Void
    private var lastScreen: CGRect?? = .none
    private var lastStated: CGImagePropertyOrientation?
    // Screen geometry check: whole pictures and everything attached to them (queue only).
    private var geometryFolder: URL?
    private var geometrySignature = ""
    private var geometrySaved = 0
    private var changedSaved = 0
    private var changedAt = -Double.infinity
    private var loggedNote = ""
    private var latest: (frame: Frame, note: String)?
    private var wasUnavailable = false
    private var enabled = true
    private lazy var throttle = FrameThrottle<Frame>(queue: queue, interval: 0.25) { [weak self] frame in
        self?.convert(frame)
    }
    init(publish: @escaping @Sendable (Image) -> Void, unavailable: @escaping @Sendable () -> Void) {
        self.publish = publish; self.unavailable = unavailable
    }
    func disable() { queue.sync { enabled = false; throttle.reset(); latest = nil } }
    func recordGeometry(_ folder: URL?) {
        queue.async { [self] in
            geometryFolder = folder; geometrySignature = ""; geometrySaved = 0; changedSaved = 0
            changedAt = -Double.infinity; loggedNote = ""
            if folder == nil { latest = nil }
        }
    }
    func saveLatest(_ label: String) {
        queue.async { [self] in if let latest { save(latest.frame, note: latest.note, label: label) } }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard enabled, type == .screen, sample.isValid else { return }
        let host = CMClockGetTime(CMClockGetHostTimeClock()).seconds, wall = now()
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, let status = info[.status] as? Int else { return }
        if [SCFrameStatus.blank, .suspended, .stopped].contains(where: { $0.rawValue == status }) {
            throttle.reset()
            if !wasUnavailable { unavailable() }
            wasUnavailable = true
            return
        }
        guard status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue else { return }
        wasUnavailable = false
        guard let raw = info[.displayTime] as? NSNumber, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let content = (info[Self.contentRectKey] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let scale = (info[Self.resolutionKey] as? NSNumber)?.doubleValue ?? 0
        let screen = content.flatMap { ScreenCaptureFeed.screenRect(content: $0, scale: scale, width: width, height: height) }
        if lastScreen != .some(screen) {
            lastScreen = .some(screen)
            DebugLog.write(screen.map { String(format: "capture: the screen is x %.0f-%.0f y %.0f-%.0f of the %dx%d picture",
                                                $0.minX, $0.maxX, $0.minY, $0.maxY, width, height) }
                           ?? "capture: the screen fills the \(width)x\(height) picture")
        }
        let stated = (CMGetAttachment(sample, key: "SCStreamUpdateFrameVideoOrientation" as CFString, attachmentModeOut: nil) as? NSNumber)
            .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
        if stated != lastStated {
            lastStated = stated
            DebugLog.write("capture: the screen's orientation in the picture is \(stated.rawValue): turning it by \(ScreenCaptureFeed.upright(stated).rawValue)")
        }
        // SDK declares displayTime as mach absolute time. Convert using CoreMedia's host clock,
        // then map into the wall clock used by HID actions. A missing/invalid clock never looks fresh.
        let displayed = CMClockMakeHostTimeFromSystemUnits(raw.uint64Value).seconds
        let valid = displayed.isFinite && displayed > 0 && displayed <= host + 0.05
        let frame = Frame(pixels: pixels, screen: screen, turn: ScreenCaptureFeed.upright(stated),
                          capturedAt: valid ? wall + min(0, displayed - host) : 0)
        if geometryFolder != nil { observe(sample, info: info, frame: frame) }
        if valid {
            FrameTimes.shared.add(frame.capturedAt)  // every change, not only the pictures the throttle lets through
            throttle.submit(frame)
        }
    }

    private func convert(_ frame: Frame) {
        autoreleasepool {
            let image = Self.picture(frame)
            guard let cg = context.createCGImage(image, from: image.extent) else { return }
            let bytes = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { return }
            // Every step uploads this picture to the model, and the phone's link to it can be slow: at 0.75 a busy
            // 960x1366 screen was ~300 KB (iPhone19,4, 2026-12-14), at least twice what reading and pointing need.
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: Self.quality] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return }
            publish(Image(jpeg: bytes as Data, size: CGSize(width: cg.width, height: cg.height),
                          capturedAt: frame.capturedAt))
        }
    }

    /// The screen's part of the frame (Core Image's origin is bottom-left), turned upright.
    static func picture(_ frame: Frame) -> CIImage {
        var image = CIImage(cvPixelBuffer: frame.pixels)
        if let r = frame.screen {
            image = image.cropped(to: CGRect(x: r.minX, y: image.extent.height - r.maxY, width: r.width, height: r.height))
        }
        if frame.turn != .up { image = image.oriented(frame.turn) }
        return image
    }

    // MARK: Screen geometry check

    /// Everything attached to a frame, without the values that change with every frame (times, dirty parts, ids):
    /// it changes only when the capture's geometry or metadata does. Saves a whole picture then, at most once a
    /// second and 60 times a check.
    private func observe(_ sample: CMSampleBuffer, info: [SCStreamFrameInfo: Any], frame: Frame) {
        let frameInfo = Dictionary(info.map { ($0.key.rawValue.replacingOccurrences(of: "SCStreamUpdateFrame", with: ""), $0.value) },
                                   uniquingKeysWith: { a, _ in a }) as NSDictionary
        var dicts: [(String, NSDictionary)] = [("frame", frameInfo)]
        if let d = CMCopyDictionaryOfAttachments(allocator: nil, target: sample, attachmentMode: kCMAttachmentMode_ShouldPropagate) {
            dicts.append(("sample", d as NSDictionary))
        }
        if let d = CMCopyDictionaryOfAttachments(allocator: nil, target: sample, attachmentMode: kCMAttachmentMode_ShouldNotPropagate) {
            dicts.append(("sample-local", d as NSDictionary))
        }
        if let d = CVBufferCopyAttachments(frame.pixels, .shouldPropagate) { dicts.append(("pixels", d as NSDictionary)) }
        if let d = CVBufferCopyAttachments(frame.pixels, .shouldNotPropagate) { dicts.append(("pixels-local", d as NSDictionary)) }
        if let f = CMSampleBufferGetFormatDescription(sample), let d = CMFormatDescriptionGetExtensions(f) {
            dicts.append(("format", d as NSDictionary))
        }
        let screen = frame.screen.map { String(format: "x %.0f-%.0f y %.0f-%.0f", $0.minX, $0.maxX, $0.minY, $0.maxY) } ?? "all"
        let note = "\(CVPixelBufferGetWidth(frame.pixels))x\(CVPixelBufferGetHeight(frame.pixels)) screen \(screen) "
            + dicts.map { "\($0.0)\(Self.flat($0.1, skipping: Self.varies))" }.joined(separator: " ")
        latest = (frame, note)
        let t = ProcessInfo.processInfo.systemUptime
        if note != geometrySignature, t - changedAt >= 1, changedSaved < 60 {
            geometrySignature = note; changedAt = t; changedSaved += 1
            save(frame, note: note, label: "changed")
        }
    }

    /// Keys whose values change with every frame.
    static func varies(_ key: String) -> Bool {
        ["Time", "Latency", "Dirty", "ID", "Seed"].contains { key.contains($0) }
    }

    /// A stable one-line form of attachment values: keys sorted, numbers to 2 places, objects by their type.
    static func flat(_ value: Any, skipping skip: (String) -> Bool) -> String {
        switch value {
        case let d as NSDictionary:
            let pairs = d.compactMap { pair -> String? in
                let key = "\(pair.key)"
                return skip(key) ? nil : "\(key)=\(flat(pair.value, skipping: skip))"
            }
            return "{" + pairs.sorted().joined(separator: " ") + "}"
        case let a as NSArray:
            return "[" + a.map { flat($0, skipping: skip) }.joined(separator: ",") + "]"
        case let s as String:
            return s.count > 60 ? String(s.prefix(60)) + "…" : s
        case let n as NSNumber:
            let x = n.doubleValue
            return x == x.rounded() && abs(x) < 1e15 ? String(Int64(x)) : String(format: "%.2f", x)
        case let d as Data:
            return "<\(d.count) bytes>"
        default:
            return "<\(Swift.type(of: value))>"
        }
    }

    /// Where anything not black is, on a 100 x 100 grid of spots: "lit x 0.30-0.70 y 0.00-1.00".
    static func litBox(_ pixels: CVPixelBuffer) -> String {
        let n = 100
        return reading(pixels) { lit -> String in
            var (x0, x1, y0, y1) = (n, -1, n, -1)
            for j in 0..<n {
                for i in 0..<n where lit((Double(i) + 0.5) / Double(n), (Double(j) + 0.5) / Double(n)) {
                    x0 = min(x0, i); x1 = max(x1, i); y0 = min(y0, j); y1 = max(y1, j)
                }
            }
            guard x1 >= 0 else { return "all black" }
            return String(format: "lit x %.2f-%.2f y %.2f-%.2f", Double(x0) / Double(n), Double(x1 + 1) / Double(n),
                          Double(y0) / Double(n), Double(y1 + 1) / Double(n))
        } ?? "unreadable"
    }

    /// `body` gets a test for "the pixel at these fractions (top-left origin) is not black" while the picture can be read.
    private static func reading<T>(_ pixels: CVPixelBuffer, _ body: ((Double, Double) -> Bool) -> T) -> T? {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let planar = CVPixelBufferIsPlanar(pixels)  // YCbCr: plane 0 is luma, black near 16; else BGRA
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(pixels, 0) : CVPixelBufferGetBaseAddress(pixels) else { return nil }
        let w = planar ? CVPixelBufferGetWidthOfPlane(pixels, 0) : CVPixelBufferGetWidth(pixels)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pixels, 0) : CVPixelBufferGetHeight(pixels)
        let row = planar ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) : CVPixelBufferGetBytesPerRow(pixels)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        return body { fx, fy in
            let x = min(w - 1, max(0, Int(fx * Double(w)))), y = min(h - 1, max(0, Int(fy * Double(h))))
            if planar { return bytes[y * row + x] > 24 }
            let o = y * row + x * 4
            return bytes[o] > 12 || bytes[o + 1] > 12 || bytes[o + 2] > 12
        }
    }

    /// The whole picture and, except for "changed", what the agent sees of it ("-screen": the screen's part, turned
    /// upright), at most 1200 pixels on the long side; a log line with what was attached when it changed.
    private func save(_ frame: Frame, note: String, label: String) {
        guard let folder = geometryFolder, geometrySaved < 300 else { return }
        geometrySaved += 1
        let name = String(format: "%03d-%@", geometrySaved, label)
        write(CIImage(cvPixelBuffer: frame.pixels), to: folder.appendingPathComponent(name + ".jpg"))
        if label != "changed" {
            write(Self.picture(frame), to: folder.appendingPathComponent(name + "-screen.jpg"))
        }
        let shown = note == loggedNote ? "attachments as before" : note
        loggedNote = note
        DebugLog.write("geometry: \(name) \(Self.litBox(frame.pixels)), turned by \(frame.turn.rawValue) | \(shown)")
    }

    private func write(_ image: CIImage, to url: URL) {
        autoreleasepool {
            let scale = min(1, 1200 / max(image.extent.width, image.extent.height))
            let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let cg = context.createCGImage(small, from: small.extent),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
    }
}

#endif
