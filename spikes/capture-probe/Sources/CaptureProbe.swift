// Capture probe: can this phone record its own screen with ScreenCaptureKit (iOS 27) while another app is in
// front, and how fresh are the frames? The answers decide whether an agent app can see the screen without AirPlay.
//
// Start → pick the whole screen in the system picker → use other apps for a while → come back. The report shows
// frames received while in the background, the longest gap, whether the app itself was suspended (a 1 s heartbeat
// stops), the delay from a frame being shown to it arriving here, and what one JPEG costs. The last frame seen
// before coming back is shown too: it should be the other app's screen.
// Picker and stream calls follow ios/IPhoneAgent/Video/ScreenCaptureFeed.swift, which works on device.

import CoreBluetooth
import CoreImage
import CoreMedia
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

func now() -> Double { Date().timeIntervalSince1970 }

@main
struct CaptureProbeApp: App {
    @StateObject private var probe = Probe()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            ProbeView(probe: probe).onChange(of: phase) { _, p in probe.phaseChanged(p) }
        }
    }
}

struct ProbeView: View {
    @ObservedObject var probe: Probe
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button(probe.capturing ? "Stop" : "Start") { Task { await probe.toggle() } }
                        .buttonStyle(.borderedProminent)
                    Button("Report") { probe.report() }.buttonStyle(.bordered)
                    Button("JPEG test") { probe.jpegTest() }.buttonStyle(.bordered)
                    Button(probe.board.connected ? "Board ✓" : "Board") { probe.board.connect() }.buttonStyle(.bordered)
                }
                Text(probe.status).font(.footnote.monospaced())
                ForEach(Array(probe.lines.enumerated()), id: \.offset) { _, l in
                    Text(l).font(.caption.monospaced()).textSelection(.enabled)
                }
                if let img = probe.lastFrame {
                    Text("Last frame before coming back:").font(.caption)
                    Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 360).border(.gray)
                }
            }.padding()
        }
    }
}

/// Everything the capture queue records, read on the main actor through `snapshot`.
final class Recorder: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "probe.capture", qos: .userInitiated)
    private var times: [Double] = []      // arrival, wall clock
    private var delays: [Double] = []     // arrival minus display time
    private var statuses: [Int: Int] = [:]
    private var latest: CVPixelBuffer?
    private var latestAt = 0.0

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid else { return }
        let host = CMClockGetTime(CMClockGetHostTimeClock()).seconds, wall = now()
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, let status = info[.status] as? Int else { return }
        statuses[status, default: 0] += 1
        guard status == SCFrameStatus.complete.rawValue, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        times.append(wall)
        if let raw = info[.displayTime] as? NSNumber {
            let shown = CMClockMakeHostTimeFromSystemUnits(raw.uint64Value).seconds
            if shown.isFinite, shown > 0 { delays.append(host - shown) }
        }
        latest = pixels; latestAt = wall
    }

    struct Snapshot { let times: [Double]; let delays: [Double]; let statuses: [Int: Int]; let latest: CVPixelBuffer?; let latestAt: Double }
    func snapshot() -> Snapshot { queue.sync { Snapshot(times: times, delays: delays, statuses: statuses, latest: latest, latestAt: latestAt) } }
}

final class Callbacks: NSObject, SCContentSharingPickerObserver, SCStreamDelegate, @unchecked Sendable {
    weak var owner: Probe?
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor [weak self] in await self?.owner?.selected(filter) }
    }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor [weak self] in self?.owner?.log("picker cancelled") }
    }
    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak self] in self?.owner?.log("picker failed: \(Probe.describe(error))") }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in self?.owner?.stopped(error) }
    }
}

/// Connects to the ESP32 board and subscribes to its 1 s status heartbeat (BoardProtocol.swift: service …0000,
/// status …0003). With bluetooth-central, each notification may keep the app from being suspended.
final class Board: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    static func uuid(_ suffix: String) -> CBUUID { CBUUID(string: "6e400001-a9e8-4b1b-9c39-6d6f8a3c" + suffix) }
    static let service = uuid("0000"), status = uuid("0003")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private(set) var connected = false
    private(set) var notifications: [Double] = []
    var log: (String) -> Void = { _ in }

    func connect() {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) } else { scan() }
    }
    private func scan() {
        guard central?.state == .poweredOn else { return }
        log("board: scanning"); central?.scanForPeripherals(withServices: [Self.service])
    }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { scan() } else { log("board: bluetooth state \(c.state.rawValue)") }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        c.stopScan(); peripheral = p; p.delegate = self
        log("board: found \(p.name ?? "board"), connecting"); c.connect(p)
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        connected = true; log("board: connected"); p.discoverServices([Self.service])
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("board: connect failed \(error.map(Probe.describe) ?? "")")
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        connected = false; log("board: disconnected \(error.map(Probe.describe) ?? "")")
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] where s.uuid == Self.service { p.discoverCharacteristics([Self.status], for: s) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] where ch.uuid == Self.status { p.setNotifyValue(true, for: ch); log("board: subscribed to status") }
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        notifications.append(now())
    }
}

@MainActor final class Probe: ObservableObject {
    let board = Board()
    @Published var lines: [String] = []
    @Published var status = ""
    @Published var capturing = false
    @Published var lastFrame: UIImage?
    private let callbacks = Callbacks()
    private var recorder = Recorder()
    private var stream: SCStream?
    private var pickedAt = 0.0, startedAt = 0.0
    private var beats: [Double] = []                 // 1 s heartbeat: a gap means the app was suspended
    private var background: [(Double, Double?)] = [] // background intervals
    private let gpu = CIContext()

    init() {
        callbacks.owner = self
        board.log = { [weak self] s in Task { @MainActor in self?.log(s); self?.objectWillChange.send() } }
        status = "picker available: \(SCContentSharingPicker.shared.isAvailable)  idiom: \(UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone")  iOS \(UIDevice.current.systemVersion)"
        Task { [weak self] in
            while true {
                self?.beats.append(now())
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func log(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        lines.append("\(f.string(from: Date())) \(s)")
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    func toggle() async {
        if capturing {
            try? await stream?.stopCapture(); stream = nil; capturing = false; log("stopped"); return
        }
        recorder = Recorder(); beats = []; background = []
        var config = SCContentSharingPickerConfiguration()
        config.showsMicrophoneControl = false
        let picker = SCContentSharingPicker.shared
        picker.defaultConfiguration = config
        picker.add(callbacks)
        picker.isActive = true
        pickedAt = now()
        log("presenting picker (choose the whole screen)")
        picker.present(using: .display)
    }

    func selected(_ filter: SCContentFilter) async {
        guard stream == nil else { return }
        let content = filter.contentRect.size
        log("picked style=\(filter.style == .display ? "display" : "other") content=\(Int(content.width))x\(Int(content.height)) after \(String(format: "%.1f", now() - pickedAt)) s")
        let config = SCStreamConfiguration()
        // Full detail for the model: 1440 wide keeps small labels readable (the AirPlay picture at 720 was not).
        let w = 1440.0, h = (w * content.height / max(content.width, 1)).rounded()
        config.width = Int(w); config.height = Int(h)
        config.capturesAudio = false
        let s = SCStream(filter: filter, configuration: config, delegate: callbacks)
        do {
            try s.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: recorder.queue)
            try await s.startCapture()
            stream = s; capturing = true; startedAt = now()
            log("capturing \(Int(w))x\(Int(h)); now switch to another app, use it for a minute, then come back")
        } catch {
            log("start failed: \(Self.describe(error))")
        }
    }

    func stopped(_ error: Error) {
        log("stream stopped by the system: \(Self.describe(error))")
        stream = nil; capturing = false
    }

    func phaseChanged(_ p: ScenePhase) {
        switch p {
        case .background:
            background.append((now(), nil)); log("→ background")
        case .active:
            if let last = background.last, last.1 == nil { background[background.count - 1].1 = now() }
            log("→ active")
            if capturing { report() }
        default: break
        }
    }

    func report() {
        let snap = recorder.snapshot()
        let t = snap.times
        log("frames total \(t.count), statuses \(snap.statuses.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))")
        for (a, b) in background {
            let end = b ?? now()
            let inside = t.filter { $0 >= a && $0 <= end }
            var gap = 0.0, prev = a
            for x in inside { gap = max(gap, x - prev); prev = x }
            gap = max(gap, end - prev)
            let bs = beats.filter { $0 >= a && $0 <= end }
            var beatGap = 0.0, pb = a
            for x in bs { beatGap = max(beatGap, x - pb); pb = x }
            beatGap = max(beatGap, end - pb)
            let notes = board.notifications.filter { $0 >= a && $0 <= end }.count
            log(String(format: "background %.0f s: %d frames, longest frame gap %.1f s, longest heartbeat gap %.1f s, board notifications %d%@",
                       end - a, inside.count, gap, beatGap, notes, beatGap > 3 ? "  ← app was suspended" : ""))
        }
        if !snap.delays.isEmpty {
            let d = snap.delays.sorted()
            log(String(format: "shown→arrived: median %.0f ms, p90 %.0f ms, max %.0f ms (n=%d)",
                       d[d.count / 2] * 1000, d[Int(Double(d.count) * 0.9)] * 1000, d.last! * 1000, d.count))
        }
        if let px = snap.latest {
            let ci = CIImage(cvPixelBuffer: px)
            if let cg = gpu.createCGImage(ci, from: ci.extent) {
                lastFrame = UIImage(cgImage: cg)
                log(String(format: "last frame %dx%d, %.1f s old", cg.width, cg.height, now() - snap.latestAt))
            }
        }
    }

    /// What one frame costs to hand to a model: GPU render plus JPEG at the captured size.
    func jpegTest() {
        guard let px = recorder.snapshot().latest else { log("no frame yet"); return }
        var times: [Double] = [], bytes = 0
        for _ in 0..<5 {
            let t0 = now()
            let ci = CIImage(cvPixelBuffer: px)
            guard let cg = gpu.createCGImage(ci, from: ci.extent) else { return }
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            _ = CGImageDestinationFinalize(dest)
            times.append(now() - t0); bytes = data.length
        }
        log(String(format: "JPEG %d KB: %.0f ms (first) / %.0f ms (best of 5)", bytes / 1024, times[0] * 1000, times.min()! * 1000))
    }
}
