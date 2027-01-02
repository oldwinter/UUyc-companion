// 连入/断开 → 按优先级解析分辨率（会话操作 → 按设备记忆 → 静态配置 → 容错回退）→ 建屏/原地变焦/宽限复用/还原
import AppKit

final class Coordinator {
    let monitor: UUMonitor
    let display: DisplayManager
    private let store: ConfigStore
    private let isTrustedProvider: () -> Bool
    private let hasUUMainWindowProvider: () -> Bool
    private let showUUMainWindowHandler: () -> Void
    private let physicalAvailableProvider: () -> Bool
    private let hasBuiltInOnlineProvider: () -> Bool
    private let liveDisplaySnapshotProvider: (CGDirectDisplayID?) -> LiveDisplaySnapshot?
    private let wakeNotificationCenter: NotificationCenter
    private let timeScale: Double
    private let observeExternalChanges: Bool

    init(
        store: ConfigStore = .shared,
        display: DisplayManager = DisplayManager(),
        monitor: UUMonitor = UUMonitor(isUURunning: { UUReader.app != nil }),
        isTrusted: @escaping () -> Bool = { UUReader.isTrusted },
        hasUUMainWindow: @escaping () -> Bool = { UUReader.hasMainWindow },
        showUUMainWindow: @escaping () -> Void = { UUReader.showMainWindow() },
        physicalAvailable: @escaping () -> Bool = { PhysicalDisplays.available },
        hasBuiltInOnline: @escaping () -> Bool = { PhysicalDisplays.currentHostProfile().hasBuiltInOnline },
        liveDisplaySnapshotProvider: @escaping (CGDirectDisplayID?) -> LiveDisplaySnapshot? = { preferredID in
            PhysicalDisplays.activePrimaryDisplaySnapshot(preferredID: preferredID)
        },
        wakeNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        timeScale: Double = 1.0,
        observeExternalChanges: Bool = true
    ) {
        self.store = store
        self.display = display
        self.monitor = monitor
        self.isTrustedProvider = isTrusted
        self.hasUUMainWindowProvider = hasUUMainWindow
        self.showUUMainWindowHandler = showUUMainWindow
        self.physicalAvailableProvider = physicalAvailable
        self.hasBuiltInOnlineProvider = hasBuiltInOnline
        self.liveDisplaySnapshotProvider = liveDisplaySnapshotProvider
        self.wakeNotificationCenter = wakeNotificationCenter
        self.timeScale = max(0.001, timeScale)
        self.observeExternalChanges = observeExternalChanges
    }

    /// Coordinator 运行生命周期（单向进入 shuttingDown，防止关机后继续接受连接或配置变更）
    enum Lifecycle: Equatable {
        case created
        case running
        case shuttingDown

        static func canTransition(from: Lifecycle, to: Lifecycle) -> Bool {
            switch (from, to) {
            case (.created, .running),
                 (.created, .shuttingDown),
                 (.running, .shuttingDown):
                return true
            default:
                return from == to
            }
        }
    }

    /// 会话分辨率覆盖策略（显式互斥：`manual` 与 `noAdjust` 绝不同时为真，且离线禁止进入 `noAdjust`）
    enum SessionOverridePolicy: Equatable {
        enum Kind: Equatable { case automatic, manual, noAdjust }

        case automatic
        case manual(DeviceConfig)
        case noAdjust

        var kind: Kind {
            switch self {
            case .automatic: return .automatic
            case .manual: return .manual
            case .noAdjust: return .noAdjust
            }
        }

        static func canTransition(from: Kind, to: Kind, isConnected: Bool) -> Bool {
            if to == .noAdjust && !isConnected { return false }
            return true
        }
    }

    /// 未知控制端时异步唤起 UU 主窗口的有界探针状态机（严格封顶 2 次，杜绝并发重入与无限 2s 循环）
    enum UUWindowProbe {
        enum Kind: Equatable { case idle, opening, waitingRetry, exhausted }

        case idle
        case opening(attempt: Int, epoch: UInt64)
        case waitingRetry(completedAttempts: Int, epoch: UInt64, timer: DispatchWorkItem)
        case exhausted(epoch: UInt64)

        static let maxAttempts = 2

        var kind: Kind {
            switch self {
            case .idle: return .idle
            case .opening: return .opening
            case .waitingRetry: return .waitingRetry
            case .exhausted: return .exhausted
            }
        }

        static func canTransition(from: Kind, to: Kind) -> Bool {
            switch (from, to) {
            case (.idle, .idle),
                 (.idle, .opening),
                 (.opening, .waitingRetry),
                 (.opening, .exhausted),
                 (.opening, .idle),
                 (.waitingRetry, .opening),
                 (.waitingRetry, .idle),
                 (.exhausted, .idle):
                return true
            default:
                return false
            }
        }
    }

    /// 状态变化时通知菜单栏刷新
    var onChange: (() -> Void)?

    private(set) var lifecycle: Lifecycle = .created
    private(set) var controllerName: String?
    private(set) var overridePolicy: SessionOverridePolicy = .automatic
    /// 当前远控会话（或手动预览）内用户通过菜单栏/校准器/HTTP 指定的虚拟屏规格，优先于自动识别
    var manualOverride: DeviceConfig? {
        if case .manual(let cfg) = overridePolicy { return cfg }
        return nil
    }
    /// 当前远控会话内用户显式选择了「本机屏幕 / 不调整」
    var sessionNoAdjust: Bool { overridePolicy == .noAdjust }
    /// 断线虚拟屏复用宽限期状态
    private(set) var graceState = DisconnectGraceState()
    var lastOpenedSettingsPane: SettingsPane?

    private var uuWindowProbe: UUWindowProbe = .idle
    private var sessionEpoch: UInt64 = 0
    private var unknownFallbackWorkItem: DispatchWorkItem?
    private var graceWorkItem: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var systemWakeObserver: NSObjectProtocol?

    /// 调试：模拟连入的控制端名称（不读 UU）
    var simulatedName: String?

    var connected: Bool { monitor.connected || simulatedName != nil }
    private var shuttingDown: Bool { lifecycle == .shuttingDown }

    private func transitionLifecycle(to next: Lifecycle) {
        precondition(
            Lifecycle.canTransition(from: lifecycle, to: next),
            "Invalid Coordinator.Lifecycle transition: \(lifecycle) -> \(next)"
        )
        lifecycle = next
    }

    private func setOverridePolicy(_ next: SessionOverridePolicy) {
        precondition(
            SessionOverridePolicy.canTransition(from: overridePolicy.kind, to: next.kind, isConnected: connected),
            "Invalid Coordinator.SessionOverridePolicy transition: \(overridePolicy.kind) -> \(next.kind) (connected=\(connected))"
        )
        overridePolicy = next
    }

    private func transitionUUWindowProbe(to next: UUWindowProbe) {
        if case .waitingRetry(_, _, let oldTimer) = uuWindowProbe {
            oldTimer.cancel()
        }
        precondition(
            UUWindowProbe.canTransition(from: uuWindowProbe.kind, to: next.kind),
            "Invalid Coordinator.UUWindowProbe transition: \(uuWindowProbe.kind) -> \(next.kind)"
        )
        uuWindowProbe = next
    }

    private func resetIdentificationProbes() {
        transitionUUWindowProbe(to: .idle)
        unknownFallbackWorkItem?.cancel()
        unknownFallbackWorkItem = nil
    }

    private func cancelGraceRetention() {
        graceWorkItem?.cancel()
        graceWorkItem = nil
        graceState.cancel()
    }

    deinit {
        cancelTimers()
        if let wakeObserver {
            wakeNotificationCenter.removeObserver(wakeObserver)
        }
        if let systemWakeObserver {
            wakeNotificationCenter.removeObserver(systemWakeObserver)
        }
    }

    func start() {
        guard lifecycle == .created else { return }
        transitionLifecycle(to: .running)
        display.shouldDisablePhysical = { [weak self] in self?.physicalDisableAllowed ?? false }
        display.shouldAllowDisableBuiltIn = { [weak self] in self?.store.config.shouldAllowDisableBuiltIn ?? false }
        display.shouldDimBuiltInDisplay = { [weak self] in self?.builtInDimAllowed ?? false }
        display.isRemoteSessionActive = { [weak self] in self?.connected ?? false }
        display.onExternalModeChange = { [weak self] pw, ph, hiDPI in
            self?.handleExternalModeChange(pixelWidth: pw, pixelHeight: ph, hiDPI: hiDPI)
        }
        display.onStateRefreshNeeded = { [weak self] in
            self?.onChange?()
        }
        display.recoverIfNeeded(observeExternalChanges: observeExternalChanges)
        monitor.onConnect = { [weak self] in self?.handleConnect() }
        monitor.onDisconnect = { [weak self] in self?.handleDisconnect() }
        monitor.onControllersUpdate = { [weak self] controllers in self?.handleControllersUpdate(controllers) }
        monitor.onTrustChange = { [weak self] _ in self?.onChange?() }
        monitor.start()
        let handleWake: (Notification) -> Void = { [weak self] _ in
            Log.info("检测到系统/屏幕唤醒，立即检查显示恢复与远控状态")
            self?.monitor.poke()
            self?.display.pokeAfterWake()
            self?.onChange?()
        }
        if wakeObserver == nil {
            wakeObserver = wakeNotificationCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main,
                using: handleWake
            )
        }
        if systemWakeObserver == nil {
            systemWakeObserver = wakeNotificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main,
                using: handleWake
            )
        }
        applyKeepWarmIfIdle()
    }

    private func cancelTimers() {
        resetIdentificationProbes()
        graceWorkItem?.cancel()
        graceWorkItem = nil
    }

    /// 开关打开、处于远控会话且私有 API 可用时才关闭物理屏；待机保活（keepWarm）期间绝不熄灭物理屏
    var physicalDisableAllowed: Bool {
        connected && store.config.shouldDisablePhysical && physicalAvailableProvider()
    }

    /// 处于远控会话且用户启用内建屏隐私暗屏，同时存在在线内建屏时生效
    var builtInDimAllowed: Bool {
        connected && store.config.shouldDimBuiltInDisplay && hasBuiltInOnlineProvider()
    }

    var canSwapOrientation: Bool {
        guard display.isActive, let current = display.current else { return false }
        return current.width != current.height
    }

    struct HiDPIToggleInfo: Equatable {
        let canToggle: Bool
        let currentlyHiDPI: Bool
        let targetHiDPI: Bool
        let logicalWidth: Int
        let logicalHeight: Int
        let targetPixelWidth: Int
        let targetPixelHeight: Int
        let menuTitle: String
    }

    var swappedSizeText: String? {
        guard canSwapOrientation, let current = display.current else { return nil }
        var flipped = current
        flipped.width = current.height
        flipped.height = current.width
        let ls = flipped.logicalSize
        return "\(ls.width)×\(ls.height)"
    }

    /// 实时感知当前主活跃屏幕模式（优先读取活跃虚拟屏的真实 CoreGraphics 模式；过渡期或无虚拟屏时自动兜底真实主屏）
    var activeDisplaySnapshot: LiveDisplaySnapshot? {
        if display.isActive, let current = display.current, current.hasSize {
            let activeID = display.activeDisplayID
            if let live = liveDisplaySnapshotProvider(activeID),
               activeID == nil || live.displayID == activeID {
                return live
            }
            let ep = current.effectivePixels
            let ls = current.logicalSize
            return LiveDisplaySnapshot(
                displayID: activeID ?? 0,
                pixelWidth: ep.width,
                pixelHeight: ep.height,
                logicalWidth: ls.width,
                logicalHeight: ls.height,
                refreshRate: 60,
                isMain: true,
                isActive: true,
                isAsleep: false,
                isVirtual: true,
                isBuiltIn: false,
                isHeadlessPlaceholder: false,
                vendor: PhysicalDisplays.virtualVendorID,
                model: 0x0001,
                serial: 0,
                availableHiDPIModeCount: nil
            )
        }
        return liveDisplaySnapshotProvider(nil)
    }

    /// 当前屏幕锁定逻辑显示大小原地切换 1x ↔ 2x 高清的信息（供菜单栏一级直达项与设置顶栏使用）
    var currentHiDPIToggleInfo: HiDPIToggleInfo? {
        let currentlyHiDPI: Bool
        let logicalW: Int
        let logicalH: Int
        let physW: Int
        let physH: Int

        if display.isActive, let cur = display.current, cur.hasSize {
            let ep = cur.effectivePixels
            let ls = cur.logicalSize
            currentlyHiDPI = cur.hiDPI
            logicalW = ls.width
            logicalH = ls.height
            physW = ep.width
            physH = ep.height
        } else if let live = activeDisplaySnapshot {
            currentlyHiDPI = live.isHiDPI
            logicalW = live.logicalWidth
            logicalH = live.logicalHeight
            physW = live.pixelWidth
            physH = live.pixelHeight
        } else {
            return nil
        }

        let targetHiDPI = !currentlyHiDPI
        let rawTargetW = targetHiDPI ? (logicalW * 2) : (logicalW & ~1)
        let rawTargetH = targetHiDPI ? (logicalH * 2) : (logicalH & ~1)
        let validExact = DeviceConfig.validSize.contains(rawTargetW) && DeviceConfig.validSize.contains(rawTargetH)
        let converted = DeviceConfig.pixelsTogglingHiDPI(
            physicalWidth: physW,
            physicalHeight: physH,
            from: currentlyHiDPI,
            to: targetHiDPI
        )
        let targetW = validExact ? (rawTargetW & ~1) : converted.width
        let targetH = validExact ? (rawTargetH & ~1) : converted.height
        let canToggle = validExact && DeviceConfig.validSize.contains(targetW) && DeviceConfig.validSize.contains(targetH)

        let title: String
        if targetHiDPI {
            title = canToggle
                ? "切换高清模式（当前 1x → 2x 高清 · 显示 \(logicalW)×\(logicalH)）"
                : "切换高清模式（当前 1x · 超过 2x 像素上限）"
        } else {
            title = canToggle
                ? "切换标准模式（当前 2x → 1x 标准 · 显示 \(logicalW)×\(logicalH)）"
                : "切换标准模式（当前 2x · 低于 1x 像素下限）"
        }
        return HiDPIToggleInfo(
            canToggle: canToggle,
            currentlyHiDPI: currentlyHiDPI,
            targetHiDPI: targetHiDPI,
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            targetPixelWidth: targetW,
            targetPixelHeight: targetH,
            menuTitle: title
        )
    }

    var canUpgradeCurrentTo2xHiDPI: Bool {
        guard connected, !store.config.paused, !display.wedged, !display.builtInRecoveryRequired else { return false }
        guard let info = currentHiDPIToggleInfo else { return false }
        return info.canToggle && !info.currentlyHiDPI && info.targetHiDPI
    }

    var hasRememberedForCurrentDevice: Bool {
        guard let name = controllerName else { return false }
        return store.config.rememberedChoice(for: name) != nil
    }

    var isCurrentDeviceUnknown: Bool {
        guard let name = controllerName else { return false }
        return store.device(named: name) == nil
    }

    var needsRecovery: Bool {
        display.physicalOff
            || display.builtInDimmed
            || display.builtInRecoveryRequired
            || display.hasSavedStates
            || display.wedged
            || display.stateRestoreGaveUp
    }

    var preferredSettingsPane: SettingsPane? {
        if !isTrustedProvider()
            || !store.isConfigured
            || store.config.devices.contains(where: { !$0.inComputerGroup && !$0.hasSize }) {
            return .controller
        }
        return lastOpenedSettingsPane
    }

    var statusSummary: (primary: String, secondary: String?) {
        if display.builtInRecoveryRequired {
            return ("⚠️ 内建屏无法软恢复（CGError=1001）", "请合盖等待 2–3 秒再开盖，或重启 Mac；恢复后可点击下方清理告警")
        }
        if display.wedged {
            return ("⛔️ 屏幕设置无响应，请重启 Mac", "可在设置或诊断中尝试恢复，或直接重启")
        }
        if store.config.paused {
            return ("虚拟屏已暂停", "连接时不做屏幕调整")
        }
        if !isTrustedProvider() && simulatedName == nil {
            if connected {
                if let c = display.current, display.isActive, manualOverride != nil {
                    return ("远控已连接 · \(c.displaySummary)", "手动虚拟屏 · 缺少辅助功能权限，可授权恢复自动识别")
                }
                return ("⚠️ 远控已连接 · 缺少辅助功能权限", "无法自动识别设备，请授权或在下方手动切屏")
            }
            if let c = display.current, display.isActive {
                return ("⚠️ 缺少辅助功能权限", "待机虚拟屏 · \(c.displaySummary)")
            }
            return ("⚠️ 缺少辅助功能权限", "暂无法自动识别控制端设备")
        }
        if !connected {
            if graceState.active, let c = display.current, display.isActive {
                let who = graceState.deviceName ?? "上次设备"
                return ("断线宽限保留中 · \(c.displaySummary)", "若「\(who)」在宽限期内重连将直接复用虚拟屏")
            }
            if let c = display.current, display.isActive {
                if manualOverride != nil {
                    return ("手动虚拟屏 · \(c.displaySummary)", c.renderSummary)
                }
                return ("待机就绪 · \(c.displaySummary)", c.renderSummary)
            }
            if let live = activeDisplaySnapshot {
                return ("等待其它设备连接中", "当前屏幕 · \(live.displaySummary)")
            }
            return ("等待其它设备连接中", nil)
        }
        let who = controllerName ?? "未知设备"
        if let c = display.current, display.isActive {
            let mode = manualOverride != nil ? "手动指定" : "虚拟屏已匹配"
            var tags: [String] = [mode, c.orientationLabel]
            if display.physicalOff { tags.append("外接物理屏已软关闭") }
            if display.builtInDimmed { tags.append("内建屏已隐私暗屏") }
            return ("\(who) 已连接 · \(c.displaySummary)", tags.joined(separator: " · "))
        }
        let plan = DisplayResolutionResolver.resolve(
            controllerName: controllerName,
            config: store.config,
            sessionOverride: manualOverride,
            sessionNoAdjust: sessionNoAdjust
        )
        let reason: String
        if case .noAdjust(let r) = plan {
            reason = r
        } else {
            reason = controllerName == nil ? "正在或未能读取控制端设备名" : "该设备当前不调整分辨率"
        }
        if let live = activeDisplaySnapshot {
            return ("\(who) 已连接 · \(live.displaySummary)", "未切换虚拟屏 · \(reason)")
        }
        return ("\(who) 已连接 · 虚拟屏没有调整", reason)
    }

    var statusText: String {
        let s = statusSummary
        if let sub = s.secondary, !sub.isEmpty {
            return "\(s.primary)（\(sub)）"
        }
        return s.primary
    }

    // MARK: - 连接事件

    func handleConnect() {
        guard !shuttingDown else { return }
        graceWorkItem?.cancel()
        graceWorkItem = nil

        if let name = simulatedName ?? monitor.currentController {
            resolve(name)
            return
        }
        if manualOverride != nil {
            graceState.cancel()
            display.syncSessionState()
        } else if graceState.active {
            // 宽限期内收到连入但尚未读到控制端名：绝不让定时器已取消而 graceState.active 永久悬空。
            // 设置短兜底窗口（4.5s）等待控制端名识别；若始终未识别且未开启未知设备回退，则自动清理宽限态。
            display.syncSessionState()
            let settleGrace = DispatchWorkItem { [weak self] in
                guard let self, self.graceState.active, self.controllerName == nil, self.manualOverride == nil else { return }
                self.graceState.cancel()
                let hasValidFallback = self.store.config.shouldFallbackToLastOnUnknown
                    && self.store.config.mostRecentCustomChoice() != nil
                if !hasValidFallback {
                    Log.info("重连后未识别到控制端名称且无可用回退规格，结束宽限期保留并清理虚拟屏")
                    self.display.remove()
                }
                self.onChange?()
            }
            graceWorkItem = settleGrace
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5 * timeScale, execute: settleGrace)
        }
        onChange?()
        guard !store.config.paused else { return }
        openUUWindowOnceIfNeeded()
        scheduleUnknownFallbackIfNeeded()
    }

    func handleDisconnect() {
        guard !shuttingDown else { return }
        sessionEpoch &+= 1
        resetIdentificationProbes()
        graceWorkItem?.cancel()
        graceWorkItem = nil

        let previousController = controllerName
        controllerName = nil
        setOverridePolicy(.automatic)
        display.clearPhysicalOverride()

        // 无论是否进入宽限期，断线瞬间立刻还原内建屏背光亮度，避免本地用户黑屏
        if display.builtInDimmed {
            display.restoreBuiltInBrightnessNow(reason: "远程断开")
        }

        if !shuttingDown, !store.config.paused, let warm = keepWarmConfig() {
            graceState.cancel()
            if !display.matches(warm) {
                display.create(warm)
            } else {
                display.syncSessionState()
            }
            onChange?()
            return
        }

        let graceSec = store.config.effectiveDisconnectGraceSeconds
        if !shuttingDown, !store.config.paused, graceSec > 0, display.isActive,
           graceState.begin(deviceName: previousController, config: display.current, graceSeconds: graceSec, now: Date()) {
            Log.info("进入断线复用宽限期（\(graceSec) 秒）：暂保留虚拟屏 \(display.current?.sizeLabel ?? "") 等待重连复用")
            // 若软关了外接物理屏，宽限期先通过 syncSessionState 触发恢复物理屏并将主屏交还物理屏（不重置已触顶的只读退避）
            display.syncSessionState()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard !self.connected, self.graceState.active else { return }
                self.graceState.cancel()
                Log.info("断线宽限期满未重连，正常移除虚拟屏")
                self.display.remove()
                self.onChange?()
            }
            graceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(graceSec) * timeScale, execute: work)
            onChange?()
            return
        }

        graceState.cancel()
        display.remove()
        onChange?()
    }

    private func handleControllersUpdate(_ controllers: [String]?) {
        guard !shuttingDown, connected, !store.config.paused, simulatedName == nil else { return }
        // 明确读到空列表 [] 时绝不回退读取 monitor.currentController，避免断开瞬间把旧控制端又重新匹配一次
        let candidate = controllers?.first ?? (controllers == nil ? monitor.currentController : nil)
        if let name = candidate {
            resetIdentificationProbes()
            resolve(name)
        } else if controllers == nil, controllerName == nil {
            openUUWindowOnceIfNeeded()
        }
    }

    /// 唤醒/未读到控制端名容错：首次检查并按需打开 UU 主窗口；若 2 秒仍未读到设备名，自动补试 1 次（严格封顶 2 次，杜绝主窗口已在时无限 2s 循环）
    private func openUUWindowOnceIfNeeded() {
        guard isTrustedProvider(), simulatedName == nil, !shuttingDown else { return }
        let completedAttempts: Int
        switch uuWindowProbe {
        case .idle:
            completedAttempts = 0
        case .waitingRetry(let count, _, _):
            completedAttempts = count
        case .opening, .exhausted:
            return
        }
        guard completedAttempts < UUWindowProbe.maxAttempts else { return }
        let attempt = completedAttempts + 1
        let epoch = sessionEpoch
        transitionUUWindowProbe(to: .opening(attempt: attempt, epoch: epoch))
        let hasWindowFn = hasUUMainWindowProvider
        let showWindowFn = showUUMainWindowHandler
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let hasWindow = hasWindowFn()
            if !hasWindow || attempt > 1 {
                Log.info("UU 主窗口未读到控制端名，异步尝试唤起（第 \(attempt)/\(UUWindowProbe.maxAttempts) 次）")
                showWindowFn()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.sessionEpoch == epoch,
                      case .opening(let activeAttempt, let activeEpoch) = self.uuWindowProbe,
                      activeAttempt == attempt, activeEpoch == epoch else { return }
                guard self.connected, self.controllerName == nil, !self.shuttingDown, !self.store.config.paused else {
                    self.transitionUUWindowProbe(to: .idle)
                    return
                }
                self.monitor.poke()
                if attempt >= UUWindowProbe.maxAttempts {
                    self.transitionUUWindowProbe(to: .exhausted(epoch: epoch))
                } else {
                    let retry = DispatchWorkItem { [weak self] in
                        guard let self, self.sessionEpoch == epoch, self.connected, self.controllerName == nil, !self.shuttingDown else { return }
                        self.openUUWindowOnceIfNeeded()
                    }
                    self.transitionUUWindowProbe(to: .waitingRetry(completedAttempts: attempt, epoch: epoch, timer: retry))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 * self.timeScale, execute: retry)
                }
            }
        }
    }

    private func scheduleUnknownFallbackIfNeeded() {
        guard store.config.shouldFallbackToLastOnUnknown else { return }
        unknownFallbackWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.connected, self.controllerName == nil,
                  self.manualOverride == nil, !self.sessionNoAdjust,
                  !self.shuttingDown, !self.store.config.paused else { return }
            let plan = DisplayResolutionResolver.resolve(
                controllerName: nil,
                config: self.store.config,
                sessionOverride: nil,
                sessionNoAdjust: false,
                allowUnknownFallback: true
            )
            if case .useConfig(let cfg, .fallbackMostRecent) = plan {
                self.graceWorkItem?.cancel()
                self.graceWorkItem = nil
                self.graceState.cancel()
                Log.info("持续未读到控制端名，按容错开关回退最近一次虚拟屏规格：\(cfg.name) (\(cfg.sizeLabel))")
                self.applyResolved(cfg)
            }
        }
        unknownFallbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5 * timeScale, execute: work)
    }

    private func resolve(_ name: String) {
        guard !shuttingDown else { return }
        guard !store.config.paused else {
            onChange?()
            return
        }
        if controllerName != name {
            // 从已知控制端 A 切换到已知控制端 B 时清除 A 的会话手动覆盖，避免 B 误继承 A 的规格
            if controllerName != nil {
                setOverridePolicy(.automatic)
            } else if sessionNoAdjust {
                setOverridePolicy(.automatic)
            }
            controllerName = name
            Log.info("控制端：\(name)")
        }
        resetIdentificationProbes()

        let plan: ResolvedDisplayPlan
        if simulatedName != nil,
           manualOverride == nil,
           !sessionNoAdjust,
           store.device(named: name) == nil,
           store.config.rememberedChoice(for: name) == nil {
            // 调试模拟：未配置且无记忆的名称用固定测试尺寸
            plan = .useConfig(DeviceConfig(name: name, kind: .tablet, width: 2360, height: 1640, customEnabled: true), source: .staticDeviceConfig)
        } else {
            plan = DisplayResolutionResolver.resolve(
                controllerName: name,
                config: store.config,
                sessionOverride: manualOverride,
                sessionNoAdjust: sessionNoAdjust
            )
        }

        switch plan {
        case .useConfig(let cfg, let source):
            let outcome = graceState.handleReconnect(resolvedConfig: cfg)
            if case .reuseExisting = outcome, display.matches(cfg) {
                Log.info("♻️ 宽限期内同一设备重连，直接复用现有虚拟屏 \(cfg.sizeLabel)（来源：\(source.rawValue)）")
                display.syncSessionState()
                onChange?()
                return
            }
            applyResolved(cfg)
        case .noAdjust(let reason):
            graceState.cancel()
            if !display.isActive {
                Log.info("「\(name)」不调整：\(reason)")
            } else {
                display.remove()
            }
            onChange?()
        }
    }

    private func applyResolved(_ cfg: DeviceConfig) {
        defer { onChange?() }
        guard cfg.hasSize else {
            if display.isActive { display.remove() }
            return
        }
        if display.matches(cfg) {
            display.syncSessionState()
            return
        }
        display.create(cfg)
    }

    private func keepWarmConfig() -> DeviceConfig? {
        guard let targetName = store.config.keepWarmDevice,
              let cfg = store.device(named: targetName),
              cfg.shouldApplyStaticResolution else { return nil }
        return cfg
    }

    private func applyKeepWarmIfIdle() {
        guard !shuttingDown, !connected, !store.config.paused, !graceState.active else { return }
        if let warm = keepWarmConfig() {
            if !display.matches(warm) {
                Log.info("待机预热虚拟屏：\(warm.name) (\(warm.sizeLabel))")
                display.create(warm)
            } else {
                display.syncSessionState()
            }
        } else if display.isActive {
            display.remove()
        }
        onChange?()
    }

    // MARK: - 记忆持久化与外部切屏捕获

    private func rememberIfEnabled(width: Int, height: Int, hiDPI: Bool, label: String, slotName: String? = nil, forDevice explicitDevice: String? = nil) {
        guard let targetName = explicitDevice ?? controllerName, !targetName.isEmpty else { return }
        let choice = RememberedDisplayChoice.custom(width: width, height: height, hiDPI: hiDPI, label: label, slotName: slotName)
        let saved = store.updateIf { cfg in
            guard cfg.shouldRememberLastResolution else { return false }
            return cfg.recordChoice(choice, for: targetName)
        }
        if saved {
            Log.info("已为「\(targetName)」记住上次分辨率：\(choice.sizeLabel)\(slotName.map { "（槽位：\($0)）" } ?? "")")
        }
    }

    private func handleExternalModeChange(pixelWidth: Int, pixelHeight: Int, hiDPI: Bool) {
        guard !shuttingDown, connected, !store.config.paused, let name = controllerName else {
            onChange?()
            return
        }
        let updated = DeviceConfig(name: name, kind: .tablet, width: pixelWidth, height: pixelHeight, hiDPI: hiDPI, customEnabled: true)
        // 即使关闭跨会话记忆，本会话内用户在系统设置或 UU 里改过的分辨率也应写入 manualOverride，防止 5s 后 AX 轮询强行打回静态配置
        setOverridePolicy(.manual(updated))
        rememberIfEnabled(width: pixelWidth, height: pixelHeight, hiDPI: hiDPI, label: "系统/UU 调整", forDevice: name)
        onChange?()
    }

    // MARK: - 菜单、校准器与 HTTP 同步操作

    @discardableResult
    func setPaused(_ paused: Bool) -> Bool {
        guard !shuttingDown else { return false }
        guard store.update({ $0.paused = paused }) else {
            Log.info("❌ 保存暂停状态失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            onChange?()
            return false
        }
        cancelGraceRetention()
        if paused {
            resetIdentificationProbes()
            setOverridePolicy(.automatic)
            display.remove()
        } else if connected {
            handleConnect()
        } else {
            applyKeepWarmIfIdle()
        }
        onChange?()
        return true
    }

    /// 菜单栏手动切换虚拟屏规格（传入 nil 则恢复自动按设备匹配）
    func applyManualOverride(_ cfg: DeviceConfig?, slotName: String? = nil, remember: Bool = true) {
        guard !shuttingDown else { return }
        cancelGraceRetention()

        if let cfg {
            resetIdentificationProbes()
            let effective = DeviceConfig(
                name: controllerName ?? cfg.name,
                kind: cfg.kind,
                width: cfg.width,
                height: cfg.height,
                hiDPI: cfg.hiDPI,
                customEnabled: true
            )
            setOverridePolicy(.manual(effective))
            Log.info("手动切换虚拟屏规格：\(cfg.name) (\(effective.sizeLabel))")
            display.create(effective)
            if remember && connected {
                rememberIfEnabled(
                    width: effective.effectivePixels.width,
                    height: effective.effectivePixels.height,
                    hiDPI: effective.hiDPI,
                    label: cfg.name,
                    slotName: slotName
                )
            }
            onChange?()
            return
        }

        setOverridePolicy(.automatic)
        Log.info("恢复自动按设备匹配虚拟屏")
        if connected && !store.config.paused {
            if let name = simulatedName ?? controllerName ?? monitor.currentController {
                resolve(name)
            } else {
                display.remove()
                onChange?()
            }
        } else if !connected && !store.config.paused {
            applyKeepWarmIfIdle()
        } else {
            display.remove()
            onChange?()
        }
    }

    /// 菜单栏显式选择「本机屏幕 / 不调整」；若开启记忆且已识别控制端，记为 .noAdjust 避免下次强行切屏
    func selectNoAdjustForCurrentSession(remember: Bool = true) {
        guard !shuttingDown else { return }
        resetIdentificationProbes()
        // 仅在活跃远控会话中标记 .noAdjust，离线点选保持 .automatic 绝不泄漏到下次未知连入
        setOverridePolicy(connected ? .noAdjust : .automatic)
        cancelGraceRetention()

        if remember, let name = controllerName {
            let saved = store.updateIf { cfg in
                guard cfg.shouldRememberLastResolution else { return false }
                return cfg.recordChoice(.noAdjust(), for: name)
            }
            if saved {
                Log.info("已为「\(name)」记住：使用本机屏幕（不调整）")
            }
        }
        display.remove()
        onChange?()
    }

    @discardableResult
    func forgetRememberedForCurrentDevice() -> Bool {
        guard !shuttingDown, let name = controllerName else { return false }
        let saved = store.update { _ = $0.forgetRememberedChoice(for: name) }
        guard saved else {
            Log.info("❌ 忘记「\(name)」上次分辨率记忆失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            onChange?()
            return false
        }
        setOverridePolicy(.automatic)
        Log.info("已忘记「\(name)」的上次分辨率记忆")
        if connected && !store.config.paused {
            resolve(name)
        } else {
            onChange?()
        }
        return true
    }

    /// 未知设备连入并已有活跃虚拟屏时，一键保存当前规格为该设备配置与记忆（写盘失败回滚时明确返回 false 并记录错误）
    @discardableResult
    func saveCurrentSpecForCurrentDevice() -> Bool {
        guard !shuttingDown, let name = controllerName, let active = display.current, active.hasSize else { return false }
        let ep = active.effectivePixels
        let saved = store.updateIf { cfg in
            cfg.saveCurrentSpec(width: ep.width, height: ep.height, hiDPI: active.hiDPI, for: name)
        }
        if saved {
            Log.info("已为「\(name)」保存当前虚拟屏规格：\(active.sizeLabel)")
        } else {
            let detail = store.lastSaveError ?? "设备名无效或已达设备上限"
            Log.info("❌ 保存「\(name)」当前虚拟屏规格失败（已回滚）：\(detail)")
        }
        onChange?()
        return saved
    }

    @discardableResult
    func setRememberLastResolution(_ on: Bool) -> Bool {
        guard !shuttingDown else { return false }
        guard store.update({ $0.rememberLastResolution = on }) else {
            Log.info("❌ 保存自动记住分辨率设置失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            onChange?()
            return false
        }
        Log.info("设置：自动记住各设备上次分辨率 → \(on ? "开" : "关")")
        onChange?()
        return true
    }

    /// 校准器实时预览应用（不立即写盘，保存按钮再持久化）
    func applyCalibrationPreview(width: Int, height: Int, hiDPI: Bool) {
        guard !shuttingDown else { return }
        guard DeviceConfig.validSize.contains(width), DeviceConfig.validSize.contains(height) else { return }
        let name = controllerName ?? display.current?.name ?? "窗口校准"
        let cfg = DeviceConfig(name: name, kind: .tablet, width: width, height: height, hiDPI: hiDPI, customEnabled: true)
        applyManualOverride(cfg, remember: false)
    }

    /// 校准器保存或 HTTP `POST /v1/fit-window` 调用：校验输入、原子持久化并应用分辨率；
    /// 命名槽位超限、超长、关机态或配置落盘失败明确返回 ok=false / saved=false，绝不静默截断、分裂内存与磁盘或误报已保存。
    @discardableResult
    func applyWindowFit(
        device: String?,
        width: Int,
        height: Int,
        hiDPI: Bool,
        save: Bool,
        slotName: String?
    ) -> (ok: Bool, width: Int, height: Int, logicalWidth: Int, logicalHeight: Int, hiDPI: Bool, saved: Bool, remembered: Bool, device: String?, slotName: String?, errorCode: WindowFitErrorCode?, errorMessage: String?) {
        let alignedW = width & ~1
        let alignedH = height & ~1
        let fallbackLogicalW = hiDPI ? alignedW / 2 : alignedW
        let fallbackLogicalH = hiDPI ? alignedH / 2 : alignedH

        guard !shuttingDown else {
            return (
                false, alignedW, alignedH, fallbackLogicalW, fallbackLogicalH, hiDPI, false, false,
                AppConfig.sanitizeDeviceName(device) ?? AppConfig.sanitizeDeviceName(controllerName),
                AppConfig.sanitizeSlotName(slotName),
                .shuttingDown,
                "服务正在退出，暂不接受窗口适配请求"
            )
        }

        let currentController = controllerName
        let outcome: WindowFitSaveOutcome
        do {
            outcome = try store.tryUpdate { appCfg in
                appCfg.applyWindowFitPersistence(
                    device: device,
                    fallbackController: currentController,
                    width: alignedW,
                    height: alignedH,
                    hiDPI: hiDPI,
                    save: save,
                    slotName: slotName
                )
            }
        } catch {
            Log.info("❌ 窗口适配配置落盘失败（已回滚内存状态）：\(error.localizedDescription)")
            return (
                false, alignedW, alignedH, fallbackLogicalW, fallbackLogicalH, hiDPI, false, false,
                AppConfig.sanitizeDeviceName(device) ?? AppConfig.sanitizeDeviceName(currentController),
                AppConfig.sanitizeSlotName(slotName),
                .persistFailed,
                error.localizedDescription
            )
        }

        guard outcome.ok else {
            Log.info("⚠️ 拒绝窗口适配请求：\(outcome.errorMessage ?? outcome.errorCode?.rawValue ?? "invalid_request")")
            return (
                false, alignedW, alignedH, fallbackLogicalW, fallbackLogicalH, hiDPI, false, false,
                outcome.device, outcome.slotName, outcome.errorCode, outcome.errorMessage
            )
        }

        let displayName = outcome.device ?? "窗口适配"
        let cfg = DeviceConfig(name: displayName, kind: .tablet, width: alignedW, height: alignedH, hiDPI: hiDPI, customEnabled: true)

        resetIdentificationProbes()
        cancelGraceRetention()
        setOverridePolicy(.manual(cfg))
        display.create(cfg)

        let ls = cfg.logicalSize
        Log.info("窗口适配应用：\(displayName) → \(cfg.sizeLabel)\(outcome.slotName.map { " [\($0)]" } ?? "")\(outcome.saved ? "（已保存）" : "")")
        onChange?()
        return (
            true, alignedW, alignedH, ls.width, ls.height, hiDPI, outcome.saved, outcome.remembered,
            outcome.device, outcome.slotName, nil, outcome.errorMessage
        )
    }

    /// 锁定当前逻辑显示大小，一键在 1x 标准与 2x 高清 (HiDPI) 之间原地平滑切换
    @discardableResult
    func toggleCurrentHiDPI() -> Bool {
        guard !shuttingDown, let info = currentHiDPIToggleInfo, info.canToggle else { return false }
        let targetName = controllerName ?? display.current?.name ?? "当前屏幕"
        let baseKind = display.current?.kind ?? store.device(named: targetName)?.kind ?? .computer
        let nextCfg = DeviceConfig(
            name: targetName,
            kind: baseKind,
            width: info.targetPixelWidth,
            height: info.targetPixelHeight,
            hiDPI: info.targetHiDPI,
            customEnabled: true
        )
        Log.info("一键切换高清模式：显示 \(info.logicalWidth)×\(info.logicalHeight) → \(info.targetHiDPI ? "2x 高清" : "1x 标准")（\(info.targetPixelWidth)×\(info.targetPixelHeight)）")
        applyManualOverride(nextCfg, slotName: nil, remember: true)
        return true
    }

    /// 顶栏快捷升级：当前活跃屏为 1x 时原地升级为同逻辑大小的 2x 高清虚拟屏
    @discardableResult
    func upgradeCurrentTo2xHiDPI() -> Bool {
        guard canUpgradeCurrentTo2xHiDPI else { return false }
        return toggleCurrentHiDPI()
    }

    /// 配置变更后，若正在被控则按新配置重新应用；否则刷新待机保活。
    /// 若用户刚刚在设置页修改的是当前正在连接的设备，主动解除陈旧的 manualOverride / sessionNoAdjust 并立即生效。
    func configChanged(editedDeviceNames: Set<String> = []) {
        guard !shuttingDown else { return }
        let activeName = simulatedName ?? controllerName ?? monitor.currentController
        let editedCurrentDevice: Bool
        if let activeName, !editedDeviceNames.isEmpty {
            let activeNorm = AppConfig.normalizeKey(activeName)
            editedCurrentDevice = editedDeviceNames.contains { raw in
                raw == activeName || (!activeNorm.isEmpty && AppConfig.normalizeKey(raw) == activeNorm)
            }
        } else {
            editedCurrentDevice = false
        }

        if editedCurrentDevice && (manualOverride != nil || sessionNoAdjust) {
            Log.info("当前连接设备「\(activeName ?? "")」的默认配置已更新，自动解除旧手动覆盖并立即应用新规格")
            setOverridePolicy(.automatic)
        }

        if manualOverride != nil {
            display.syncSessionState()
            onChange?()
            return
        }
        if connected, !store.config.paused {
            if let name = activeName {
                resolve(name)
            } else {
                handleConnect()
            }
        } else {
            applyKeepWarmIfIdle()
        }
        onChange?()
    }

    /// 一键切换当前虚拟屏横竖屏（快捷键 ⌃⌥⌘0 / 菜单栏；以 manualOverride 为唯一真相源，绝不再二次翻转；并同步结束断线宽限防止定时器误删）
    func swapOrientation() {
        guard !shuttingDown, display.isActive, let current = display.current, current.width != current.height else { return }
        var flipped = current
        flipped.width = current.height
        flipped.height = current.width
        resetIdentificationProbes()
        cancelGraceRetention()
        setOverridePolicy(.manual(flipped))
        Log.info("横竖屏互换：\(current.sizeLabel) → \(flipped.sizeLabel)")
        display.create(flipped)
        if connected {
            rememberIfEnabled(
                width: flipped.effectivePixels.width,
                height: flipped.effectivePixels.height,
                hiDPI: flipped.hiDPI,
                label: "\(flipped.name)（横竖互换）"
            )
        }
        onChange?()
    }

    /// 快捷键 ⌃⌥⌘9 / 菜单：立即恢复物理屏与内建屏亮度，同时解除 wedged / 布局还原放弃态
    func restorePhysical() {
        Log.info("手动恢复物理屏与内建屏亮度")
        display.restorePhysicalNow(override: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 * timeScale) { [weak self] in self?.onChange?() }
    }

    @discardableResult
    func clearResidualRecovery() -> (cleared: Bool, message: String) {
        let res = display.clearResidualMarkers()
        onChange?()
        return res
    }

    @discardableResult
    func clearBuiltInRecoveryAlert() -> Bool {
        let ok = display.clearBuiltInRecoveryAlert()
        onChange?()
        return ok
    }

    @discardableResult
    func setDisablePhysical(_ on: Bool) -> Bool {
        guard !shuttingDown else { return false }
        let saved = store.update { $0.disablePhysical = on }
        if !saved {
            Log.info("❌ 保存关闭物理屏设置失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            if !on {
                // 写盘失败导致 disablePhysical 回滚为 true，必须以 override=true 强制恢复物理屏，避免无效果空转
                display.restorePhysicalNow(override: true)
            }
            onChange?()
            return false
        }
        if on {
            if physicalDisableAllowed { display.disablePhysicalIfNeeded() }
        } else {
            display.restorePhysicalNow(override: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 * timeScale) { [weak self] in self?.onChange?() }
        return true
    }

    @discardableResult
    func setAllowDisableBuiltIn(_ on: Bool) -> Bool {
        guard !shuttingDown else { return false }
        guard store.update({ $0.allowDisableBuiltIn = on }) else {
            Log.info("❌ 保存允许软关闭内建屏设置失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            onChange?()
            return false
        }
        Log.info("设置：允许软关闭内建屏 → \(on ? "开（高风险）" : "关（推荐）")")
        if on && physicalDisableAllowed {
            display.disablePhysicalIfNeeded()
        } else if !on {
            display.syncSessionState()
        }
        onChange?()
        return true
    }

    @discardableResult
    func setDimBuiltInDisplay(_ on: Bool) -> Bool {
        guard !shuttingDown else { return false }
        let saved = store.update { $0.dimBuiltInDisplay = on }
        if !saved {
            Log.info("❌ 保存内建屏隐私暗屏设置失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            if !on {
                display.restoreBuiltInBrightnessNow(reason: "关闭隐私暗屏")
            }
            onChange?()
            return false
        }
        Log.info("设置：内建屏隐私暗屏 → \(on ? "开" : "关")")
        if !on {
            display.restoreBuiltInBrightnessNow(reason: "关闭隐私暗屏")
        }
        display.syncSessionState(resetDimPause: on)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 * timeScale) { [weak self] in self?.onChange?() }
        return true
    }

    func shutdown(completion: @escaping () -> Void) {
        guard lifecycle != .shuttingDown else {
            display.remove(completion: completion)
            return
        }
        transitionLifecycle(to: .shuttingDown)
        sessionEpoch &+= 1
        cancelTimers()
        graceState.cancel()
        if let wakeObserver {
            wakeNotificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let systemWakeObserver {
            wakeNotificationCenter.removeObserver(systemWakeObserver)
            self.systemWakeObserver = nil
        }
        monitor.stop()
        display.remove(completion: completion)
    }
}
