import SwiftUI
import UIKit

/// Settings › Screen geometry check: a measurement, not a feature. It settles, for each way the phone is held (a
/// foldable's inner screen upright and sideways, its outer screen), the two facts every tap rests on: where the
/// board's absolute pointer lands for a given coordinate, and where the screen sits in the phone's own capture.
/// With the screen shared, the board first clicks five spots on this page (each click's arrival is logged in this
/// page's points), then for three minutes moves the pointer over the same spots every few seconds, without
/// clicking, while the phone is turned and folded in other apps. Whole capture pictures go to
/// Documents/logs/geometry; the debug log has the "geometry:" lines.
@available(iOS 27.0, *)
struct GeometryCheckView: View {
    @ObservedObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var note = "正在开始共享屏幕…"
    @State private var aimed = ""
    @State private var finished = false
    @State private var stopRequested = false
    static let spots: [(String, Double, Double)] = [("center", 0.5, 0.5), ("top-left", 0.15, 0.15), ("top-right", 0.85, 0.15),
                                                    ("bottom-right", 0.85, 0.85), ("bottom-left", 0.15, 0.85)]

    var body: some View {
        ZStack {
            Color(.systemBackground)
            VStack(spacing: 24) {
                Spacer()
                Text(verbatim: note).multilineTextAlignment(.center).padding(.horizontal, 40)
                Spacer()
                // at the bottom middle, away from the five spots
                Button { if finished { dismiss() } else { stopRequested = true } } label: {
                    Text(verbatim: finished ? "关闭" : "停止").frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent)
                Spacer().frame(height: 60)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap in
            Self.logClick(at: tap.location, aimed: aimed)
        })
        .task { await run() }
    }

    private func run() async {
        guard let capture = app.ownCapture, app.onDeviceCapture, !app.agent.running else {
            note = "先在 设置 › 屏幕来源 里选“屏幕录制”，并且没有任务在运行。"
            finished = true
            return
        }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        let folder = FilesLayout.logs.appendingPathComponent("geometry", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Self.logScreen("start")
        do { try await app.prepareLocalCapture() } catch {
            note = "共享没有开始：\(error.localizedDescription)"
            finished = true
            return
        }
        capture.recordGeometry(folder)
        defer { capture.recordGeometry(nil); app.finishScreen() }
        note = "正在点击本页的五个位置，请不要碰屏幕。"
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        for (name, x, y) in Self.spots {
            aimed = String(format: "%@ (%.2f, %.2f)", name, x, y)
            do { try await app.pointer.tap(x, y) } catch { DebugLog.write("geometry: click \(name) failed: \(error.localizedDescription)") }
            try? await Task.sleep(nanoseconds: 800_000_000)
            capture.saveGeometry("click-\(name)")
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        aimed = ""
        note = """
        接下来 3 分钟内，每种拿法各保持约 20 秒：
        1. 内屏竖屏（主屏幕或任意 App）
        2. 内屏横屏：先在一个能转横屏的 App 里（如 Safari、照片），再在一个不能转的 App 里（如美团）
        3. 合上，用外屏
        指针每隔几秒会自己移动到五个位置，只移动不点击；它移动时请不要碰屏幕。做完回到这里点“停止”。
        """
        let began = now()
        var round = 0
        while !stopRequested, now() - began < 180, !Task.isCancelled {
            round += 1
            Self.logScreen("round \(round)")
            for (name, x, y) in Self.spots where !stopRequested {
                do { try await app.pointer.point(x, y) } catch {
                    DebugLog.write("geometry: move \(name) failed: \(error.localizedDescription)")
                    break
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
                capture.saveGeometry("r\(round)-\(name)")
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        Self.logScreen("end")
        note = "完成。告诉 Claude 检测做完了。"
        finished = true
    }

    /// Where a click from the board arrived, in this page's points and as fractions of its screen.
    static func logClick(at p: CGPoint, aimed: String) {
        let screen = DeviceScreen.size
        DebugLog.write(String(format: "geometry: click arrived at %.1f, %.1f pt = %.3f, %.3f of the screen %.0fx%.0f pt, aimed %@",
                              p.x, p.y, p.x / screen.width, p.y / screen.height, screen.width, screen.height,
                              aimed.isEmpty ? "nothing" : aimed))
    }

    /// What this app knows about the screen: its size and orientation as the app sees them, and the app's window.
    static func logScreen(_ when: String) {
        let scene = DeviceScreen.scene
        let screen = scene?.screen
        DebugLog.write(String(format: "geometry: %@: screen %.0fx%.0f pt, native %.0fx%.0f px, scale %.2f, interface %d, device %d, window %@",
                              when, screen?.bounds.width ?? 0, screen?.bounds.height ?? 0,
                              screen?.nativeBounds.width ?? 0, screen?.nativeBounds.height ?? 0, screen?.nativeScale ?? 0,
                              scene?.effectiveGeometry.interfaceOrientation.rawValue ?? -1, UIDevice.current.orientation.rawValue,
                              NSCoder.string(for: scene?.windows.first?.frame ?? .zero)))
    }
}
