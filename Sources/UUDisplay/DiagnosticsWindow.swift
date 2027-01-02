// 诊断与日志面板 + CLI（--diagnose）：排查主机显示形态、内建屏 1001 告警、背光暗屏状态、虚拟屏残留、ICC 膨胀、权限、同步服务与冲突后台进程
import AppKit
import CoreGraphics
import Foundation
import SwiftUI

struct DiagnosticSnapshot {
    let conflicts: [String]
    let iccURLs: [URL]
    let hasMarkers: Bool
    let hasBuiltInRecoveryAlert: Bool
    let report: String

    var hasConflict: Bool { !conflicts.isEmpty }
    var iccCount: Int { iccURLs.count }
}

enum Diagnostics {
    static let colorSyncDisplaysDir = URL(fileURLWithPath: "/Library/ColorSync/Profiles/Displays")
    static let conflictingLaunchAgentLabel = "com.oldwinter.uu-display-adapter"
    static let iccCleanupCommand = "sudo rm -f '/Library/ColorSync/Profiles/Displays/UUyc companion'*.icc"

    static var conflictingLaunchAgentPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(conflictingLaunchAgentLabel).plist")
    }

    static var disabledConflictingPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(conflictingLaunchAgentLabel).plist.disabled")
    }

    static func conflictingAdapters() -> [String] {
        var found: [String] = []
        let agentPlist = conflictingLaunchAgentPlistURL
        if FileManager.default.fileExists(atPath: agentPlist.path) {
            found.append("LaunchAgent 配置：\(agentPlist.path)")
        }

        let uid = getuid()
        let launchctl = Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        launchctl.arguments = ["print", "gui/\(uid)/\(conflictingLaunchAgentLabel)"]
        launchctl.standardOutput = FileHandle.nullDevice
        launchctl.standardError = FileHandle.nullDevice
        if (try? launchctl.run()) != nil {
            launchctl.waitUntilExit()
            if launchctl.terminationStatus == 0 {
                found.append("运行中的 LaunchAgent 服务：gui/\(uid)/\(conflictingLaunchAgentLabel)")
            }
        }

        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-fl", "uu-display|UUDisplayAdapter"]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        if (try? pgrep.run()) != nil {
            pgrep.waitUntilExit()
            if pgrep.terminationStatus == 0 {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8) ?? ""
                for line in text.split(separator: "\n") {
                    found.append("运行中进程：\(line)")
                }
            }
        }
        return found
    }

    static func hasConflictingAdapter() -> Bool {
        !conflictingAdapters().isEmpty
    }

    /// 停用旧版冲突 LaunchAgent（由用户点击诊断面板按钮后触发）：bootout 服务 + 重命名禁用 plist + 清理残留进程
    static func bootoutConflictingAdapter() -> (success: Bool, message: String) {
        let uid = getuid()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(uid)/\(conflictingLaunchAgentLabel)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        var bootoutStatus: Int32 = -1
        do {
            try p.run()
            p.waitUntilExit()
            bootoutStatus = p.terminationStatus
        } catch {
            return (false, "停用失败：\(error.localizedDescription)")
        }

        let fm = FileManager.default
        let plistURL = conflictingLaunchAgentPlistURL
        let disabledURL = disabledConflictingPlistURL
        if fm.fileExists(atPath: plistURL.path) {
            try? fm.removeItem(at: disabledURL)
            do {
                try fm.moveItem(at: plistURL, to: disabledURL)
            } catch {
                return (false, "已卸载服务（\(bootoutStatus)），但禁用 plist 失败：\(error.localizedDescription)")
            }
        }

        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-u", "\(uid)", "-f", "UUDisplayAdapter/uu-display"]
        pkill.standardOutput = FileHandle.nullDevice
        pkill.standardError = FileHandle.nullDevice
        if (try? pkill.run()) != nil {
            pkill.waitUntilExit()
        }

        let remaining = conflictingAdapters()
        if remaining.isEmpty {
            Log.info("已彻底停用并禁用旧版冲突服务：\(conflictingLaunchAgentLabel)")
            return (true, "已停用旧版显示适配服务，并将配置归档为 .plist.disabled。")
        }
        return (false, "已执行停用（launchctl=\(bootoutStatus)），但仍检测到残留：\(remaining.joined(separator: "; "))")
    }

    /// 弹出系统管理员授权清理系统 ColorSync 目录的历史 UUyc companion 描述文件
    static func cleanICCProfilesWithAdminPrompt() -> (success: Bool, message: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = [
            "-e",
            "do shell script \"rm -f '/Library/ColorSync/Profiles/Displays/UUyc companion'*.icc\" with administrator privileges",
        ]
        let errPipe = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errPipe
        do {
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus == 0 {
                Log.info("已通过管理员授权清理 ColorSync 历史 ICC 描述文件")
                return (true, "已清理 ColorSync 中的历史 UUyc companion 描述文件。")
            }
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if errText.contains("-128") || errText.lowercased().contains("canceled") || errText.lowercased().contains("cancelled") {
                return (false, "已取消管理员授权，未删除 ColorSync 描述文件。")
            }
            return (false, errText.isEmpty ? "清理失败（退出码 \(p.terminationStatus)）" : "清理失败：\(errText)")
        } catch {
            return (false, "无法唤起管理员授权：\(error.localizedDescription)")
        }
    }

    static func iccProfileURLs() -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: colorSyncDisplaysDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.filter {
            $0.pathExtension.lowercased() == "icc"
                && $0.lastPathComponent.lowercased().contains("uuyc companion")
        }
    }

    private static func readLogTail(maxLines: Int = 20) -> [String] {
        guard let text = try? String(contentsOf: Log.fileURL, encoding: .utf8) else { return [] }
        return Array(text.split(separator: "\n", omittingEmptySubsequences: false).suffix(maxLines).map(String.init))
    }

    static func collectSnapshot(config: AppConfig = ConfigStore.shared.config) -> DiagnosticSnapshot {
        var lines: [String] = []
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.5.0"
        let buildPath = Bundle.main.bundlePath
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let hostProfile = PhysicalDisplays.currentHostProfile()
        let builtInAlerts = PhysicalDisplays.builtInRecoveryAlerts

        lines.append("=== UU远程伴侣 诊断报告 ===")
        lines.append("时间：\(ISO8601DateFormatter().string(from: Date()))")
        lines.append("版本：\(version)  路径：\(buildPath)")
        lines.append("系统：\(os)")
        lines.append("主机显示形态：\(hostProfile.summaryLabel) [formFactor=\(hostProfile.formFactor.rawValue), laptopHW=\(hostProfile.hasLaptopHardware)]")
        lines.append("")

        if !builtInAlerts.isEmpty {
            lines.append("[⛔️ 内建屏恢复告警]")
            lines.append("  以下内建屏在软恢复时遇到 CGError=1001，已停止死循环重试并保留告警：\(builtInAlerts.map(\.id))")
            lines.append("  恢复建议：请合盖等待 2–3 秒再开盖，或重启 Mac；屏幕亮起后可在菜单栏/设置页/本诊断面板点击清理告警。")
            lines.append("")
        }

        lines.append("[连接、权限与策略]")
        lines.append("  辅助功能权限（AXIsProcessTrusted）：\(UUReader.isTrusted ? "已授权" : "未授权")")
        lines.append("  UU远程 主程序进程：\(UUReader.app.map { "运行中 (pid=\($0.processIdentifier))" } ?? "未运行")")
        lines.append("  UURemoteServer 覆盖窗口：\(UUMonitor.overlayPresent() ? "有" : "无")")
        lines.append("  UURemoteServer 防息屏断言：\(UUPowerAssertion.uuServerHasDisplayAssertion() ? "活跃" : "无")")
        lines.append("  物理屏私有控制 API：\(PhysicalDisplays.available ? "可用" : "不可用")")
        lines.append("  内建屏背光控制 API（DisplayServices/CoreDisplay）：\(BuiltInBrightnessController.isSupportedBySystem ? "可用" : "不可用")")
        lines.append("  自动准备虚拟屏：\(!config.paused ? "开" : "关")")
        lines.append("  自动记住各设备上次分辨率：\(config.shouldRememberLastResolution ? "开" : "关")（已记忆 \((config.lastUsedByDevice ?? [:]).count) 台，槽位 \((config.savedSlotsByDevice ?? [:]).values.reduce(0) { $0 + $1.count }) 个）")
        lines.append("  断线虚拟屏复用宽限期：\(config.effectiveDisconnectGraceSeconds) 秒")
        lines.append("  未知控制端回退最近一次规格：\(config.shouldFallbackToLastOnUnknown ? "开" : "关")")
        lines.append("  远程时内建屏隐私暗屏：\(config.shouldDimBuiltInDisplay ? "开" : "关")")
        lines.append("  远程时软关闭物理屏：\(config.shouldDisablePhysical ? "开" : "关")（允许软关内建屏：\(config.shouldAllowDisableBuiltIn ? "是 ⚠️高风险" : "否 · 已保护")）")
        lines.append("  待机保活设备：\(config.keepWarmDevice ?? "未启用")")
        lines.append("  窗口尺寸同步 HTTP 服务：\(config.isWindowSyncEnabled ? "启用（\(config.shouldWindowSyncBindAll ? "0.0.0.0" : "127.0.0.1"):\(config.effectiveWindowSyncPort)，Token 已隐藏）" : "关闭")")
        lines.append("  守护助手（Watchdog）：启用=\(config.shouldRunWatchdog ? "是" : "否"), Loaded=\(WatchdogAgent.isLoaded ? "是" : "否"), Running=\(Watchdog.isRunning ? "是" : "否")")
        lines.append("")

        lines.append("[当前在线显示器]")
        let ids = PhysicalDisplays.onlineDisplays()
        if ids.isEmpty {
            lines.append("  (无在线显示器)")
        } else {
            for id in ids {
                let active = CGDisplayIsActive(id) != 0 ? "active" : "inactive"
                let asleep = CGDisplayIsAsleep(id) != 0 ? ", asleep" : ""
                let builtin = CGDisplayIsBuiltin(id) != 0 ? ", builtin" : ""
                let mainTag = CGDisplayIsMain(id) != 0 ? ", main" : ""
                let vendor = String(format: "0x%04X", CGDisplayVendorNumber(id))
                let model = String(format: "0x%04X", CGDisplayModelNumber(id))
                let serial = String(format: "0x%08X", CGDisplaySerialNumber(id))
                let pxW = CGDisplayPixelsWide(id)
                let pxH = CGDisplayPixelsHigh(id)
                let bounds = CGDisplayBounds(id)
                let tag: String
                if PhysicalDisplays.isVirtual(id) {
                    tag = "虚拟屏"
                } else if PhysicalDisplays.isHeadlessPlaceholder(id) {
                    tag = "macOS 无头占位屏（不纳入禁用）"
                } else if PhysicalDisplays.isBuiltIn(id) {
                    tag = "MacBook 内建屏"
                } else {
                    tag = "外接物理屏"
                }
                lines.append("  #\(id) [\(tag)] \(pxW)×\(pxH)px (logical \(Int(bounds.width))×\(Int(bounds.height))) \(active)\(mainTag)\(asleep)\(builtin) vendor=\(vendor) model=\(model) serial=\(serial)")
            }
        }
        lines.append("")

        lines.append("[残留标记与状态文件]")
        if let loadErr = ConfigStore.shared.loadError {
            lines.append("  ⚠️ config.json 加载异常：\(loadErr)")
        }
        let pendingRecords = PhysicalDisplays.pendingRecords
        if let pendingRecords {
            let desc = pendingRecords.map { r in
                "#\(r.id)(builtIn=\(r.isBuiltIn), recoveryRequired=\(r.isRecoveryRequired))"
            }.joined(separator: ", ")
            lines.append("  disabled-displays.json：\(desc)")
        } else {
            lines.append("  disabled-displays.json：无")
        }
        let dimmedRecords = BuiltInBrightnessController.pending
        if let dimmedRecords {
            let desc = dimmedRecords.map { "#\($0.displayID)(origBrightness=\(String(format: "%.2f", $0.originalBrightness)))" }.joined(separator: ", ")
            lines.append("  dimmed-builtin.json：\(desc)")
        } else {
            lines.append("  dimmed-builtin.json：无")
        }
        let sessionURL = ConfigStore.dir.appendingPathComponent("session.json")
        let sessionExists = FileManager.default.fileExists(atPath: sessionURL.path)
        if let rawSession = try? String(contentsOf: sessionURL, encoding: .utf8) {
            lines.append("  session.json：\(rawSession.trimmingCharacters(in: .whitespacesAndNewlines))")
        } else {
            lines.append("  session.json：无")
        }
        lines.append("")

        lines.append("[环境冲突与 ColorSync 检查]")
        let conflicts = conflictingAdapters()
        if conflicts.isEmpty {
            lines.append("  竞品/旧版显示适配服务：未发现冲突")
        } else {
            lines.append("  ⚠️ 发现可能冲突的旧版显示适配服务：")
            conflicts.forEach { lines.append("    - \($0)") }
            lines.append("    停用命令：launchctl bootout gui/\(getuid())/\(conflictingLaunchAgentLabel)")
        }
        let iccURLs = iccProfileURLs()
        let iccCount = iccURLs.count
        lines.append("  ColorSync UUyc companion ICC 文件数：\(iccCount)\(iccCount > 3 ? "（偏多，建议清理历史残留）" : "")")
        if iccCount > 3 {
            lines.append("  清理命令（退出 App 后执行）：\(iccCleanupCommand)")
        }
        lines.append("")

        lines.append("[最近日志尾部 (\(Log.fileURL.path))]")
        let tail = readLogTail(maxLines: 20)
        if tail.isEmpty {
            lines.append("  (日志文件为空或不存在)")
        } else {
            tail.forEach { lines.append("  \($0)") }
        }
        return DiagnosticSnapshot(
            conflicts: conflicts,
            iccURLs: iccURLs,
            hasMarkers: pendingRecords != nil || dimmedRecords != nil || sessionExists,
            hasBuiltInRecoveryAlert: !builtInAlerts.isEmpty,
            report: lines.joined(separator: "\n")
        )
    }

    static func generateReport() -> String {
        collectSnapshot().report
    }
}

final class DiagnosticsModel: ObservableObject {
    @Published var report = ""
    @Published var hasConflict = false
    @Published var iccCount = 0
    @Published var hasMarkers = false
    @Published var hasBuiltInRecoveryAlert = false
    @Published var isRefreshing = false
    @Published var copiedHint = false
    @Published var copiedText = "已复制报告"
    @Published var actionMessage: String?

    var onClearMarkers: (() -> (cleared: Bool, message: String))?
    var onClearBuiltInAlert: (() -> Bool)?
    private var refreshGeneration = 0

    func refresh() {
        refreshGeneration += 1
        let gen = refreshGeneration
        isRefreshing = true
        let configSnapshot = ConfigStore.shared.config
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let snap = Diagnostics.collectSnapshot(config: configSnapshot)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.refreshGeneration == gen else { return }
                self.isRefreshing = false
                self.hasConflict = snap.hasConflict
                self.iccCount = snap.iccCount
                self.hasMarkers = snap.hasMarkers
                self.hasBuiltInRecoveryAlert = snap.hasBuiltInRecoveryAlert
                self.report = snap.report
            }
        }
    }

    func copyReport() { copyToPasteboard(report, label: "已复制报告") }

    func copyICCCleanCommand() { copyToPasteboard(Diagnostics.iccCleanupCommand, label: "已复制命令") }

    private func copyToPasteboard(_ content: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(content, forType: .string)
        copiedText = label
        copiedHint = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.copiedHint = false }
    }

    func openLog() {
        if FileManager.default.fileExists(atPath: Log.fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([Log.fileURL])
        } else {
            NSWorkspace.shared.open(Log.fileURL.deletingLastPathComponent())
        }
    }

    func openColorSyncDir() {
        NSWorkspace.shared.open(Diagnostics.colorSyncDisplaysDir)
    }

    func revealConflictPlist() {
        let url = Diagnostics.conflictingLaunchAgentPlistURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    func stopConflictingAdapter() {
        refreshGeneration += 1
        let gen = refreshGeneration
        isRefreshing = true
        actionMessage = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = Diagnostics.bootoutConflictingAdapter()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.refreshGeneration == gen else { return }
                self.actionMessage = res.message
                self.refresh()
            }
        }
    }

    func cleanICCProfiles() {
        refreshGeneration += 1
        let gen = refreshGeneration
        isRefreshing = true
        actionMessage = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = Diagnostics.cleanICCProfilesWithAdminPrompt()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.refreshGeneration == gen else { return }
                self.actionMessage = res.message
                self.refresh()
            }
        }
    }

    func clearMarkers() {
        if let res = onClearMarkers?() {
            actionMessage = res.message
        }
        refresh()
    }

    func clearBuiltInAlert() {
        let ok = onClearBuiltInAlert?() ?? false
        actionMessage = ok
            ? "已清理内建屏恢复告警。"
            : "清理内建屏恢复告警失败，请检查配置目录写入权限。"
        refresh()
    }
}

struct DiagnosticsView: View {
    @ObservedObject var model: DiagnosticsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("诊断与日志").font(.title2.bold())
                if model.isRefreshing {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if model.copiedHint {
                    Label(model.copiedText, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Button("刷新") { model.refresh() }.disabled(model.isRefreshing)
                Button("复制报告") { model.copyReport() }.disabled(model.report.isEmpty)
                Button("打开日志文件") { model.openLog() }
                if model.hasMarkers {
                    Button("清理残留恢复标记") { model.clearMarkers() }
                }
            }

            if let msg = model.actionMessage {
                Text(msg)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            }

            if model.hasBuiltInRecoveryAlert {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    Text("内建屏软恢复遇到 CGError=1001 无法软恢复，请合盖等待 2–3 秒再开盖，或重启 Mac；恢复后可点击右侧清理告警。")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("已恢复，清理告警") { model.clearBuiltInAlert() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.12)))
            }

            if model.hasConflict {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("检测到旧版 `uu-display-adapter` 正同时运行，可能与 UU远程伴侣 争抢显示器配置。")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("在访达中定位") { model.revealConflictPlist() }
                    Button("一键停用冲突服务") { model.stopConflictingAdapter() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isRefreshing)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            }

            if model.iccCount > 3 {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "info.circle.fill").foregroundStyle(.blue)
                    Text("系统 ColorSync 目录存在 \(model.iccCount) 个 `UUyc companion` 描述文件（新版已固定序列号避免继续增长）。")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("打开目录") { model.openColorSyncDir() }
                    Button("复制清理命令") { model.copyICCCleanCommand() }
                    Button("一键清理…") { model.cleanICCProfiles() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isRefreshing)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(0.10)))
            }

            ScrollView {
                Text(model.report.isEmpty ? "正在后台采集诊断信息…" : model.report)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1)))
        }
        .padding(20)
        .frame(width: 760, height: 560)
        .onAppear { model.refresh() }
    }
}

final class DiagnosticsWindowController {
    private var window: NSWindow?
    private var model: DiagnosticsModel?
    private var closeObserver: NSObjectProtocol?
    var onClearMarkers: (() -> (cleared: Bool, message: String))?
    var onClearBuiltInAlert: (() -> Bool)?

    deinit {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }

    private func removeCloseObserver() {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
    }

    func show() {
        if let window {
            model?.refresh()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let model = DiagnosticsModel()
        model.onClearMarkers = onClearMarkers
        model.onClearBuiltInAlert = onClearBuiltInAlert
        self.model = model
        let hosting = NSHostingController(rootView: DiagnosticsView(model: model))
        let w = NSWindow(contentViewController: hosting)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.title = "诊断与日志"
        w.isReleasedWhenClosed = false
        w.center()
        removeCloseObserver()
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            self?.removeCloseObserver()
            self?.model = nil
            self?.window = nil
        }
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
