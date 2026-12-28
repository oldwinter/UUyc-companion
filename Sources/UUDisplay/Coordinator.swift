// 连入/断开 → 按优先级解析分辨率（会话操作 → 按设备记忆 → 静态配置 → 容错回退）→ 建屏/原地变焦/宽限复用/还原
import AppKit

final class Coordinator {
    let monitor: UUMonitor
    let display: DisplayManager
    private let store: ConfigStore

    init(
        store: ConfigStore = .shared,
        display: DisplayManager = DisplayManager(),
        monitor: UUMonitor = UUMonitor(isUURunning: { UUReader.app != nil })
    ) {
        self.store = store
        self.display = display
        self.monitor = monitor
    }

    /// 状态变化时通知菜单栏刷新
    var onChange: (() -> Void)?

    private(set) var controllerName: String?
    /// 当前远控会话（或手动预览）内用户通过菜单栏/校准器/HTTP 指定的虚拟屏规格，优先于自动识别
    private(set) var manualOverride: DeviceConfig?
    /// 当前远控会话内用户显式选择了「本机屏幕 / 不调整」
    private(set) var sessionNoAdjust = false
    /// 断线虚拟屏复用宽限期状态
    private(set) var graceState = DisconnectGraceState()
    var lastOpenedSettingsPane: SettingsPane?

    private var uuWindowRetries = 0
    private var openingUUWindow = false
    private var uuRetryWorkItem: DispatchWorkItem?
    private var unknownFallbackWorkItem: DispatchWorkItem?
    private var graceWorkItem: DispatchWorkItem?
    private var swappedOrientation = false
    private var shuttingDown = false
    private var wakeObserver: NSObjectProtocol?

    /// 调试：模拟连入的控制端名称（不读 UU）
    var simulatedName: String?

    var connected: Bool { monitor.connected || simulatedName != nil }

    deinit {
        cancelTimers()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    func start() {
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
        display.recoverIfNeeded()
        monitor.onConnect = { [weak self] in self?.handleConnect() }
        monitor.onDisconnect = { [weak self] in self?.handleDisconnect() }
        monitor.onControllersUpdate = { [weak self] controllers in self?.handleControllersUpdate(controllers) }
        monitor.onTrustChange = { [weak self] _ in self?.onChange?() }
        monitor.start()
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Log.info("检测到屏幕唤醒，立即检查显示恢复与远控状态")
                self?.monitor.poke()
                self?.display.pokeAfterWake()
                self?.onChange?()
            }
        }
        applyKeepWarmIfIdle()
    }

    private func cancelTimers() {
        uuRetryWorkItem?.cancel()
        uuRetryWorkItem = nil
        unknownFallbackWorkItem?.cancel()
        unknownFallbackWorkItem = nil
        graceWorkItem?.cancel()
        graceWorkItem = nil
    }

    /// 开关打开、处于远控会话且私有 API 可用时才关闭物理屏；待机保活（keepWarm）期间绝不熄灭物理屏
    var physicalDisableAllowed: Bool {
        connected && store.config.shouldDisablePhysical && PhysicalDisplays.available
    }

    /// 处于远控会话且用户启用内建屏隐私暗屏，同时存在在线内建屏时生效
    var builtInDimAllowed: Bool {
        connected && store.config.shouldDimBuiltInDisplay && PhysicalDisplays.currentHostProfile().hasBuiltInOnline
    }

    var canSwapOrientation: Bool {
        guard display.isActive, let current = display.current else { return false }
        return current.width != current.height
    }

    var swappedSizeText: String? {
        guard canSwapOrientation, let current = display.current else { return nil }
        var flipped = current
        flipped.width = current.height
        flipped.height = current.width
        let ep = flipped.effectivePixels
        return "\(ep.width)×\(ep.height)"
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
            || PhysicalDisplays.hasRetryablePending
            || display.hasSavedStates
            || display.wedged
    }

    var preferredSettingsPane: SettingsPane? {
        if !UUReader.isTrusted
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
        if !UUReader.isTrusted && simulatedName == nil {
            if connected {
                if let c = display.current, display.isActive, manualOverride != nil {
                    return ("远控已连接 · 手动虚拟屏 \(c.sizeLabel)", "缺少辅助功能权限，可授予权限以恢复自动识别")
                }
                return ("⚠️ 远控已连接 · 缺少辅助功能权限", "无法自动识别设备，请授权或在下方手动切屏")
            }
            if let c = display.current, display.isActive {
                return ("⚠️ 缺少辅助功能权限", "待机虚拟屏 \(c.sizeLabel) · 暂无法自动识别设备")
            }
            return ("⚠️ 缺少辅助功能权限", "暂无法自动识别控制端设备")
        }
        if !connected {
            if graceState.active, let c = display.current, display.isActive {
                let who = graceState.deviceName ?? "上次设备"
                return ("断线宽限保留中 · \(c.sizeLabel)", "若「\(who)」在宽限期内重连将直接复用虚拟屏")
            }
            if let c = display.current, display.isActive {
                if manualOverride != nil {
                    return ("手动虚拟屏 \(c.sizeLabel)", c.detailSummary)
                }
                return ("待机就绪 · 虚拟屏已预备 \(c.sizeLabel)", c.detailSummary)
            }
            return ("等待其它设备连接中", nil)
        }
        let who = controllerName ?? "未知设备"
        if let c = display.current, display.isActive {
            let mode = manualOverride != nil ? "手动指定" : "虚拟屏已匹配"
            var tags: [String] = [c.detailSummary]
            if display.physicalOff { tags.append("外接物理屏已软关闭") }
            if display.builtInDimmed { tags.append("内建屏已隐私暗屏") }
            return ("\(who) 已连接 · \(mode) \(c.sizeLabel)", tags.joined(separator: " · "))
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
                if !self.store.config.shouldFallbackToLastOnUnknown {
                    Log.info("重连后未识别到控制端名称，结束宽限期保留并清理虚拟屏")
                    self.display.remove()
                }
                self.onChange?()
            }
            graceWorkItem = settleGrace
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: settleGrace)
        }
        onChange?()
        guard !store.config.paused else { return }
        openUUWindowOnceIfNeeded()
        scheduleUnknownFallbackIfNeeded()
    }

    func handleDisconnect() {
        uuRetryWorkItem?.cancel()
        uuRetryWorkItem = nil
        unknownFallbackWorkItem?.cancel()
        unknownFallbackWorkItem = nil
        graceWorkItem?.cancel()
        graceWorkItem = nil

        let previousController = controllerName
        controllerName = nil
        manualOverride = nil
        sessionNoAdjust = false
        uuWindowRetries = 0
        openingUUWindow = false
        swappedOrientation = false

        // 无论是否进入宽限期，断线瞬间立刻还原内建屏背光亮度，避免本地用户黑屏
        if display.builtInDimmed {
            display.restoreBuiltInBrightnessNow(reason: "远程断开")
        }

        if !shuttingDown, !store.config.paused, let warm = keepWarmConfig() {
            graceState.cancel()
            if display.physicalOff || PhysicalDisplays.hasRetryablePending || display.hasSavedStates {
                display.restorePhysicalNow(override: false)
            }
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
            // 若软关了外接物理屏，宽限期先恢复物理屏并将主屏交还物理屏
            if display.physicalOff || PhysicalDisplays.hasRetryablePending {
                display.restorePhysicalNow(override: false)
            } else {
                display.syncSessionState()
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard !self.connected, self.graceState.active else { return }
                self.graceState.cancel()
                Log.info("断线宽限期满未重连，正常移除虚拟屏")
                self.display.remove()
                self.onChange?()
            }
            graceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(graceSec), execute: work)
            onChange?()
            return
        }

        graceState.cancel()
        display.remove()
        onChange?()
    }

    private func handleControllersUpdate(_ controllers: [String]?) {
        guard !shuttingDown, connected, !store.config.paused, simulatedName == nil else { return }
        if let name = controllers?.first ?? monitor.currentController {
            uuRetryWorkItem?.cancel()
            uuRetryWorkItem = nil
            unknownFallbackWorkItem?.cancel()
            unknownFallbackWorkItem = nil
            resolve(name)
        } else if controllers == nil, controllerName == nil {
            openUUWindowOnceIfNeeded()
        }
    }

    /// 唤醒/未读到控制端名容错：首次打开 UU 主窗口；若 2 秒仍未读到设备名，自动补试 1 次
    private func openUUWindowOnceIfNeeded() {
        guard uuWindowRetries < 2, !openingUUWindow, UUReader.isTrusted, simulatedName == nil else { return }
        openingUUWindow = true
        let attempt = uuWindowRetries + 1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let hasWindow = UUReader.hasMainWindow
            var didTry = false
            if !hasWindow || attempt > 1 {
                Log.info("UU 主窗口未读到控制端名，异步尝试唤起（第 \(attempt)/2 次）")
                UUReader.showMainWindow()
                didTry = true
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.openingUUWindow = false
                if didTry { self.uuWindowRetries = attempt }
                guard self.connected, self.controllerName == nil, !self.shuttingDown, !self.store.config.paused else { return }
                self.monitor.poke()
                if self.uuWindowRetries < 2 {
                    self.uuRetryWorkItem?.cancel()
                    let retry = DispatchWorkItem { [weak self] in
                        guard let self, self.connected, self.controllerName == nil, !self.shuttingDown else { return }
                        self.openUUWindowOnceIfNeeded()
                    }
                    self.uuRetryWorkItem = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: retry)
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: work)
    }

    private func resolve(_ name: String) {
        guard !store.config.paused else { return }
        if controllerName != name {
            if manualOverride == nil { swappedOrientation = false }
            sessionNoAdjust = false
            controllerName = name
            Log.info("控制端：\(name)")
        }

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
            let effective = applySwapped(cfg)
            let outcome = graceState.handleReconnect(resolvedConfig: effective)
            if case .reuseExisting = outcome, display.matches(effective) {
                Log.info("♻️ 宽限期内同一设备重连，直接复用现有虚拟屏 \(effective.sizeLabel)（来源：\(source.rawValue)）")
                display.syncSessionState()
                onChange?()
                return
            }
            applyResolved(effective)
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

    private func applySwapped(_ cfg: DeviceConfig) -> DeviceConfig {
        guard swappedOrientation else { return cfg }
        var copy = cfg
        copy.width = cfg.height
        copy.height = cfg.width
        return copy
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
        guard connected, !store.config.paused, let name = controllerName else {
            onChange?()
            return
        }
        let updated = DeviceConfig(name: name, kind: .tablet, width: pixelWidth, height: pixelHeight, hiDPI: hiDPI, customEnabled: true)
        if manualOverride != nil {
            manualOverride = updated
        }
        rememberIfEnabled(width: pixelWidth, height: pixelHeight, hiDPI: hiDPI, label: "系统/UU 调整", forDevice: name)
        onChange?()
    }

    // MARK: - 菜单、校准器与 HTTP 同步操作

    @discardableResult
    func setPaused(_ paused: Bool) -> Bool {
        guard store.update({ $0.paused = paused }) else {
            Log.info("❌ 保存暂停状态失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            onChange?()
            return false
        }
        graceWorkItem?.cancel()
        graceWorkItem = nil
        graceState.cancel()
        if paused {
            manualOverride = nil
            sessionNoAdjust = false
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
        swappedOrientation = false
        sessionNoAdjust = false
        graceWorkItem?.cancel()
        graceWorkItem = nil
        graceState.cancel()

        if let cfg {
            let effective = DeviceConfig(
                name: controllerName ?? cfg.name,
                kind: cfg.kind,
                width: cfg.width,
                height: cfg.height,
                hiDPI: cfg.hiDPI,
                customEnabled: true
            )
            manualOverride = effective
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

        manualOverride = nil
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
        swappedOrientation = false
        manualOverride = nil
        sessionNoAdjust = true
        graceWorkItem?.cancel()
        graceWorkItem = nil
        graceState.cancel()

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
        guard let name = controllerName else { return false }
        let saved = store.update { _ = $0.forgetRememberedChoice(for: name) }
        guard saved else {
            Log.info("❌ 忘记「\(name)」上次分辨率记忆失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            onChange?()
            return false
        }
        manualOverride = nil
        sessionNoAdjust = false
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
        guard let name = controllerName, let active = display.current, active.hasSize else { return false }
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
        guard store.update({ $0.rememberLastResolution = on }) else {
            Log.info("❌ 保存自动记住分辨率设置失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            onChange?()
            return false
        }
        Log.info("设置：自动记住各设备上次分辨率 → \(on ? "开" : "关")")
        onChange?()
        return true
    }

    func applySlot(_ slot: NamedDisplaySlot, for deviceName: String) {
        let cfg = slot.toDeviceConfig(deviceName: deviceName)
        applyManualOverride(cfg, slotName: slot.name, remember: true)
    }

    /// 校准器实时预览应用（不立即写盘，保存按钮再持久化）
    func applyCalibrationPreview(width: Int, height: Int, hiDPI: Bool) {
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

        swappedOrientation = false
        sessionNoAdjust = false
        graceWorkItem?.cancel()
        graceWorkItem = nil
        graceState.cancel()
        manualOverride = cfg
        display.create(cfg)

        let ls = cfg.logicalSize
        Log.info("窗口适配应用：\(displayName) → \(cfg.sizeLabel)\(outcome.slotName.map { " [\($0)]" } ?? "")\(outcome.saved ? "（已保存）" : "")")
        onChange?()
        return (
            true, alignedW, alignedH, ls.width, ls.height, hiDPI, outcome.saved, outcome.remembered,
            outcome.device, outcome.slotName, nil, outcome.errorMessage
        )
    }

    /// 配置变更后，若正在被控则按新配置重新应用；否则刷新待机保活
    func configChanged() {
        swappedOrientation = false
        if manualOverride != nil {
            display.syncSessionState()
            onChange?()
            return
        }
        if connected, !store.config.paused {
            if let name = simulatedName ?? controllerName ?? monitor.currentController {
                resolve(name)
            } else {
                handleConnect()
            }
        } else {
            applyKeepWarmIfIdle()
        }
        onChange?()
    }

    /// 一键切换当前虚拟屏横竖屏（快捷键 ⌃⌥⌘0 / 菜单栏；开启记忆时同步更新该设备上次分辨率）
    func swapOrientation() {
        guard display.isActive, let current = display.current, current.width != current.height else { return }
        swappedOrientation.toggle()
        var flipped = current
        flipped.width = current.height
        flipped.height = current.width
        manualOverride = flipped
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

    /// 快捷键 ⌃⌥⌘9 / 菜单：立即恢复物理屏与内建屏亮度
    func restorePhysical() {
        Log.info("手动恢复物理屏与内建屏亮度")
        display.restorePhysicalNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.onChange?() }
    }

    func retryRecovery() {
        Log.info("手动触发恢复检查")
        display.retryRecovery()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.onChange?() }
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
        let saved = store.update { $0.disablePhysical = on }
        if !saved {
            Log.info("❌ 保存关闭物理屏设置失败（已回滚）：\(store.lastSaveError ?? "unknown_error")")
            if !on {
                display.restorePhysicalNow(override: false)
            }
            onChange?()
            return false
        }
        if on {
            if physicalDisableAllowed { display.disablePhysicalIfNeeded() }
        } else {
            display.restorePhysicalNow(override: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.onChange?() }
        return true
    }

    @discardableResult
    func setAllowDisableBuiltIn(_ on: Bool) -> Bool {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.onChange?() }
        return true
    }

    func shutdown(completion: @escaping () -> Void) {
        shuttingDown = true
        cancelTimers()
        graceState.cancel()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        monitor.stop()
        display.remove(completion: completion)
    }
}
