// 切屏 15 秒安全确认浮层（P1-3 防黑屏 / 防异常尺度失控）：
// - 非阻塞悬浮确认条（NSWindow.level = .floating，居中偏上，支持键盘 Return 保留 / Escape 立即还原）
// - 严守 G1（无 @State，使用 ObservableObject + @ObservedObject）与 G2（无 Timer.scheduledTimer）
// - 支持 `--render-revert-hud <png>` 离屏渲染验收
import AppKit
import SwiftUI

final class DisplayRevertHUDModel: ObservableObject {
    @Published var summary: String
    @Published var reason: String
    @Published var remainingSeconds: Int
    @Published var totalSeconds: Int

    var onConfirm: (() -> Void)?
    var onRevert: (() -> Void)?

    init(
        summary: String = "显示 2560×1440 · 2x 高清 (5120×2880)",
        reason: String = "超高渲染像素",
        remainingSeconds: Int = 15,
        totalSeconds: Int = 15
    ) {
        self.summary = summary
        self.reason = reason
        self.remainingSeconds = remainingSeconds
        self.totalSeconds = max(1, totalSeconds)
    }

    var progress: Double {
        guard totalSeconds > 0 else { return 0 }
        return min(1, max(0, Double(remainingSeconds) / Double(totalSeconds)))
    }

    func update(from pending: PendingDisplayRevert) {
        summary = pending.targetConfig.displaySummary
        reason = pending.reason
        remainingSeconds = pending.remainingSeconds
        totalSeconds = max(1, pending.totalSeconds)
    }
}

struct DisplayRevertHUDView: View {
    @ObservedObject var model: DisplayRevertHUDModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "已切换至 \(model.summary)")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(verbatim: "如画面异常，\(model.remainingSeconds) 秒后自动还原 · \(model.reason)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    Button {
                        model.onRevert?()
                    } label: {
                        Text("立即还原 (Esc)")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Button {
                        model.onConfirm?()
                    } label: {
                        Text("保留 (↵)")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    Capsule()
                        .fill(model.remainingSeconds <= 5 ? Color.orange : Color.accentColor)
                        .frame(width: max(4, geo.size.width * model.progress))
                }
            }
            .frame(height: 4)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 600)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.orange.opacity(0.45), lineWidth: 1.2)
        )
    }
}

@MainActor
final class DisplayRevertHUDController {
    private var panel: NSPanel?
    private var model: DisplayRevertHUDModel?
    private var keyMonitor: Any?

    var onConfirm: (() -> Void)?
    var onRevert: (() -> Void)?

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    var isVisible: Bool { panel != nil }

    func update(pending: PendingDisplayRevert?) {
        guard let pending else {
            hide()
            return
        }
        if let model, let panel {
            model.update(from: pending)
            positionPanel(panel)
            panel.orderFrontRegardless()
            return
        }

        let m = DisplayRevertHUDModel()
        m.update(from: pending)
        m.onConfirm = { [weak self] in self?.onConfirm?() }
        m.onRevert = { [weak self] in self?.onRevert?() }
        model = m

        let hosting = NSHostingController(rootView: DisplayRevertHUDView(model: m))
        hosting.sizingOptions = [.preferredContentSize]
        let p = NSPanel(contentViewController: hosting)
        p.styleMask = [.borderless, .nonactivatingPanel]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.setContentSize(hosting.view.fittingSize)
        positionPanel(p)
        panel = p
        installKeyMonitor()
        p.orderFrontRegardless()
    }

    func hide() {
        removeKeyMonitor()
        panel?.orderOut(nil)
        panel = nil
        model = nil
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible else { return event }
            switch event.keyCode {
            case 36, 76: // Return / Keypad Enter
                self.onConfirm?()
                return nil
            case 53: // Escape
                self.onRevert?()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func positionPanel(_ p: NSPanel) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            p.center()
            return
        }
        let vf = screen.visibleFrame
        let x = vf.midX - p.frame.width / 2
        let y = vf.maxY - p.frame.height - 42
        p.setFrameOrigin(NSPoint(x: x, y: max(vf.minY + 24, y)))
    }

    /// 调试：离屏渲染 15 秒切屏安全确认浮层为 PNG（--render-revert-hud <png>）
    static func render(to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sample = DisplayRevertHUDModel(
            summary: "显示 3072×1728 · 2x 高清 (6144×3456)",
            reason: "超高渲染像素（6144×3456）",
            remainingSeconds: 12,
            totalSeconds: 15
        )
        let dark = ProcessInfo.processInfo.environment["UUDISPLAY_RENDER_DARK"] == "1"
        let root = DisplayRevertHUDView(model: sample)
            .padding(10)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        let view = NSHostingView(rootView: root)
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }
}
