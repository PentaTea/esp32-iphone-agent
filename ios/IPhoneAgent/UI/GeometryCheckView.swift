import SwiftUI
import UIKit

/// Settings › Screen geometry check: a measurement, not a feature. It settles, for each way the phone is held (a
/// foldable's inner screen in all four directions, its outer screen), the two facts every tap rests on: where the
/// board's absolute pointer lands for a given coordinate, and how the screen sits in the phone's own capture
/// (where, and turned how). With the screen shared, the board first clicks five spots on this page (each click's
/// arrival is logged in this page's points), then for four minutes moves the pointer to two corners every few
/// seconds, without clicking, while the phone is turned and folded in other apps. Each time, the whole capture
/// picture and what the agent sees of it (the screen's part, turned upright) go to Documents/logs/geometry; the
/// debug log has the "geometry:" lines with everything attached to the frames. Folding the phone ends the sharing
/// (iPhone19,4, iOS 27.2.1): measure the outer screen with a check started on it.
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
    /// Two corners: together they tell every turn and mirror of the screen in the capture apart.
    static let corners: [(String, Double, Double)] = [("top-left", 0.15, 0.15), ("top-right", 0.85, 0.15)]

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
        接下来 4 分钟：
        1. 内屏展开，四个方向各拿 10 秒：正着竖、向左横、倒着竖、向右横。可以留在这页，也可以去主屏幕或别的 App。
        2. 合上用外屏，四个方向也各拿 10 秒，转不过去的方向就跳过。
        不要按锁屏键，一锁屏录制就停了。合上后如果录屏停了，就在外屏上打开 FastPhone 再开一次检测。
        指针每隔几秒会自己移到左上角和右上角，只移不点。做完回到这里点“停止”，或者等它自己结束。
        """
        let began = now()
        var round = 0
        while !stopRequested, now() - began < 240, !Task.isCancelled {
            round += 1
            Self.logScreen("round \(round)")
            for (name, x, y) in Self.corners where !stopRequested {
                do { try await app.pointer.point(x, y) } catch {
                    DebugLog.write("geometry: move \(name) failed: \(error.localizedDescription)")
                    break
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
                capture.saveGeometry("r\(round)-\(name)")
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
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
