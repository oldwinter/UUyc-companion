// UU远程伴侣：本机被 UU远程 控制时，按控制端设备与历史记忆自动建虚拟屏并设为主屏，断开后复用或还原
// 调试 / CLI：
//   UUDisplay --diagnose                                  输出诊断报告并退出
//   UUDisplay --watchdog                                  看门狗模式（由 launchd 托管）
//   UUDisplay --sync-window-to <url> [options]            macOS 控制端窗口尺寸上报客户端模式
//   UUDisplay --simulate "<设备名>" [秒数=10]              模拟一次连入/断开（不依赖 UU）
//   UUDisplay --render-settings <目录>                     渲染设置窗口各面板为 PNG
//   UUDisplay --render-about <png>                        渲染「关于」窗口
//   UUDisplay --render-calibrator <png>                   渲染窗口实时校准器面板
//   UUDisplay --render-revert-hud <png>                   渲染 15 秒切屏安全确认浮层
//   UUDisplay --render-tour <目录>                         渲染功能导览配图（Assets/Tour）
//   UUDisplay --render-tour-ui <配图目录> <输出目录>        渲染 TourKit 完整导览界面
//   UUDisplay --render-permissions <png>                  渲染权限设置窗口
//   UUDisplay --dump-devices                              打印从 UU 读到的设备及预填配置
//   UUDisplay --tour                                      只展示功能导览
//   UUDisplay --open-settings [面板]                       启动后直接打开设置窗口
//   UUDisplay --demo-authorize                            演示权限拖拽授权浮窗
//   UUDisplay --selftest-settings                         设置窗口布局与按钮回调自测
//   UUDisplay --stress <轮数>                              连续模拟随机设备切换压测
import AppKit
import Carbon.HIToolbox
import Darwin
import PermissionFlow
import SwiftUI

// 屏蔽 SIGPIPE，避免 stdout/socket 管道关闭时直接终止主进程或看门狗
Darwin.signal(SIGPIPE, SIG_IGN)

if CommandLine.arguments.contains("--diagnose") {
    print(Diagnostics.generateReport())
    exit(0)
}

if CommandLine.arguments.contains("--watchdog") { Watchdog.run() }

if CommandLine.arguments.contains("--sync-window-to") {
    exit(WindowSyncClient.runCLI(args: CommandLine.arguments))
}

if CommandLine.arguments.contains("--dump-devices") {
    if !UUReader.hasMainWindow { UUReader.showMainWindow(); Thread.sleep(forTimeInterval: 1) }
    guard let devices = UUReader.readDevices() else { print("未读到 UU 主窗口"); exit(1) }
    for d in devices {
        let cfg = DeviceConfig.make(name: d.name, kind: Presets.guessKind(name: d.name, isComputerGroup: d.isComputerGroup))
        let size = cfg.kind == .computer ? "默认不调整（可自定义/自动记忆）" : "分辨率待填写"
        print("\(d.isSelf ? "（本机，排除）" : "")\(d.name)\t→ \(cfg.kind.label)\t\(size)")
    }
    print("控制端：\(UUReader.readControllers() ?? [])")
    exit(0)
}

/// 线程安全的主线程存活心跳状态，配合后台 DispatchSourceTimer 避免菜单栏事件追踪冻结 RunLoop .default 导致看门狗误杀
private final class HeartbeatTracker {
    private let lock = NSLock()
    private var lastMainPongUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var latestConnected = false
    private var shouldBeat = false

    func recordPong(connected: Bool, shouldBeat: Bool) {
        lock.lock()
        lastMainPongUptime = ProcessInfo.processInfo.systemUptime
        latestConnected = connected
        self.shouldBeat = shouldBeat
        lock.unlock()
    }

    func snapshot() -> (pongAge: TimeInterval, connected: Bool, shouldBeat: Bool) {
        lock.lock()
        let age = max(0, ProcessInfo.processInfo.systemUptime - lastMainPongUptime)
        let conn = latestConnected
        let active = shouldBeat
        lock.unlock()
        return (age, conn, active)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // 延迟初始化，确保 `--render-*` 离屏渲染路径绝不触碰真实 config.json 与 window-sync-token
    lazy var coordinator = Coordinator()
    lazy var settings = SettingsWindowController()
    lazy var diagnostics = DiagnosticsWindowController()
    lazy var permissions = PermissionsWindowController()
    lazy var calibrator = WindowCalibratorController()
    lazy var revertHUD = DisplayRevertHUDController()
    lazy var tour = TourController()
    lazy var windowSyncServer = WindowSyncServer()
    var statusBar: StatusBarController?

    private let heartbeatQueue = DispatchQueue(label: "uudisplay.heartbeat", qos: .utility)
    private let heartbeatTracker = HeartbeatTracker()
    private var heartbeatTimer: DispatchSourceTimer?
    private var lastHeartbeatConnected: Bool?
    private var appActivity: NSObjectProtocol?
    private var restoreHotKeyRef: EventHotKeyRef?
    private var swapHotKeyRef: EventHotKeyRef?
    private var demoController: PermissionFlowController?
    private var terminating = false

    func applicationDidFinishLaunching(_ note: Notification) {
        let isOffscreenRender = CommandLine.arguments.contains(where: { $0.hasPrefix("--render-") })
        if isOffscreenRender {
            Log.writeToFile = false
        }

        // 离屏渲染模式快速路径：绝不触碰热键、心跳、看门狗、同步服务或实机 ConfigStore
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-about"), i + 1 < args.count {
            AboutPage.render(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--render-settings"), i + 1 < args.count {
            SettingsWindowController.render(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--render-calibrator"), i + 1 < args.count {
            WindowCalibratorController.render(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--render-revert-hud"), i + 1 < args.count {
            DisplayRevertHUDController.render(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--render-tour-ui"), i + 2 < args.count {
            Tour.renderUI(imagesDir: URL(fileURLWithPath: args[i + 1]), to: URL(fileURLWithPath: args[i + 2]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--render-tour"), i + 1 < args.count {
            Tour.render(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--render-permissions"), i + 1 < args.count {
            let model = PermissionsModel()
            if ProcessInfo.processInfo.environment["UUDISPLAY_RENDER_PENDING"] == "1" {
                model.axGranted = false
            }
            let view = NSHostingView(rootView: PermissionsView(model: model) {})
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                }
                exit(0)
            }
            return
        }

        // 运行期守卫：GUI 进程中若意外在主线程调用 applyDisplayConfig，立即告警（Debug 断言失败）
        PhysicalDisplays.onApplyDisplayConfig = { isMain in
            if isMain {
                Log.info("⛔️ 检测到 GUI 主线程同步调用 applyDisplayConfig（存在与重配置回调死锁风险）")
                assertionFailure("applyDisplayConfig must never run on GUI main thread")
            }
        }

        // 免疫 App Nap：防止后台长时间运行时被系统挂起导致看门狗误杀或远控状态冻结
        appActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
            reason: "Maintain UURemote virtual display and watchdog heartbeat"
        )

        let hostProfile = PhysicalDisplays.currentHostProfile()
        Log.info("启动 UUDisplay v1.5.0，主机形态：\(hostProfile.summaryLabel)，辅助功能权限：\(UUReader.isTrusted)")
        installMainMenu()

        diagnostics.onClearMarkers = { [weak self] in
            self?.coordinator.clearResidualRecovery() ?? (false, "当前状态不可用")
        }
        diagnostics.onClearBuiltInAlert = { [weak self] in self?.coordinator.clearBuiltInRecoveryAlert() ?? false }

        coordinator.display.onVirtualDisplayChange = { [weak self] displayID, cfg in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.calibrator.syncOverlayIfVisible(
                    displayID: displayID,
                    config: cfg,
                    controllerName: self.coordinator.controllerName
                )
                self.statusBar?.refresh()
            }
        }

        statusBar = StatusBarController(
            coordinator: coordinator,
            openSettings: { [weak self] in self?.settings.show(pane: $0) },
            openDiagnostics: { [weak self] in self?.diagnostics.show() },
            openPermissions: { [weak self] in self?.permissions.show() },
            openCalibrator: { [weak self] in
                guard let self else { return }
                self.calibrator.show(coordinator: self.coordinator)
            }
        )

        settings.openPermissions = { [weak self] in self?.permissions.show() }
        settings.openDiagnostics = { [weak self] in self?.diagnostics.show() }
        settings.onConfigChanged = { [weak self] in self?.coordinator.configChanged() }
        settings.onConfigChangedWithDevices = { [weak self] changed in
            self?.coordinator.configChanged(editedDeviceNames: changed)
        }
        settings.onPaneChanged = { [weak self] in self?.coordinator.lastOpenedSettingsPane = $0 }
        settings.onWatchdogEnabled = { [weak self] in self?.beatHeartbeatIfNeeded(force: true) }
        settings.setDisablePhysical = { [weak self] in self?.coordinator.setDisablePhysical($0) ?? false }
        settings.setAllowDisableBuiltIn = { [weak self] in self?.coordinator.setAllowDisableBuiltIn($0) ?? false }
        settings.setDimBuiltInDisplay = { [weak self] in self?.coordinator.setDimBuiltInDisplay($0) ?? false }
        settings.setPaused = { [weak self] in self?.coordinator.setPaused($0) ?? false }
        settings.restorePhysical = { [weak self] in self?.coordinator.restorePhysical() }
        settings.clearBuiltInAlert = { [weak self] in self?.coordinator.clearBuiltInRecoveryAlert() ?? false }
        settings.isWedgedProvider = { [weak self] in
            guard let self else { return false }
            return self.coordinator.display.wedged || self.coordinator.display.stateRestoreGaveUp
        }
        settings.liveSessionProvider = { [weak self] in
            guard let self else { return (false, nil, nil, false, nil) }
            return (
                connected: self.coordinator.connected,
                controllerName: self.coordinator.controllerName,
                activeVirtual: self.coordinator.display.isActive ? self.coordinator.display.current : nil,
                isManualOverride: self.coordinator.manualOverride != nil,
                liveDisplay: self.coordinator.activeDisplaySnapshot
            )
        }
        settings.upgradeCurrentTo2xHiDPI = { [weak self] in
            _ = self?.coordinator.upgradeCurrentTo2xHiDPI()
        }
        settings.openTour = { [weak self] in self?.tour.show() }
        settings.windowSyncServer = windowSyncServer
        settings.onWindowSyncConfigChanged = { [weak self] in self?.syncWindowSyncServerState() }

        windowSyncServer.onStateChange = { [weak self] in
            MainActor.assumeIsolated {
                self?.settings.currentModel?.refresh()
            }
        }

        configureWindowSyncServer()

        revertHUD.onConfirm = { [weak self] in
            _ = self?.coordinator.confirmPendingDisplaySwitch()
        }
        revertHUD.onRevert = { [weak self] in
            _ = self?.coordinator.revertPendingDisplaySwitch()
        }
        coordinator.onRevertStateChange = { [weak self] pending in
            MainActor.assumeIsolated {
                self?.revertHUD.update(pending: pending)
            }
        }

        coordinator.onChange = { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh()
            self.settings.currentModel?.refresh()
            self.calibrator.syncDeviceNameIfVisible(self.coordinator.controllerName)
            let nowConnected = self.coordinator.connected
            self.recordMainHeartbeatState()
            if self.lastHeartbeatConnected != nowConnected {
                self.lastHeartbeatConnected = nowConnected
                self.beatHeartbeatIfNeeded()
            }
        }

        // 后台 DispatchSourceTimer + 主线程异步 ping：打开菜单栏进入 NSEventTrackingRunLoopMode 时心跳绝不中断
        lastHeartbeatConnected = coordinator.connected
        recordMainHeartbeatState()
        beatHeartbeatIfNeeded()
        startHeartbeatTimer()
        installHotkeys()

        if args.contains("--demo-authorize") {
            let url = Bundle.main.bundleURL
            demoController = PermissionFlowController(configuration: .init(
                requiredAppURLs: [url], promptForAccessibilityTrust: false, localeIdentifier: "zh-Hans"))
            demoController?.authorize(pane: .accessibility, suggestedAppURLs: [url],
                                      sourceFrameInScreen: CGRect(x: 800, y: 500, width: 32, height: 32))
            return
        }
        if let i = args.firstIndex(of: "--stress"), i + 1 < args.count, let n = Int(args[i + 1]) {
            stress(rounds: n)
            return
        }
        if args.contains("--selftest-settings") {
            selfTestSettings()
            return
        }
        if let i = args.firstIndex(of: "--simulate"), i + 1 < args.count {
            simulate(name: args[i + 1], seconds: i + 2 < args.count ? Double(args[i + 2]) ?? 10 : 10)
            return
        }

        if let i = args.firstIndex(of: "--open-settings") {
            let pane = i + 1 < args.count ? SettingsPane(rawValue: args[i + 1]) : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.settings.show(pane: pane) }
        }

        if args.contains("--tour") {
            tour.show { NSApp.terminate(nil) }
            return
        }

        registerWatchdog()
        syncWindowSyncServerState()
        coordinator.start()

        let configure = { [weak self] in
            if !ConfigStore.shared.isConfigured { self?.settings.show(pane: .controller) }
        }
        let setup = { [weak self] in
            guard let self else { return }
            if PermissionsModel.allGranted {
                configure()
            } else {
                self.permissions.show(autoClose: true, onDone: configure)
            }
        }
        if ConfigStore.shared.config.tourShown == true {
            setup()
        } else {
            tour.show(onDone: setup)
        }
    }

    private func configureWindowSyncServer() {
        windowSyncServer.statusProvider = { [weak self] in
            guard let self else {
                return WindowSyncStatusPayload(
                    version: "1.5.0",
                    hostMode: HostDisplayFormFactor.headless.rawValue,
                    hostModeLabel: HostDisplayFormFactor.headless.label,
                    connected: false,
                    controllerName: nil,
                    activeDisplay: nil,
                    savedSlots: [:]
                )
            }
            let profile = PhysicalDisplays.currentHostProfile()
            let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.5.0"
            let activeInfo: WindowSyncActiveDisplayInfo?
            if self.coordinator.display.isActive, let cur = self.coordinator.display.current {
                let ep = cur.effectivePixels
                let ls = cur.logicalSize
                activeInfo = WindowSyncActiveDisplayInfo(
                    width: ep.width,
                    height: ep.height,
                    logicalWidth: ls.width,
                    logicalHeight: ls.height,
                    hiDPI: cur.hiDPI,
                    label: cur.sizeLabel
                )
            } else {
                activeInfo = nil
            }
            return WindowSyncStatusPayload(
                version: version,
                hostMode: profile.formFactor.rawValue,
                hostModeLabel: profile.summaryLabel,
                connected: self.coordinator.connected,
                controllerName: self.coordinator.controllerName,
                activeDisplay: activeInfo,
                savedSlots: ConfigStore.shared.config.savedSlotsByDevice ?? [:]
            )
        }

        windowSyncServer.fitWindowHandler = { [weak self] req, width, height, hiDPI in
            guard let self else {
                return FitWindowResponse(
                    ok: false,
                    device: AppConfig.sanitizeDeviceName(req.device),
                    width: width,
                    height: height,
                    logicalWidth: hiDPI ? width / 2 : width,
                    logicalHeight: hiDPI ? height / 2 : height,
                    hiDPI: hiDPI,
                    saved: false,
                    slotName: AppConfig.sanitizeSlotName(req.slotName),
                    error: "unavailable",
                    detail: "coordinator unavailable"
                )
            }
            let applied = self.coordinator.applyWindowFit(
                device: req.device,
                width: width,
                height: height,
                hiDPI: hiDPI,
                save: req.save ?? false,
                slotName: req.slotName
            )
            return FitWindowResponse(
                ok: applied.ok,
                device: applied.device,
                width: applied.width,
                height: applied.height,
                logicalWidth: applied.logicalWidth,
                logicalHeight: applied.logicalHeight,
                hiDPI: applied.hiDPI,
                saved: applied.saved,
                slotName: applied.slotName,
                error: applied.errorCode?.rawValue,
                detail: applied.errorMessage
            )
        }
    }

    private func syncWindowSyncServerState() {
        let cfg = ConfigStore.shared.config
        if cfg.isWindowSyncEnabled {
            let port = UInt16(cfg.effectiveWindowSyncPort)
            let bindAll = cfg.shouldWindowSyncBindAll
            if !windowSyncServer.isRunning
                || windowSyncServer.boundPort != port
                || windowSyncServer.boundAllInterfaces != bindAll {
                windowSyncServer.start(port: port, bindAll: bindAll)
            }
        } else {
            // 无论当前是否已进入 .ready（含 .setup / .waiting 端口冲突态），关闭开关一律调用 stop() 释放监听
            windowSyncServer.stop()
        }
    }

    private func startHeartbeatTimer() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        timer.schedule(deadline: .now() + 3.0, repeating: 3.0, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // 向主线程发异步 ping（DispatchQueue.main 在 NSEventTrackingRunLoopMode 下仍会执行）
            DispatchQueue.main.async { [weak self] in
                self?.recordMainHeartbeatState()
            }
            let snap = self.heartbeatTracker.snapshot()
            // 主线程 15 秒内有响应且开启看门狗或存在待恢复项时写盘心跳；真卡死时停止更新心跳以便看门狗介入
            guard snap.shouldBeat, snap.pongAge < 15.0 else { return }
            Heartbeat.beat(Heartbeat.appURL, connected: snap.connected)
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func recordMainHeartbeatState() {
        let shouldBeat = ConfigStore.shared.config.shouldRunWatchdog
            || PhysicalDisplays.hasRetryablePending
            || BuiltInBrightnessController.hasPending
        heartbeatTracker.recordPong(connected: coordinator.connected, shouldBeat: shouldBeat)
    }

    /// 退出前异步收尾（先刷盘未提交设置、注销热键、关闭校准器与同步服务、恢复亮度/物理屏、移除虚拟屏、还原布局；
    /// 仅在确认所有物理屏与内建屏亮度均已安全恢复后才停用看门狗，绝不提前卸载兜底安全网）。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating { return .terminateNow }
        terminating = true
        settings.currentModel?.devices.flushPendingEdits()
        if let ref = restoreHotKeyRef {
            UnregisterEventHotKey(ref)
            restoreHotKeyRef = nil
        }
        if let ref = swapHotKeyRef {
            UnregisterEventHotKey(ref)
            swapHotKeyRef = nil
        }
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        revertHUD.hide()
        calibrator.close()
        windowSyncServer.stop()
        if let act = appActivity {
            ProcessInfo.processInfo.endActivity(act)
            appActivity = nil
        }
        var done = false
        let finish: @MainActor @Sendable () -> Void = {
            guard !done else { return }
            done = true
            let stillPending = PhysicalDisplays.hasRetryablePending || BuiltInBrightnessController.hasPending
            if stillPending {
                Log.info("⚠️ 退出时仍有未恢复的物理屏或内建屏暗屏标记，保留看门狗运行以便兜底恢复")
            } else {
                WatchdogAgent.stopForSession()
            }
            Log.info("退出 UUDisplay")
            Log.flushRepeatSummary()
            NSApp.terminate(nil)
        }
        coordinator.shutdown {
            DispatchQueue.main.async { finish() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { finish() }
        return .terminateCancel
    }

    /// 看门狗以 LaunchAgent 形式安装（KeepAlive）：仅当用户在设置里开启时安装，否则确保已卸载
    private func registerWatchdog() {
        guard Bundle.main.bundlePath.hasSuffix(".app") else {
            Log.info("非 .app 运行，跳过看门狗安装（可手动运行 --watchdog）")
            return
        }
        if ConfigStore.shared.config.shouldRunWatchdog {
            WatchdogAgent.ensureInstalled()
        } else {
            WatchdogAgent.uninstall()
        }
    }

    private func beatHeartbeatIfNeeded(force: Bool = false) {
        recordMainHeartbeatState()
        guard force
            || ConfigStore.shared.config.shouldRunWatchdog
            || PhysicalDisplays.hasRetryablePending
            || BuiltInBrightnessController.hasPending else { return }
        Heartbeat.beat(Heartbeat.appURL, connected: coordinator.connected)
    }

    /// 为 LSUIElement 应用补充标准主菜单，保证输入框/日志窗口的 ⌘C/⌘V/⌘X/⌘A/⌘Z 与 ⌘W/⌘, 快捷键可用
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let about = NSMenuItem(title: "关于 UU远程伴侣", action: #selector(menuShowAbout), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)
        appMenu.addItem(.separator())
        let prefs = NSMenuItem(title: "设置…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 UU远程伴侣", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let quit = NSMenuItem(title: "完全退出", action: #selector(menuQuitCompletely), keyEquivalent: "q")
        quit.target = self
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func menuShowAbout() { AboutPage.show() }
    @objc private func menuOpenSettings() { settings.show(pane: coordinator.preferredSettingsPane) }
    @objc private func menuQuitCompletely() {
        NSApp.terminate(nil)
    }

    /// 全局快捷键（Carbon 热键，无需任何权限）：
    /// - ⌃⌥⌘9 (id=1)：立即恢复所有屏幕与内建屏亮度
    /// - ⌃⌥⌘0 (id=2)：一键横竖屏互换（仅在当前有可互换活跃虚拟屏时执行）
    private func installHotkeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            guard let ctx, let event else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return noErr }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async {
                switch hotKeyID.id {
                case 1:
                    delegate.coordinator.restorePhysical()
                case 2:
                    if delegate.coordinator.canSwapOrientation {
                        delegate.coordinator.swapOrientation()
                    }
                default:
                    break
                }
            }
            return noErr
        }, 1, &spec, me, nil)

        let mods = UInt32(cmdKey | optionKey | controlKey)
        let restoreID = EventHotKeyID(signature: OSType(0x5555_4453), id: 1)  // 'UUDS' #1
        let errRestore = RegisterEventHotKey(UInt32(kVK_ANSI_9), mods, restoreID, GetApplicationEventTarget(), 0, &restoreHotKeyRef)
        Log.info(errRestore == noErr ? "已注册快捷键 ⌃⌥⌘9（立即恢复所有屏幕）" : "⚠️ 快捷键 ⌃⌥⌘9 注册失败 \(errRestore)")

        let swapID = EventHotKeyID(signature: OSType(0x5555_4453), id: 2)  // 'UUDS' #2
        let errSwap = RegisterEventHotKey(UInt32(kVK_ANSI_0), mods, swapID, GetApplicationEventTarget(), 0, &swapHotKeyRef)
        Log.info(errSwap == noErr ? "已注册快捷键 ⌃⌥⌘0（横竖屏互换）" : "⚠️ 快捷键 ⌃⌥⌘0 注册失败 \(errSwap)")
    }

    /// 自测：打开设置窗口，依次调用各面板展开与按钮回调，检查窗口尺寸与回调触发（不经过鼠标点击）
    private func selfTestSettings() {
        coordinator.display.shouldDisablePhysical = { [weak self] in self?.coordinator.physicalDisableAllowed ?? false }
        var steps: [(String, () -> Void, () -> String?)] = []
        var results: [String] = []
        var heights: [String: CGFloat] = [:]
        func m() -> SettingsModel { settings.currentModel! }
        func h() -> CGFloat { settings.currentWindow?.frame.height ?? 0 }
        var openedPermissions = false, openedTour = false, restored = false
        settings.openPermissions = { openedPermissions = true }
        settings.openTour = { openedTour = true }
        settings.restorePhysical = { restored = true }

        steps.append(("打开设置窗口", { self.settings.show() }, {
            heights["收起"] = h(); return h() > 200 ? nil : "窗口高度 \(h())" }))
        steps.append(("展开「控制端设置」", { m().toggle(.controller) }, {
            heights["设备"] = h(); return (m().expanded == .controller && h() > heights["收起"]! + 300) ? nil : "expanded=\(String(describing: m().expanded)) 高度=\(h())" }))
        steps.append(("再点一次收起", { m().toggle(.controller) }, {
            (m().expanded == nil && abs(h() - heights["收起"]!) < 2) ? nil : "高度=\(h())" }))
        steps.append(("展开「设置被控端」", { m().toggle(.controlled) }, {
            (m().expanded == .controlled && h() > heights["收起"]! + 150) ? nil : "高度=\(h())" }))
        steps.append(("「立即恢复所有屏幕」按钮", { m().restorePhysical?() }, { restored ? nil : "未调用" }))
        steps.append(("「权限设置」按钮", { m().openPermissions?() }, { openedPermissions ? nil : "未调用" }))
        steps.append(("「功能介绍」按钮", { m().openTour?() }, { openedTour ? nil : "未调用" }))

        var i = 0
        func next() {
            guard i < steps.count else {
                Log.info("—— 设置窗口自测完成：\(results.filter { $0.hasPrefix("✅") }.count)/\(steps.count) 通过")
                results.forEach { Log.info($0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
                return
            }
            let (name, act, check) = steps[i]
            act()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let r = check()
                results.append(r == nil ? "✅ \(name)" : "❌ \(name)：\(r!)")
                i += 1
                next()
            }
        }
        next()
    }

    private func stress(rounds: Int) {
        coordinator.display.shouldDisablePhysical = { [weak self] in self?.coordinator.physicalDisableAllowed ?? false }
        coordinator.display.isRemoteSessionActive = { [weak self] in self?.coordinator.connected ?? false }
        coordinator.display.recoverIfNeeded()
        let devices = ["iPad Air", "OPPO Pad 3 Pro", "iPhone 17", "OPPO Reno13 Pro", "M1"]
        let slow = ProcessInfo.processInfo.environment["UUDISPLAY_STRESS_SLOW"] == "1"
        func hold(_ r: ClosedRange<Double>) -> Double { slow ? Double.random(in: 2.5...5) : Double.random(in: r) }
        var t = 0.0
        for r in 1...rounds {
            let a = devices.randomElement()!
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                Log.info("—— 压测第 \(r)/\(rounds) 轮：连入 \(a)")
                self?.coordinator.simulatedName = a
                self?.coordinator.handleConnect()
            }
            t += hold(0.3...4)
            if Bool.random() {
                let b = devices.randomElement()!
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                    Log.info("—— 换设备为 \(b)")
                    self?.coordinator.simulatedName = b
                    self?.coordinator.handleConnect()
                }
                t += hold(0.3...3)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                Log.info("—— 断开")
                self?.coordinator.simulatedName = nil
                self?.coordinator.handleDisconnect()
            }
            t += hold(0.3...6)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + t + 1) {
            Log.info("—— 压测结束，退出")
            NSApp.terminate(nil)
        }
    }

    private func simulate(name: String, seconds: Double) {
        coordinator.display.shouldDisablePhysical = { [weak self] in self?.coordinator.physicalDisableAllowed ?? false }
        coordinator.display.isRemoteSessionActive = { [weak self] in self?.coordinator.connected ?? false }
        coordinator.display.recoverIfNeeded()
        let names = name.components(separatedBy: ">")
        Log.info("模拟连入：\(name)，\(Int(seconds)) 秒后断开")
        coordinator.simulatedName = names[0]
        coordinator.handleConnect()
        if names.count > 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.coordinator.simulatedName = names[1]
                self?.coordinator.handleConnect()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.coordinator.simulatedName = nil
            self?.coordinator.handleDisconnect()
            Log.info("模拟断开完成")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NSApp.terminate(nil) }
        }
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
