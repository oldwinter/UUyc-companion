// 设置窗口（上中下结构）
// 上：顶部运行状态 + 主机显示形态条 + 工作原理图「控制端 ⇢ 被控 Mac ⇢ 兜底」
// 中：立即恢复所有屏幕 / 权限设置 / 诊断 / 功能导览 / 快速上手
// 下：版本号 / 关于本应用 / 完全退出
import AppKit
import ServiceManagement
import SwiftUI
import SystemSettingsKit

final class SettingsModel: ObservableObject {
    @Published var expanded: SettingsPane?
    @Published var autoVirtual: Bool
    @Published var disablePhysical: Bool
    @Published var allowDisableBuiltIn: Bool
    @Published var dimBuiltInDisplay: Bool
    @Published var rememberLastResolution: Bool
    @Published var disconnectGraceSeconds: Int
    @Published var fallbackToLastOnUnknown: Bool
    @Published var unknownFallbackSelection: String = "spec:\(VirtualDisplaySpec.recommended1080p2x.id)"
    @Published var showCompactSpecInMenuBar: Bool = false
    @Published var launchAtLogin = false
    @Published var loginError: String?
    @Published var watchdogEnabled: Bool
    @Published var watchdogRunning = false
    @Published var physicalOff = false
    @Published var builtInDimmed = false
    @Published var builtInRecoveryRequired = false
    @Published var isWedged = false
    @Published var axGranted = false
    @Published var hasConflict = false
    @Published var savedHint = false
    @Published var quickStartShown = false
    @Published var keepWarmDevice = ""
    @Published var keepWarmSelection = ""
    @Published var showHeadlessPhysicalOption = false
    @Published var hostProfile: HostDisplayProfile
    @Published var windowSyncEnabled: Bool
    @Published var windowSyncBindAll: Bool
    @Published var windowSyncPort: Int
    @Published var windowSyncRunning = false
    @Published var windowSyncError: String?
    @Published var detectedHostAddresses: [DetectedHostAddress] = []
    @Published var selectedSyncHostIP: String = ""
    @Published var lastWindowSyncEvent: WindowSyncLastEvent? = nil
    @Published var syncActionHint: String?
    @Published var syncActionHintIsError = false
    @Published var connected = false
    @Published var activeControllerName: String? = nil
    @Published var liveDisplay: LiveDisplaySnapshot? = nil
    @Published var activeVirtualConfig: DeviceConfig? = nil
    @Published var isManualOverride = false

    let devices: WizardModel
    var onConfigChanged: (() -> Void)?
    var onConfigChangedWithDevices: ((Set<String>) -> Void)?
    var onPaneChanged: ((SettingsPane?) -> Void)?
    var onWatchdogEnabled: (() -> Void)?
    var setDisablePhysical: ((Bool) -> Bool)?
    var setAllowDisableBuiltIn: ((Bool) -> Bool)?
    var setDimBuiltInDisplay: ((Bool) -> Bool)?
    var setPaused: ((Bool) -> Bool)?
    var restorePhysical: (() -> Void)?
    var clearBuiltInAlert: (() -> Bool)?
    var isWedgedProvider: (() -> Bool)?
    var liveSessionProvider: (() -> (connected: Bool, controllerName: String?, activeVirtual: DeviceConfig?, isManualOverride: Bool, liveDisplay: LiveDisplaySnapshot?))?
    var upgradeCurrentTo2xHiDPI: (() -> Void)?
    var openPermissions: (() -> Void)?
    var openDiagnostics: (() -> Void)?
    var openTour: (() -> Void)?
    weak var windowSyncServer: WindowSyncServer?
    var onWindowSyncConfigChanged: (() -> Void)?
    private var timer: Timer?
    private var savedHintWorkItem: DispatchWorkItem?
    private var syncHintWorkItem: DispatchWorkItem?
    private let injectedStore: ConfigStore?
    private var store: ConfigStore { injectedStore ?? ConfigStore.shared }

    init(forRenderSample: Bool = false, store: ConfigStore? = nil) {
        self.injectedStore = store
        if forRenderSample {
            autoVirtual = true
            disablePhysical = true
            allowDisableBuiltIn = false
            dimBuiltInDisplay = true
            rememberLastResolution = true
            disconnectGraceSeconds = 8
            fallbackToLastOnUnknown = true
            unknownFallbackSelection = "spec:\(VirtualDisplaySpec.recommended1080p2x.id)"
            showCompactSpecInMenuBar = false
            launchAtLogin = true
            watchdogEnabled = true
            watchdogRunning = true
            physicalOff = false
            builtInDimmed = false
            builtInRecoveryRequired = false
            axGranted = true
            keepWarmDevice = ""
            keepWarmSelection = ""
            hostProfile = HostDisplayProfile(
                formFactor: .laptopWithBuiltIn,
                builtInIDs: [1],
                externalPhysicalIDs: [],
                headlessPlaceholderIDs: [],
                virtualIDs: [],
                hasLaptopHardware: true
            )
            windowSyncEnabled = true
            windowSyncBindAll = true
            windowSyncPort = 18421
            windowSyncRunning = true
            windowSyncError = nil
            detectedHostAddresses = [
                DetectedHostAddress(interfaceName: "en0", ip: "192.168.1.88", kind: .lan),
                DetectedHostAddress(interfaceName: "utun4", ip: "100.88.12.34", kind: .tailscale),
            ]
            selectedSyncHostIP = "192.168.1.88"
            lastWindowSyncEvent = WindowSyncLastEvent(
                timestamp: Date().addingTimeInterval(-90),
                deviceName: "home win11",
                width: 3840,
                height: 2160,
                hiDPI: true,
                slotName: "全屏"
            )
            connected = true
            activeControllerName = "Windows 办公本"
            liveDisplay = LiveDisplaySnapshot(
                displayID: 11,
                pixelWidth: 1920,
                pixelHeight: 1080,
                logicalWidth: 1920,
                logicalHeight: 1080,
                refreshRate: 60,
                isMain: true,
                isActive: true,
                isAsleep: false,
                isVirtual: false,
                isBuiltIn: false,
                isHeadlessPlaceholder: true,
                vendor: PhysicalDisplays.headlessVendorID,
                model: PhysicalDisplays.headlessModelID,
                serial: 0,
                availableHiDPIModeCount: 0
            )
            activeVirtualConfig = nil
            isManualOverride = false
            devices = WizardModel(forRenderSample: true, store: store)
            return
        }

        let activeStore = store ?? ConfigStore.shared
        let cfg = activeStore.config
        autoVirtual = !cfg.paused
        disablePhysical = cfg.shouldDisablePhysical
        allowDisableBuiltIn = cfg.shouldAllowDisableBuiltIn
        dimBuiltInDisplay = cfg.shouldDimBuiltInDisplay
        rememberLastResolution = cfg.shouldRememberLastResolution
        disconnectGraceSeconds = cfg.effectiveDisconnectGraceSeconds
        fallbackToLastOnUnknown = cfg.shouldFallbackToLastOnUnknown
        unknownFallbackSelection = SettingsModel.encodeUnknownFallbackSelection(cfg.effectiveUnknownFallbackSpec)
        showCompactSpecInMenuBar = cfg.shouldShowCompactSpecInMenuBar
        launchAtLogin = SMAppService.mainApp.status == .enabled
        watchdogEnabled = cfg.shouldRunWatchdog
        watchdogRunning = Watchdog.isRunning
        physicalOff = PhysicalDisplays.hasRetryablePending
        builtInDimmed = BuiltInBrightnessController.hasPending
        builtInRecoveryRequired = PhysicalDisplays.hasBuiltInRecoveryAlert
        axGranted = UUReader.isTrusted
        keepWarmDevice = cfg.keepWarmDevice ?? ""
        keepWarmSelection = SettingsModel.encodeKeepWarmSelection(device: cfg.keepWarmDevice, spec: cfg.keepWarmSpec)
        hostProfile = PhysicalDisplays.currentHostProfile()
        windowSyncEnabled = cfg.isWindowSyncEnabled
        windowSyncBindAll = cfg.shouldWindowSyncBindAll
        windowSyncPort = cfg.effectiveWindowSyncPort
        let addrs = NetworkAddressDetector.detectHostIPv4Addresses()
        detectedHostAddresses = addrs
        selectedSyncHostIP = addrs.first?.ip ?? ""
        devices = WizardModel(store: activeStore)
        devices.onSavedDevices = { [weak self] changed in self?.devicesSaved(changedDevices: changed) }
        devices.onSaveFailed = { [weak self] in self?.devicesSaveFailed() }
    }

    var keepWarmCandidates: [DeviceConfig] {
        devices.rows.filter { $0.shouldApplyStaticResolution }
    }

    var isHeadlessHost: Bool {
        hostProfile.formFactor == .headless
    }

    var keepWarmSummaryText: String? {
        if keepWarmSelection.hasPrefix("spec:") {
            let specID = String(keepWarmSelection.dropFirst("spec:".count))
            if let spec = VirtualDisplaySpec.builtInDesktopSpecs.first(where: { $0.id == specID }) {
                return "\(spec.title) · \(spec.displaySummary)"
            }
        }
        if keepWarmSelection == "custom-spec", let spec = store.config.keepWarmSpec, spec.hasValidSize {
            return "\(spec.title) · \(spec.displaySummary)"
        }
        if keepWarmSelection.hasPrefix("dev:") {
            let name = String(keepWarmSelection.dropFirst("dev:".count))
            if let dev = keepWarmCandidates.first(where: { $0.name == name }) {
                return "\(dev.name) · \(dev.displaySummary)"
            }
            return name
        }
        return nil
    }

    var effectiveSyncHostAddress: String {
        if !windowSyncBindAll { return "127.0.0.1" }
        if !selectedSyncHostIP.isEmpty { return selectedSyncHostIP }
        if let first = detectedHostAddresses.first?.ip { return first }
        return "<被控Mac的局域网或Tailscale-IP>"
    }

    var lastWindowSyncSummary: String? {
        guard let ev = lastWindowSyncEvent else { return nil }
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return "最近同步 \(df.string(from: ev.timestamp)) · \(ev.summaryText)"
    }

    static func encodeKeepWarmSelection(device: String?, spec: VirtualDisplaySpec?) -> String {
        if let dev = device, !dev.isEmpty {
            return "dev:\(dev)"
        }
        if let spec, spec.hasValidSize {
            if let matched = VirtualDisplaySpec.builtInDesktopSpecs.first(where: {
                $0.width == spec.width && $0.height == spec.height && $0.hiDPI == spec.hiDPI
            }) {
                return "spec:\(matched.id)"
            }
            return "custom-spec"
        }
        return ""
    }

    static func encodeUnknownFallbackSelection(_ spec: VirtualDisplaySpec?) -> String {
        guard let spec, spec.hasValidSize else { return "last-used" }
        if let matched = VirtualDisplaySpec.builtInDesktopSpecs.first(where: {
            $0.width == spec.width && $0.height == spec.height && $0.hiDPI == spec.hiDPI
        }) {
            return "spec:\(matched.id)"
        }
        return "custom-spec"
    }

    var supportsBuiltInControls: Bool {
        hostProfile.supportsBuiltInControls
    }

    var fallbackAvailable: Bool {
        autoVirtual && (disablePhysical || dimBuiltInDisplay)
    }

    var canRestoreNow: Bool {
        physicalOff || builtInDimmed || builtInRecoveryRequired || isWedged
    }

    var canUpgradeCurrentTo2xHiDPI: Bool {
        guard connected, autoVirtual, !isWedged, !builtInRecoveryRequired else { return false }
        if let vc = activeVirtualConfig {
            guard !vc.hiDPI else { return false }
            let targetW = vc.logicalSize.width * 2
            let targetH = vc.logicalSize.height * 2
            return DeviceConfig.validSize.contains(targetW) && DeviceConfig.validSize.contains(targetH)
        }
        return liveDisplay?.canUpgradeTo2xHiDPI ?? false
    }

    var upgrade2xButtonHelpText: String {
        if let vc = activeVirtualConfig, !vc.hiDPI {
            let ls = vc.logicalSize
            return "保持显示大小 \(ls.width)×\(ls.height) 不变，原地切换为 \(ls.width * 2)×\(ls.height * 2) 2x 高清虚拟屏"
        }
        if let live = liveDisplay, let up = live.upgraded2xPixels {
            return "保持显示大小 \(live.logicalWidth)×\(live.logicalHeight) 不变，原地切换为 \(up.width)×\(up.height) 2x 高清虚拟屏"
        }
        return "保持当前显示大小不变，原地切换为 2x 高清虚拟屏"
    }

    var headerStatusText: String {
        if builtInRecoveryRequired { return "⚠️ 内建屏无法软恢复（1001）：请合盖 2–3 秒再开盖或重启 Mac" }
        if isWedged { return "⛔️ 显示配置异常保护中 · 点下方「立即恢复所有屏幕」(⌃⌥⌘9) 解除并重试" }
        if !axGranted { return "未授予辅助功能权限，暂无法自动识别控制端设备" }
        if !autoVirtual { return "自动准备虚拟屏已暂停" }
        if connected {
            let who = activeControllerName ?? "未知设备"
            if let live = liveDisplay {
                return "\(who) 已连接 · \(live.displaySummary)"
            }
            if let vc = activeVirtualConfig {
                return "\(who) 已连接 · \(vc.displaySummary)"
            }
            return "\(who) 已连接 · 使用当前屏幕"
        }
        if physicalOff { return "当前处于仅虚拟屏模式 · 按 ⌃⌥⌘9 可立即恢复所有屏幕" }
        if builtInDimmed { return "内建屏隐私暗屏中 · 按 ⌃⌥⌘9 可立即恢复亮度" }
        if let warmSummary = keepWarmSummaryText { return "待机保活已启用：\(warmSummary)" }
        if let live = liveDisplay {
            return "待机运行中 · 当前屏幕 \(live.displaySummary)"
        }
        return "待机运行中 · 连入设备后将自动匹配虚拟屏"
    }

    func start() {
        refresh()
        checkConflictAsync()
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 0.4
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        devices.flushPendingEdits()
        timer?.invalidate()
        timer = nil
        savedHintWorkItem?.cancel()
        savedHintWorkItem = nil
        syncHintWorkItem?.cancel()
        syncHintWorkItem = nil
    }

    private func checkConflictAsync() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let conflict = Diagnostics.hasConflictingAdapter()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.hasConflict != conflict else { return }
                self.hasConflict = conflict
            }
        }
    }

    func refresh() {
        let cfg = store.config
        if autoVirtual != !cfg.paused { autoVirtual = !cfg.paused }
        if disablePhysical != cfg.shouldDisablePhysical { disablePhysical = cfg.shouldDisablePhysical }
        if allowDisableBuiltIn != cfg.shouldAllowDisableBuiltIn { allowDisableBuiltIn = cfg.shouldAllowDisableBuiltIn }
        if dimBuiltInDisplay != cfg.shouldDimBuiltInDisplay { dimBuiltInDisplay = cfg.shouldDimBuiltInDisplay }
        if rememberLastResolution != cfg.shouldRememberLastResolution { rememberLastResolution = cfg.shouldRememberLastResolution }
        if disconnectGraceSeconds != cfg.effectiveDisconnectGraceSeconds { disconnectGraceSeconds = cfg.effectiveDisconnectGraceSeconds }
        if fallbackToLastOnUnknown != cfg.shouldFallbackToLastOnUnknown { fallbackToLastOnUnknown = cfg.shouldFallbackToLastOnUnknown }
        let encodedUnknown = SettingsModel.encodeUnknownFallbackSelection(cfg.effectiveUnknownFallbackSpec)
        if unknownFallbackSelection != encodedUnknown { unknownFallbackSelection = encodedUnknown }
        if showCompactSpecInMenuBar != cfg.shouldShowCompactSpecInMenuBar { showCompactSpecInMenuBar = cfg.shouldShowCompactSpecInMenuBar }
        let warm = cfg.keepWarmDevice ?? ""
        if keepWarmDevice != warm { keepWarmDevice = warm }
        let encodedWarm = SettingsModel.encodeKeepWarmSelection(device: cfg.keepWarmDevice, spec: cfg.keepWarmSpec)
        if keepWarmSelection != encodedWarm { keepWarmSelection = encodedWarm }
        if watchdogEnabled != cfg.shouldRunWatchdog { watchdogEnabled = cfg.shouldRunWatchdog }
        if windowSyncEnabled != cfg.isWindowSyncEnabled { windowSyncEnabled = cfg.isWindowSyncEnabled }
        if windowSyncBindAll != cfg.shouldWindowSyncBindAll { windowSyncBindAll = cfg.shouldWindowSyncBindAll }
        let effectivePort = Int(windowSyncServer?.boundPort ?? UInt16(cfg.effectiveWindowSyncPort))
        if windowSyncPort != effectivePort { windowSyncPort = effectivePort }
        let lastEvent = windowSyncServer?.lastSyncEvent
        if lastWindowSyncEvent != lastEvent { lastWindowSyncEvent = lastEvent }
        refreshDetectedHostAddresses()

        let running = Watchdog.isRunning
        if running != watchdogRunning { watchdogRunning = running }
        let off = PhysicalDisplays.hasRetryablePending
        if off != physicalOff { physicalOff = off }
        let dimmed = BuiltInBrightnessController.hasPending
        if dimmed != builtInDimmed { builtInDimmed = dimmed }
        let alert = PhysicalDisplays.hasBuiltInRecoveryAlert
        if alert != builtInRecoveryRequired { builtInRecoveryRequired = alert }
        let wedgedNow = isWedgedProvider?() ?? false
        if wedgedNow != isWedged { isWedged = wedgedNow }
        let login = SMAppService.mainApp.status == .enabled
        if login != launchAtLogin { launchAtLogin = login }
        let ax = UUReader.isTrusted
        if ax != axGranted {
            axGranted = ax
            devices.trusted = ax
        }
        let profile = PhysicalDisplays.currentHostProfile()
        if profile != hostProfile { hostProfile = profile }
        let syncUp = windowSyncServer?.isRunning ?? false
        if syncUp != windowSyncRunning { windowSyncRunning = syncUp }
        let syncErr = windowSyncServer?.lastError
        if syncErr != windowSyncError { windowSyncError = syncErr }
        if let session = liveSessionProvider?() {
            if connected != session.connected { connected = session.connected }
            if activeControllerName != session.controllerName { activeControllerName = session.controllerName }
            if activeVirtualConfig != session.activeVirtual { activeVirtualConfig = session.activeVirtual }
            if isManualOverride != session.isManualOverride { isManualOverride = session.isManualOverride }
            if liveDisplay != session.liveDisplay { liveDisplay = session.liveDisplay }
            devices.updateLiveContext(controllerName: session.controllerName, liveDisplay: session.liveDisplay)
        } else {
            let live = PhysicalDisplays.activePrimaryDisplaySnapshot()
            if liveDisplay != live { liveDisplay = live }
            devices.updateLiveContext(controllerName: activeControllerName, liveDisplay: live)
        }
        devices.reloadMetadataFromStore()
    }

    func toggle(_ pane: SettingsPane) {
        if pane == .fallback && !fallbackAvailable { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.88)) {
            expanded = expanded == pane ? nil : pane
        }
        onPaneChanged?(expanded)
    }

    private func clearSavedHint() {
        savedHintWorkItem?.cancel()
        savedHintWorkItem = nil
        savedHint = false
    }

    private func clearSyncErrorHintIfNeeded() {
        if syncActionHintIsError {
            syncHintWorkItem?.cancel()
            syncHintWorkItem = nil
            syncActionHint = nil
            syncActionHintIsError = false
        }
    }

    func devicesSaved(changedDevices: Set<String> = []) {
        clearSavedHint()
        let stillValid = keepWarmDevice.isEmpty || store.config.devices.contains {
            $0.name == keepWarmDevice && $0.shouldApplyStaticResolution
        }
        var keepWarmUpdateOK = true
        if !stillValid && store.config.keepWarmDevice != nil {
            keepWarmUpdateOK = store.update { $0.keepWarmDevice = nil }
        }
        keepWarmDevice = store.config.keepWarmDevice ?? ""
        keepWarmSelection = SettingsModel.encodeKeepWarmSelection(device: store.config.keepWarmDevice, spec: store.config.keepWarmSpec)
        // 设备变更已持久化提交，无论附属 keepWarm 清理是否成功都必须立即发出变更通知
        if let handler = onConfigChangedWithDevices {
            handler(changedDevices)
        } else {
            onConfigChanged?()
        }
        guard keepWarmUpdateOK else {
            showSyncHint("⚠️ 保存配置失败，已恢复原设置", isError: true)
            return
        }
        clearSyncErrorHintIfNeeded()
        savedHint = true
        let work = DispatchWorkItem { [weak self] in
            self?.savedHint = false
            self?.savedHintWorkItem = nil
        }
        savedHintWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    func devicesSaveFailed() {
        clearSavedHint()
    }

    @discardableResult
    private func persistSetting(
        _ mutate: (inout AppConfig) -> Void,
        syncLocal: () -> Void,
        failureLogPrefix: String,
        onSuccess: () -> Void
    ) -> Bool {
        let ok = store.update(mutate)
        syncLocal()
        if ok {
            clearSyncErrorHintIfNeeded()
            onSuccess()
        } else {
            Log.info("❌ \(failureLogPrefix)（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            showSyncHint("⚠️ 保存配置失败，已恢复原设置", isError: true)
        }
        return ok
    }

    func setKeepWarmSelection(_ selection: String) {
        let nextDevice: String?
        let nextSpec: VirtualDisplaySpec?
        if selection.isEmpty {
            nextDevice = nil
            nextSpec = nil
        } else if selection.hasPrefix("spec:") {
            let specID = String(selection.dropFirst("spec:".count))
            nextDevice = nil
            nextSpec = VirtualDisplaySpec.builtInDesktopSpecs.first(where: { $0.id == specID })
                ?? VirtualDisplaySpec.recommended1080p2x
        } else if selection == "custom-spec" {
            nextDevice = nil
            nextSpec = store.config.keepWarmSpec
        } else if selection.hasPrefix("dev:") {
            nextDevice = String(selection.dropFirst("dev:".count))
            nextSpec = nil
        } else {
            nextDevice = selection
            nextSpec = nil
        }
        persistSetting(
            {
                $0.keepWarmDevice = nextDevice
                $0.keepWarmSpec = nextSpec
            },
            syncLocal: {
                keepWarmDevice = store.config.keepWarmDevice ?? ""
                keepWarmSelection = SettingsModel.encodeKeepWarmSelection(
                    device: store.config.keepWarmDevice,
                    spec: store.config.keepWarmSpec
                )
            },
            failureLogPrefix: "保存空闲保活设置失败",
            onSuccess: {
                Log.info("设置：空闲时保持虚拟屏就绪 → \(keepWarmSummaryText ?? "关")")
                onConfigChanged?()
            }
        )
    }

    func enableHeadlessRecommendedKeepWarm() {
        setKeepWarmSelection("spec:\(VirtualDisplaySpec.recommended1080p2x.id)")
    }

    func setKeepWarmDevice(_ name: String) {
        setKeepWarmSelection(name.isEmpty ? "" : "dev:\(name)")
    }

    func toggleShowCompactSpecInMenuBar(_ on: Bool) {
        persistSetting(
            { $0.showCompactSpecInMenuBar = on },
            syncLocal: { showCompactSpecInMenuBar = store.config.shouldShowCompactSpecInMenuBar },
            failureLogPrefix: "保存菜单栏紧凑规格显示设置失败",
            onSuccess: {
                Log.info("设置：菜单栏显示紧凑规格 → \(on ? "开" : "关")")
                onConfigChanged?()
            }
        )
    }

    func refreshDetectedHostAddresses() {
        let fresh = NetworkAddressDetector.detectHostIPv4Addresses()
        if detectedHostAddresses != fresh {
            detectedHostAddresses = fresh
        }
        if fresh.isEmpty {
            selectedSyncHostIP = ""
        } else if !fresh.contains(where: { $0.ip == selectedSyncHostIP }) {
            selectedSyncHostIP = fresh[0].ip
        }
    }

    func toggleLaunchAtLogin(_ on: Bool) {
        loginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = "开机启动没有设置成功：\(error.localizedDescription)。请先把本应用放进「应用程序」文件夹，再试一次。"
            Log.info("⚠️ 开机启动设置失败：\(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func toggleAutoVirtual(_ on: Bool) {
        let ok = setPaused?(!on) ?? false
        autoVirtual = !store.config.paused
        if ok {
            clearSyncErrorHintIfNeeded()
            Log.info("设置：自动启动虚拟屏 → \(on ? "开" : "关")")
        } else {
            showSyncHint("⚠️ 保存配置失败，已恢复原设置", isError: true)
        }
        if !fallbackAvailable && expanded == .fallback {
            withAnimation { expanded = nil }
            onPaneChanged?(nil)
        }
    }

    func toggleRememberLastResolution(_ on: Bool) {
        persistSetting(
            { $0.rememberLastResolution = on },
            syncLocal: { rememberLastResolution = store.config.shouldRememberLastResolution },
            failureLogPrefix: "保存自动记住分辨率设置失败",
            onSuccess: {
                Log.info("设置：自动记住各设备上次分辨率 → \(on ? "开" : "关")")
                onConfigChanged?()
            }
        )
    }

    func setDisconnectGraceSeconds(_ seconds: Int) {
        persistSetting(
            { $0.disconnectGraceSeconds = seconds },
            syncLocal: { disconnectGraceSeconds = store.config.effectiveDisconnectGraceSeconds },
            failureLogPrefix: "保存断线宽限期设置失败",
            onSuccess: {
                Log.info("设置：断线虚拟屏复用宽限期 → \(seconds) 秒")
            }
        )
    }

    func toggleFallbackToLastOnUnknown(_ on: Bool) {
        persistSetting(
            { cfg in
                cfg.fallbackToLastOnUnknown = on
                if on && cfg.unknownDeviceFallbackSpec == nil {
                    cfg.unknownDeviceFallbackSpec = .recommended1080p2x
                }
            },
            syncLocal: {
                fallbackToLastOnUnknown = store.config.shouldFallbackToLastOnUnknown
                unknownFallbackSelection = SettingsModel.encodeUnknownFallbackSelection(store.config.effectiveUnknownFallbackSpec)
            },
            failureLogPrefix: "保存未知设备容错回退设置失败",
            onSuccess: {
                Log.info("设置：未读到控制端名时兜底回退 → \(on ? "开" : "关")")
            }
        )
    }

    func setUnknownFallbackSelection(_ selection: String) {
        let nextSpec: VirtualDisplaySpec?
        if selection == "last-used" {
            nextSpec = nil
        } else if selection.hasPrefix("spec:") {
            let specID = String(selection.dropFirst("spec:".count))
            nextSpec = VirtualDisplaySpec.builtInDesktopSpecs.first(where: { $0.id == specID })
                ?? VirtualDisplaySpec.recommended1080p2x
        } else if selection == "custom-spec" {
            nextSpec = store.config.unknownDeviceFallbackSpec
        } else {
            nextSpec = .recommended1080p2x
        }
        persistSetting(
            { $0.unknownDeviceFallbackSpec = nextSpec },
            syncLocal: {
                unknownFallbackSelection = SettingsModel.encodeUnknownFallbackSelection(store.config.effectiveUnknownFallbackSpec)
            },
            failureLogPrefix: "保存未识别设备兜底规格失败",
            onSuccess: {
                Log.info("设置：未识别控制端兜底规格 → \(nextSpec?.displaySummary ?? "沿用最近一次规格")")
            }
        )
    }

    func toggleDimBuiltInDisplay(_ on: Bool) {
        let ok = setDimBuiltInDisplay?(on) ?? false
        dimBuiltInDisplay = store.config.shouldDimBuiltInDisplay
        if ok {
            clearSyncErrorHintIfNeeded()
        } else {
            showSyncHint("⚠️ 保存配置失败，已恢复原设置", isError: true)
        }
        if !fallbackAvailable && expanded == .fallback {
            withAnimation { expanded = nil }
            onPaneChanged?(nil)
        }
    }

    func toggleDisablePhysical(_ on: Bool) {
        let ok = setDisablePhysical?(on) ?? false
        disablePhysical = store.config.shouldDisablePhysical
        if ok {
            clearSyncErrorHintIfNeeded()
            Log.info("设置：自动软关闭物理屏 → \(on ? "开" : "关")")
        } else {
            showSyncHint("⚠️ 保存配置失败，已恢复原设置", isError: true)
        }
        if !fallbackAvailable && expanded == .fallback {
            withAnimation { expanded = nil }
            onPaneChanged?(nil)
        }
    }

    func toggleAllowDisableBuiltIn(_ on: Bool) {
        let ok = setAllowDisableBuiltIn?(on) ?? false
        allowDisableBuiltIn = store.config.shouldAllowDisableBuiltIn
        if ok {
            clearSyncErrorHintIfNeeded()
        } else {
            showSyncHint("⚠️ 保存配置失败，已恢复原设置", isError: true)
        }
    }

    func toggleWindowSyncEnabled(_ on: Bool) {
        persistSetting(
            { $0.windowSyncEnabled = on },
            syncLocal: { windowSyncEnabled = store.config.isWindowSyncEnabled },
            failureLogPrefix: "保存窗口同步服务开关失败",
            onSuccess: {
                Log.info("设置：窗口尺寸同步服务 → \(on ? "开" : "关")")
                onWindowSyncConfigChanged?()
            }
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.refresh() }
    }

    func toggleWindowSyncBindAll(_ on: Bool) {
        persistSetting(
            { $0.windowSyncBindAll = on },
            syncLocal: { windowSyncBindAll = store.config.shouldWindowSyncBindAll },
            failureLogPrefix: "保存窗口同步监听地址设置失败",
            onSuccess: {
                Log.info("设置：允许局域网/Tailscale 访问窗口同步服务 → \(on ? "开 (0.0.0.0)" : "关 (仅 127.0.0.1)")")
                onWindowSyncConfigChanged?()
            }
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.refresh() }
    }

    func copyWindowSyncToken() {
        let token = windowSyncServer?.token ?? WindowSyncTokenStore.loadOrCreate()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
        showSyncHint("已复制 Bearer Token 到剪贴板（切勿公开分享）")
    }

    func resetWindowSyncToken() {
        let updated: String?
        if let server = windowSyncServer {
            updated = server.resetToken()
        } else {
            updated = WindowSyncTokenStore.reset()
        }
        if updated != nil {
            showSyncHint("已重新生成 Bearer Token，旧客户端需更新 Token")
        } else {
            showSyncHint("⚠️ 重置 Token 落盘失败，已保留原 Token 不变", isError: true)
        }
    }

    func copyClientSyncCommand() {
        let host = effectiveSyncHostAddress
        let cmd = """
        # 先将剪贴板复制的 Token 写入环境变量 UUYC_SYNC_TOKEN
        # Windows (PowerShell):
        #   $env:UUYC_SYNC_TOKEN="<Token>"; .\\clients\\windows\\uuyc-window-sync.ps1 -TargetUrl "http://\(host):\(windowSyncPort)" -Save -Watch
        # macOS (Terminal):
        #   export UUYC_SYNC_TOKEN="<Token>"; "/Applications/UUyc companion.app/Contents/MacOS/UUDisplay" --sync-window-to "http://\(host):\(windowSyncPort)" --save --watch
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        let suffix = (windowSyncBindAll && !selectedSyncHostIP.isEmpty) ? "（已自动填入 \(host)）" : ""
        showSyncHint("已复制 Windows / macOS 控制端同步命令\(suffix)")
    }

    private func showSyncHint(_ text: String, isError: Bool = false) {
        if isError {
            clearSavedHint()
        }
        syncHintWorkItem?.cancel()
        syncActionHintIsError = isError
        syncActionHint = text
        let work = DispatchWorkItem { [weak self] in
            if self?.syncActionHint == text {
                self?.syncActionHint = nil
                self?.syncActionHintIsError = false
            }
            self?.syncHintWorkItem = nil
        }
        syncHintWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    func toggleWatchdog(_ on: Bool) {
        guard persistSetting(
            { $0.watchdogEnabled = on },
            syncLocal: { watchdogEnabled = store.config.shouldRunWatchdog },
            failureLogPrefix: "保存看门狗开关失败",
            onSuccess: {
                Log.info("设置：看门狗 → \(on ? "开" : "关")")
                if on {
                    onWatchdogEnabled?()
                    WatchdogAgent.ensureInstalled()
                } else {
                    WatchdogAgent.uninstall()
                }
            }
        ) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
    }

    func clearBuiltInRecoveryAlertAction() {
        let ok = clearBuiltInAlert?() ?? false
        if ok {
            clearSyncErrorHintIfNeeded()
            builtInRecoveryRequired = false
        } else {
            showSyncHint("⚠️ 清理内建屏恢复告警失败，请检查目录写入权限", isError: true)
        }
        refresh()
    }

    func showAbout() { AboutPage.show() }

    func quitCompletely() {
        Log.info("完全退出：由退出流程完成显示恢复后再停止看门狗")
        NSApp.terminate(nil)
    }
}

// MARK: - 快捷键示意图（⌃ ⌥ ⌘ 9 四个键）

private struct HotkeyCap: View {
    let symbol: String
    var name: String? = nil

    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(Color.accentColor)
            .shadow(color: .black.opacity(0.18), radius: 1, y: 2)
            .overlay(
                VStack(spacing: 2) {
                    Text(symbol).font(.system(size: name == nil ? 28 : 24, weight: .semibold))
                    if let name { Text(name).font(.system(size: 11, weight: .medium)) }
                }
                .foregroundStyle(.white)
            )
            .frame(width: name == nil ? 64 : 78, height: 64)
    }
}

struct HotkeyKeysView: View {
    var body: some View {
        HStack(spacing: 10) {
            HotkeyCap(symbol: "⌃", name: "control")
            plus
            HotkeyCap(symbol: "⌥", name: "option")
            plus
            HotkeyCap(symbol: "⌘", name: "command")
            plus
            HotkeyCap(symbol: "9")
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("快捷键：同时按下 control、option、command 和 9")
    }

    private var plus: some View {
        Image(systemName: "plus").font(.system(size: 16, weight: .bold)).foregroundStyle(.secondary)
    }
}

// MARK: - 面板

private struct Card<Content: View>: View {
    let icon: String
    let title: String
    let tag: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.title3).foregroundStyle(.tint).frame(width: 24)
                Text(title).font(.headline)
                Text(tag).font(.caption).foregroundStyle(.secondary)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

// MARK: - 工作原理图

private struct DashedConnector: View {
    let label: String
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 4 : 6) {
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            GeometryReader { geo in
                let w = geo.size.width
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: 5))
                        p.addLine(to: CGPoint(x: w - 8, y: 5))
                    }
                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 6]))
                    Path { p in
                        p.move(to: CGPoint(x: w - 10, y: 0))
                        p.addLine(to: CGPoint(x: w, y: 5))
                        p.addLine(to: CGPoint(x: w - 10, y: 10))
                    }
                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            .frame(height: 10)
        }
        .padding(.top, compact ? 10 : 30)
        .frame(minWidth: 70, maxWidth: .infinity)
    }
}

private struct ControllerIcon: View {
    var compact = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: "ipad.landscape")
                .resizable().aspectRatio(contentMode: .fit)
                .frame(width: compact ? 44 : 92)
                .offset(x: compact ? -3 : -6, y: compact ? -5 : -10)
            Image(systemName: "iphone")
                .resizable().aspectRatio(contentMode: .fit)
                .frame(height: compact ? 26 : 52)
                .padding(compact ? 2 : 4)
                .background(RoundedRectangle(cornerRadius: compact ? 6 : 10).fill(Color(nsColor: .windowBackgroundColor)))
        }
        .frame(width: compact ? 52 : 108, height: compact ? 42 : 96)
    }
}

private struct FlowNode<Icon: View>: View {
    let caption: String
    let buttonTitle: String
    var enabled = true
    var selected = false
    var compact = false
    var hint: String? = nil
    let action: () -> Void
    @ViewBuilder var icon: () -> Icon

    var body: some View {
        VStack(spacing: compact ? 5 : 8) {
            icon()
                .font(.system(size: compact ? 34 : 76, weight: .light))
                .foregroundStyle(enabled ? Color.accentColor : Color.secondary.opacity(0.45))
                .frame(width: compact ? 52 : 108, height: compact ? 42 : 96)
            Text(caption)
                .font((compact ? Font.caption : Font.subheadline).weight(.medium))
                .foregroundStyle(enabled ? .primary : .secondary)
            Group {
                if selected {
                    Button(action: action) { Label(buttonTitle, systemImage: "chevron.up") }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(action: action) { Label(buttonTitle, systemImage: "chevron.down") }
                        .buttonStyle(.bordered)
                }
            }
            .controlSize(compact ? .regular : .large)
            .disabled(!enabled)
            .help(hint ?? "")
        }
        .frame(width: 180)
    }
}

// MARK: - 展开面板

struct ControlledPanel: View {
    @ObservedObject var model: SettingsModel

    private func row(_ title: String, _ detail: String, isOn: Binding<Bool>, enabled: Bool = true) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(enabled ? .primary : .secondary)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle("", isOn: isOn).toggleStyle(.switch).labelsHidden().disabled(!enabled)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("被控端设置").font(.title3.bold())
                Spacer()
                Label(model.hostProfile.summaryLabel, systemImage: model.supportsBuiltInControls ? "laptopcomputer" : "desktopcomputer")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }

            // P1-2：无头 Mac mini 专属「零秒高清就绪」引导卡片
            if model.isHeadlessHost {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "bolt.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("无头 Mac 推荐 · 零秒高清就绪")
                                .font(.headline)
                            Text("未检测到物理显示器。开启待机常驻高清屏后，Windows / 平板连入第 0 秒即高清显示、不闪屏不丢声，且不阻止系统休眠。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if let warmSummary = model.keepWarmSummaryText {
                            VStack(alignment: .trailing, spacing: 4) {
                                Label("已开启待机常驻", systemImage: "checkmark.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                                Text(verbatim: warmSummary)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } else {
                            Button {
                                model.enableHeadlessRecommendedKeepWarm()
                            } label: {
                                Label("一键开启 1080p 2x 常驻", systemImage: "sparkles")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!model.autoVirtual)
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(0.22)))
            }

            row("开机启动",
                "待机时轻量常驻，内存占用约 20MB，并已声明禁用 App Nap 避免后台冻结。",
                isOn: Binding(get: { model.launchAtLogin }, set: { model.toggleLaunchAtLogin($0) }))
            if let err = model.loginError {
                Text(err).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            row("自动准备虚拟屏",
                "远程开始时自动准备名为 \"UUyc Companion\" 的虚拟屏，支持平滑原地变焦；远程结束时按宽限期复用或自动移除。",
                isOn: Binding(get: { model.autoVirtual }, set: { model.toggleAutoVirtual($0) }))

            Divider()

            row("菜单栏显示当前紧凑规格（如 1080p 2x）",
                "默认关闭以保持菜单栏极简；开启后在状态栏图标旁以紧凑等宽字体显示当前生效的逻辑规格与 1x/2x 倍率。",
                isOn: Binding(get: { model.showCompactSpecInMenuBar }, set: { model.toggleShowCompactSpecInMenuBar($0) }))

            Divider()

            row("自动记住各设备上次分辨率",
                "在菜单栏切屏、横竖屏互换（⌃⌥⌘0）、窗口校准或系统/UU 内改分辨率后，自动记住该控制端设备上次使用的规格（电脑组同样支持）。",
                isOn: Binding(get: { model.rememberLastResolution }, set: { model.toggleRememberLastResolution($0) }),
                enabled: model.autoVirtual)

            Divider()

            // 断线复用宽限期 + 未知设备回退
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("断线虚拟屏复用宽限期")
                        .font(.headline)
                        .foregroundStyle(model.autoVirtual ? .primary : .secondary)
                    Text("远控短暂断线重连时，在宽限期内保留虚拟屏不立即销毁，避免闪屏和音频中断（带屏 Mac 宽限期会先交还主屏与亮度）。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Picker("", selection: Binding(
                    get: { model.disconnectGraceSeconds },
                    set: { model.setDisconnectGraceSeconds($0) }
                )) {
                    Text("关闭 (0 秒)").tag(0)
                    Text("5 秒").tag(5)
                    Text("8 秒（推荐）").tag(8)
                    Text("15 秒").tag(15)
                }
                .labelsHidden()
                .frame(width: 150)
                .disabled(!model.autoVirtual)
            }

            row("持续未读到控制端名时启用安全兜底",
                "若休眠唤醒后 UU 主界面长时间未显示设备名，在补试后仍无法识别时自动切换至下方指定桌面高清规格（避免误套用上次的竖屏手机规格）。",
                isOn: Binding(get: { model.fallbackToLastOnUnknown }, set: { model.toggleFallbackToLastOnUnknown($0) }),
                enabled: model.autoVirtual)

            if model.fallbackToLastOnUnknown {
                HStack(alignment: .center, spacing: 12) {
                    Text("未识别设备默认兜底规格")
                        .font(.callout)
                        .foregroundStyle(model.autoVirtual ? .primary : .secondary)
                    Spacer(minLength: 8)
                    Picker("", selection: Binding(
                        get: { model.unknownFallbackSelection },
                        set: { model.setUnknownFallbackSelection($0) }
                    )) {
                        ForEach(VirtualDisplaySpec.builtInDesktopSpecs) { spec in
                            Text(spec == VirtualDisplaySpec.recommended1080p2x
                                 ? "\(spec.title)（推荐）"
                                 : spec.title)
                                .tag("spec:\(spec.id)")
                        }
                        if model.unknownFallbackSelection == "custom-spec" {
                            Text("自定义兜底规格").tag("custom-spec")
                        }
                        Divider()
                        Text("沿用全局最近一次规格（兼容旧行为）").tag("last-used")
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    .disabled(!model.autoVirtual)
                }
                .padding(.leading, 12)
            }

            // MacBook 内建屏隐私暗屏（无头机自动隐藏）
            if model.supportsBuiltInControls {
                Divider()
                row("远程时将内建屏背光调至 0（隐私暗屏）",
                    "专为 MacBook 设计：远程虚拟屏激活时记录原亮度并将内建屏背光调为 0，不卸载显示器 ID；断开、唤醒、按 ⌃⌥⌘9 或看门狗兜底时无损还原。",
                    isOn: Binding(get: { model.dimBuiltInDisplay }, set: { model.toggleDimBuiltInDisplay($0) }),
                    enabled: model.autoVirtual)
            }

            Divider()

            // P1-2：无头 Mac 且无物理显示器时，折叠弱化无效物理屏关闭项以降低视觉噪音（仍保留配置可读/可展开）
            if model.isHeadlessHost && !model.hostProfile.hasAnyRealPhysical {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "display.trianglebadge.exclamationmark")
                            .foregroundStyle(.secondary)
                        Text("远程时关闭外接物理屏")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(verbatim: "· 当前未检测到物理显示器，无需开启（已存状态：\(model.disablePhysical ? "开" : "关")）")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Button(model.showHeadlessPhysicalOption ? "收起" : "展开") {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                model.showHeadlessPhysicalOption.toggle()
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    if model.showHeadlessPhysicalOption {
                        row("远程时关闭除虚拟屏之外的所有屏幕",
                            "当前无物理显示器，开启或关闭均不影响纯虚拟屏会话；若后续接入物理显示器可在此调整。",
                            isOn: Binding(get: { model.disablePhysical }, set: { model.toggleDisablePhysical($0) }),
                            enabled: model.autoVirtual)
                            .padding(.leading, 12)
                    }
                }
            } else {
                row(model.supportsBuiltInControls ? "远程时关闭外接物理屏（默认保护内建屏）" : "远程时关闭除虚拟屏之外的所有屏幕",
                    model.supportsBuiltInControls
                        ? "远程期间软关闭外接物理显示器，默认自动跳过 MacBook 内建屏以防止 Apple Silicon 不可软恢复黑屏；远程结束自动恢复。"
                        : "若不想手工选择虚拟屏，或希望远程时所有窗口与 Dock 只停留在虚拟屏中，请打开此功能；远程结束时自动恢复。",
                    isOn: Binding(get: { model.disablePhysical }, set: { model.toggleDisablePhysical($0) }),
                    enabled: model.autoVirtual)

                if model.supportsBuiltInControls && model.disablePhysical {
                    VStack(alignment: .leading, spacing: 8) {
                        row("高阶：允许软关闭内建屏（不推荐）",
                            "开启后会连同 MacBook 内建屏一并调用底层禁用接口。",
                            isOn: Binding(get: { model.allowDisableBuiltIn }, set: { model.toggleAllowDisableBuiltIn($0) }),
                            enabled: model.autoVirtual)
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text("警告：Apple Silicon（尤其基础款 M3 MacBook）软关内建屏可能导致 CGError=1001 无法软恢复，需合盖等待 2–3 秒再开盖或重启 Mac。强烈建议保持关闭并改用上方「隐私暗屏」。")
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
                    }
                    .padding(.leading, 12)
                }
            }

            Divider()

            // 待机预热 keepWarm（支持内置高清规格与已有设备）
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("空闲时保持虚拟屏就绪（防切屏丢声）")
                        .font(.headline)
                        .foregroundStyle(model.autoVirtual ? .primary : .secondary)
                    Text(model.supportsBuiltInControls || model.hostProfile.hasAnyRealPhysical
                         ? "主要面向无显示器的无头 Mac mini；在带物理屏的 Mac 上开启时，待机期间不会抢占主屏，仅在远控连入后切为主屏。"
                         : "未在远控时保留一块高清虚拟屏，让无显示器 Mac mini 连入第 0 秒即高清且音频不中断；待机期间不阻止系统休眠。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Picker("", selection: Binding(
                    get: { model.keepWarmSelection },
                    set: { model.setKeepWarmSelection($0) }
                )) {
                    Text("关闭").tag("")
                    Divider()
                    ForEach(VirtualDisplaySpec.builtInDesktopSpecs) { spec in
                        Text(spec == VirtualDisplaySpec.recommended1080p2x
                             ? "内置：\(spec.title)（推荐）"
                             : "内置：\(spec.title)")
                            .tag("spec:\(spec.id)")
                    }
                    if model.keepWarmSelection == "custom-spec" {
                        Text("内置：自定义常驻规格").tag("custom-spec")
                    }
                    if !model.keepWarmCandidates.isEmpty {
                        Divider()
                        ForEach(model.keepWarmCandidates, id: \.name) { dev in
                            Text("设备：\(dev.name) · \(dev.displaySummary)").tag("dev:\(dev.name)")
                        }
                    }
                    if !model.keepWarmDevice.isEmpty
                        && !model.keepWarmCandidates.contains(where: { $0.name == model.keepWarmDevice }) {
                        Text("设备：\(model.keepWarmDevice)（分辨率待完善）").tag("dev:\(model.keepWarmDevice)")
                    }
                }
                .labelsHidden()
                .frame(width: 240)
                .disabled(!model.autoVirtual)
            }

            Divider()

            // 局域网 / Tailscale 窗口尺寸同步服务
            VStack(alignment: .leading, spacing: 10) {
                let portText = String(model.windowSyncPort)
                row("启用窗口尺寸自动同步服务（端口 \(portText)）",
                    "配合 Windows / macOS 控制端同步脚本，自动接收 UU远程 窗口尺寸并实时原地调整虚拟屏（需 Bearer Token 鉴权，默认仅监听本机 127.0.0.1）。",
                    isOn: Binding(get: { model.windowSyncEnabled }, set: { model.toggleWindowSyncEnabled($0) }))

                if model.windowSyncEnabled {
                    HStack(alignment: .center, spacing: 12) {
                        Toggle("允许局域网 / Tailscale 访问（监听 0.0.0.0）", isOn: Binding(
                            get: { model.windowSyncBindAll },
                            set: { model.toggleWindowSyncBindAll($0) }
                        ))
                        .toggleStyle(.checkbox)
                        Spacer()
                        Label {
                            Text(verbatim: model.windowSyncRunning
                                 ? "监听中 · \(model.windowSyncBindAll ? "0.0.0.0" : "127.0.0.1"):\(portText)"
                                 : (model.windowSyncError != nil ? "启动失败" : "启动中 / 未监听"))
                        } icon: {
                            Image(systemName: model.windowSyncRunning
                                  ? "checkmark.circle.fill"
                                  : (model.windowSyncError != nil ? "exclamationmark.triangle.fill" : "clock"))
                        }
                        .font(.caption)
                        .foregroundStyle(model.windowSyncRunning ? .green : (model.windowSyncError != nil ? .orange : .secondary))
                    }

                    if model.windowSyncBindAll {
                        HStack(alignment: .center, spacing: 8) {
                            Text("本机连接地址")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            if !model.detectedHostAddresses.isEmpty {
                                Picker("", selection: $model.selectedSyncHostIP) {
                                    ForEach(model.detectedHostAddresses) { addr in
                                        Text(addr.displayLabel).tag(addr.ip)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .frame(width: 260)
                            } else {
                                Text("未探测到活跃局域网 / Tailscale IPv4（复制命令将保留占位符）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                model.refreshDetectedHostAddresses()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("重新探测本机局域网与 Tailscale IPv4 地址")
                            Spacer(minLength: 4)
                        }
                    }

                    if let syncSummary = model.lastWindowSyncSummary {
                        Label(syncSummary, systemImage: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.blue)
                    } else if model.windowSyncRunning {
                        Text("尚未收到控制端同步请求 · 复制下方命令并在 Windows / macOS 控制端执行即可自动同步")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text("安全提示：HTTP 协议以明文携带 Bearer Token，仅限可信局域网或 Tailscale 私网使用，切勿映射至公网。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let syncErr = model.windowSyncError, !model.windowSyncRunning {
                        Text(verbatim: "监听失败：\(syncErr)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 8) {
                        Button("复制 Token") { model.copyWindowSyncToken() }
                        Button("重置 Token") { model.resetWindowSyncToken() }
                        Button("复制即用同步命令") { model.copyClientSyncCommand() }
                        Spacer()
                    }
                    .controlSize(.small)

                    if let hint = model.syncActionHint, !model.syncActionHintIsError {
                        Text(hint).font(.caption).foregroundStyle(.green)
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct FallbackPanel: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("恢复兜底").font(.title3.bold())
                Text("远程结束时，物理屏与内建屏亮度会自动恢复。万一失败，请用下面的方法兜底找回。").foregroundStyle(.secondary)
            }

            Card(icon: "keyboard", title: "快捷键人肉兜底", tag: "随时可用") {
                Text("有人在本机前时，同时按下 **⌃ control + ⌥ option + ⌘ command + 9**，所有屏幕与内建屏背光会立刻恢复，远程不受影响。")
                    .fixedSize(horizontal: false, vertical: true)
                HotkeyKeysView()
                Text("若没人在本机前，再次远程本机，点设置窗口的「立即恢复所有屏幕」，效果一样。")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Card(icon: "shield.lefthalf.filled", title: "守护助手（抗误杀加固）", tag: "可选") {
                Text("打开后，守护助手会在后台每 5 秒检查一次，并具备单调时钟与休眠唤醒跳变防误杀保护。遇到下面任一情况，它会自动恢复内建屏亮度与被关闭的物理屏：")
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("• 本程序 崩溃或意外退出")
                    Text("• 本程序 心跳连续 2 次超时（超过 25 秒无响应）")
                    Text("• 远程已经断开，但屏幕或亮度却未恢复")
                }
                .font(.callout)
                Text("守护助手若自身意外退出，会在 5 秒内自动重启恢复。")
                    .font(.callout).foregroundStyle(.secondary)

                Divider()
                Text("需要你允许的事").font(.subheadline.bold())
                Text("守护助手打开后，macOS 会提示「UUDisplayWatchdog 已添加后台项目」，占用内存约 3MB。守护助手无需其他权限；关掉此处开关就会被彻底移除。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    Toggle(isOn: Binding(get: { model.watchdogEnabled }, set: { model.toggleWatchdog($0) })) {
                        Text("打开守护助手")
                    }
                    .toggleStyle(.switch)
                    if model.watchdogEnabled {
                        Label(model.watchdogRunning ? "正在值守" : "没有运行",
                              systemImage: model.watchdogRunning ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .foregroundStyle(model.watchdogRunning ? .green : .orange)
                        if !model.watchdogRunning {
                            Button("去系统设置里允许") { SystemSettings.open(.loginItems) }
                        }
                    }
                }
            }

            if !model.watchdogEnabled {
                Label("若本程序意外退出，远程结束时被关闭的物理屏或调暗的背光不会自动恢复。",
                      systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct QuickStartView: View {
    private let steps = [
        "在要用于远程的平板、手机、电脑和本机上登录同一个 UU远程 账号，本软件会自动读取设备列表。",
        "在「控制端设置」中直接选用内置预设或填入分辨率；电脑端连入后也可通过菜单栏切屏或「适配当前窗口大小…」实时微调并自动记住。",
        "开启「自动准备虚拟屏」后，远程连入自动提供高清虚拟屏；按 ⌃⌥⌘0 可随时横竖屏互换，折叠屏形态与槽位可在菜单栏一键直达。",
        "MacBook 推荐开启「内建屏隐私暗屏」无损息屏；外接多屏场景可按需开启「远程时关闭外接物理屏」并搭配守护助手（按 ⌃⌥⌘9 随时恢复）。",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("快速上手").font(.headline)
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(i + 1).").monospacedDigit().foregroundStyle(.secondary)
                    Text(step).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(18)
        .frame(width: 450)
    }
}

// MARK: - 整体

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    /// 离屏渲染时展开内容不放进 ScrollView（便于检查完整排版）
    var forRender = false

    private var isExpanded: Bool { model.expanded != nil }

    @ViewBuilder private var expandedContent: some View {
        switch model.expanded {
        case .controller:
            WizardView(model: model.devices, openPermissions: model.openPermissions,
                       savedHint: model.savedHint)
                .frame(height: forRender ? 670 : 450)
        case .controlled:
            if forRender {
                ControlledPanel(model: model)
            } else {
                ScrollView { ControlledPanel(model: model) }.frame(height: 460)
            }
        case .fallback:
            if forRender {
                FallbackPanel(model: model)
            } else {
                ScrollView { FallbackPanel(model: model) }.frame(height: 450)
            }
        case .none:
            EmptyView()
        }
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.5.0"
    }

    private var statusBadgeColor: Color {
        if model.builtInRecoveryRequired || model.isWedged { return .red }
        if !model.axGranted { return .orange }
        if !model.autoVirtual { return .secondary }
        if model.physicalOff || model.builtInDimmed { return .blue }
        return .green
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部实时运行状态 + 主机形态条
            HStack(spacing: 8) {
                Circle().fill(statusBadgeColor).frame(width: 8, height: 8)
                Text(model.headerStatusText)
                    .font(.caption)
                    .foregroundStyle(model.builtInRecoveryRequired || model.isWedged || !model.axGranted || model.connected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if model.canUpgradeCurrentTo2xHiDPI {
                    Button {
                        model.upgradeCurrentTo2xHiDPI?()
                    } label: {
                        Label("一键切 2x 高清", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .help(model.upgrade2xButtonHelpText)
                }
                Text(model.hostProfile.formFactor.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                if !model.axGranted {
                    Button("去授权") { model.openPermissions?() }
                        .buttonStyle(.link)
                        .font(.caption.weight(.medium))
                }
                if model.hasConflict {
                    Button {
                        model.openDiagnostics?()
                    } label: {
                        Label("发现冲突服务 · 查看", systemImage: "exclamationmark.triangle.fill")
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.orange)
                    .font(.caption.weight(.medium))
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.03))

            if model.builtInRecoveryRequired {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    Text("内建屏无法软恢复（CGError=1001），请合盖等待 2–3 秒再开盖，或重启 Mac；恢复后可点击右侧清理告警。")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("清理告警") { model.clearBuiltInRecoveryAlertAction() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.10))
            }

            if let errHint = model.syncActionHint, model.syncActionHintIsError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(errHint)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            // 上：工作原理图
            HStack(alignment: .top, spacing: 0) {
                FlowNode(caption: "用于远程的设备", buttonTitle: "控制端设置",
                         selected: model.expanded == .controller, compact: isExpanded,
                         action: { model.toggle(.controller) }) {
                    ControllerIcon(compact: isExpanded)
                }
                DashedConnector(label: "使用 UU远程 远程操控", compact: isExpanded)
                FlowNode(caption: "本机", buttonTitle: "设置被控端",
                         selected: model.expanded == .controlled, compact: isExpanded,
                         action: { model.toggle(.controlled) }) {
                    Image(systemName: model.supportsBuiltInControls ? "laptopcomputer" : "desktopcomputer")
                }
                DashedConnector(label: "暗屏 / 关屏时", compact: isExpanded)
                FlowNode(caption: "万一屏幕没恢复", buttonTitle: "恢复兜底",
                         enabled: model.fallbackAvailable, selected: model.expanded == .fallback, compact: isExpanded,
                         hint: model.fallbackAvailable ? nil : "先在「设置被控端」里打开「隐私暗屏」或「关闭外接物理屏」",
                         action: { model.toggle(.fallback) }) {
                    Image(systemName: "lifepreserver")
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, isExpanded ? 12 : 20)
            .padding(.bottom, isExpanded ? 10 : 16)

            if model.expanded != nil {
                expandedContent
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Divider()

            // 中：常用操作
            HStack(spacing: 12) {
                Button { model.restorePhysical?() } label: {
                    Label("立即恢复所有屏幕", systemImage: "display.2")
                }
                .disabled(!model.canRestoreNow)
                .help(model.canRestoreNow ? "也可以按 ⌃ control + ⌥ option + ⌘ command + 9" : "现在没有熄灭或调暗的屏幕")
                Button { model.openPermissions?() } label: { Label("权限设置", systemImage: "hand.raised") }
                Button { model.openDiagnostics?() } label: { Label("诊断", systemImage: "stethoscope") }
                Button { model.openTour?() } label: { Label("功能介绍", systemImage: "sparkles") }
                Button { model.quickStartShown.toggle() } label: { Label("快速上手", systemImage: "list.number") }
                    .popover(isPresented: $model.quickStartShown, arrowEdge: .bottom) { QuickStartView() }
            }
            .controlSize(.large)
            .padding(.vertical, 14)

            Divider()

            // 下：版本号 / 关于 / 完全退出
            HStack(spacing: 10) {
                Text("UU远程伴侣 v\(appVersion)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("关于 UU远程伴侣") { model.showAbout() }
                Button("完全退出", role: .destructive) { model.quitCompletely() }
                    .help("关闭 UU远程伴侣，守护助手也会一起停下（下次打开时恢复）")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 820)
        .clipped()
    }
}

final class SettingsWindowController {
    private var window: NSWindow?
    private var model: SettingsModel?
    private var resizeObserver: NSObjectProtocol?
    private var closeObserver: NSObjectProtocol?
    var currentModel: SettingsModel? { model }
    var currentWindow: NSWindow? { window }
    var openPermissions: (() -> Void)?
    var openDiagnostics: (() -> Void)?
    var openTour: (() -> Void)?
    var onConfigChanged: (() -> Void)?
    var onConfigChangedWithDevices: ((Set<String>) -> Void)?
    var onPaneChanged: ((SettingsPane?) -> Void)?
    var onWatchdogEnabled: (() -> Void)?
    var setDisablePhysical: ((Bool) -> Bool)?
    var setAllowDisableBuiltIn: ((Bool) -> Bool)?
    var setDimBuiltInDisplay: ((Bool) -> Bool)?
    var setPaused: ((Bool) -> Bool)?
    var restorePhysical: (() -> Void)?
    var clearBuiltInAlert: (() -> Bool)?
    var isWedgedProvider: (() -> Bool)?
    var liveSessionProvider: (() -> (connected: Bool, controllerName: String?, activeVirtual: DeviceConfig?, isManualOverride: Bool, liveDisplay: LiveDisplaySnapshot?))?
    var upgradeCurrentTo2xHiDPI: (() -> Void)?
    weak var windowSyncServer: WindowSyncServer?
    var onWindowSyncConfigChanged: (() -> Void)?

    deinit {
        removeWindowObservers()
    }

    private func removeWindowObservers() {
        if let obs = resizeObserver {
            NotificationCenter.default.removeObserver(obs)
            resizeObserver = nil
        }
        if let obs = closeObserver {
            NotificationCenter.default.removeObserver(obs)
            closeObserver = nil
        }
    }

    private func clampToVisibleScreen(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var origin = window.frame.origin
        if window.frame.maxY > visible.maxY {
            origin.y = max(visible.minY, visible.maxY - window.frame.height)
        }
        if origin.y < visible.minY {
            origin.y = visible.minY
        }
        if origin != window.frame.origin {
            window.setFrameOrigin(origin)
        }
    }

    func show(pane: SettingsPane? = nil) {
        if let window, let model {
            if let pane, model.expanded != pane { model.toggle(pane) }
            clampToVisibleScreen(window)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let model = SettingsModel()
        model.expanded = (pane == .fallback && !model.fallbackAvailable) ? nil : pane
        model.onConfigChanged = onConfigChanged
        model.onConfigChangedWithDevices = onConfigChangedWithDevices
        model.onPaneChanged = onPaneChanged
        model.onWatchdogEnabled = onWatchdogEnabled
        model.setDisablePhysical = setDisablePhysical
        model.setAllowDisableBuiltIn = setAllowDisableBuiltIn
        model.setDimBuiltInDisplay = setDimBuiltInDisplay
        model.setPaused = setPaused
        model.restorePhysical = restorePhysical
        model.clearBuiltInAlert = clearBuiltInAlert
        model.isWedgedProvider = isWedgedProvider
        model.liveSessionProvider = liveSessionProvider
        model.upgradeCurrentTo2xHiDPI = upgradeCurrentTo2xHiDPI
        model.openPermissions = openPermissions
        model.openDiagnostics = openDiagnostics
        model.openTour = openTour
        model.windowSyncServer = windowSyncServer
        model.onWindowSyncConfigChanged = onWindowSyncConfigChanged
        model.start()
        self.model = model

        let hosting = NSHostingController(rootView: SettingsView(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: hosting)
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.title = "设置"
        w.isReleasedWhenClosed = false
        w.setContentSize(hosting.view.fittingSize)
        w.center()
        clampToVisibleScreen(w)
        removeWindowObservers()
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: w, queue: .main) { [weak self, weak w] _ in
            guard let w else { return }
            self?.clampToVisibleScreen(w)
        }
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            self?.removeWindowObservers()
            self?.model?.stop()
            self?.model = nil
            self?.window = nil
        }
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 调试：离屏渲染设置窗口各状态为 PNG（使用脱敏示例数据，不读取/修改用户真实配置）
    static func render(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cases: [(String, SettingsPane?, Bool, Bool, Bool, Bool)] = [
            ("collapsed-physical-off", nil, false, false, false, false),
            ("collapsed-physical-on", nil, true, true, false, false),
            ("controller", .controller, false, true, false, false),
            ("controlled", .controlled, true, true, false, false),
            ("controlled-headless", .controlled, false, false, false, true),
            ("fallback", .fallback, true, true, true, false),
        ]
        for (name, pane, physical, dimBuiltIn, watchdog, headlessSample) in cases {
            let model = SettingsModel(forRenderSample: true)
            model.autoVirtual = true
            model.disablePhysical = physical
            model.dimBuiltInDisplay = dimBuiltIn
            model.watchdogEnabled = watchdog
            model.watchdogRunning = watchdog
            if headlessSample {
                model.hostProfile = HostDisplayProfile(
                    formFactor: .headless,
                    builtInIDs: [],
                    externalPhysicalIDs: [],
                    headlessPlaceholderIDs: [11],
                    virtualIDs: [],
                    hasLaptopHardware: false
                )
                model.keepWarmSelection = ""
            }
            model.expanded = pane
            let dark = ProcessInfo.processInfo.environment["UUDISPLAY_RENDER_DARK"] == "1"
            let root = SettingsView(model: model, forRender: true)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, dark ? .dark : .light)
            let view = NSHostingView(rootView: root)
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("settings-\(name).png"))
            }
        }
    }
}
