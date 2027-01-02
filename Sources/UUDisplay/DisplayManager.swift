// 虚拟屏与物理屏的显示拓扑管理：目标状态 + 逐步收敛 + 原地变焦 + 内建屏保护与隐私暗屏 + 外部切屏捕获
// 关键保障：
//   1. 虚拟屏使用确定性 FNV-1a serialNum，避免每次建屏在 /Library/ColorSync/Profiles/Displays/ 生成新 ICC 文件
//   2. 只对真实物理屏（排除 0x5555 虚拟屏与 'unkn'/'virt' 无头占位屏）记录完整分辨率与原点，成功还原后才删除 session.json
//   3. 软关闭物理屏默认跳过内建屏（CGDisplayIsBuiltin != 0），避免 Apple Silicon（尤其 M3）1001 不可软恢复黑屏；
//      支持独立的「内建屏背光调至 0（隐私暗屏）」无损模式
//   4. 虚拟屏优先尝试原地 CGVirtualDisplay.apply(settings) 变焦（经 macOS 27.2.1 实测 HiDPI 原地切换稳定且可干净释放），
//      如校验实际模式不符或超出上限则自动回退安全重建流程（绝不对虚拟屏调用 CGConfigureDisplayWithDisplayMode，防止锁死释放）
//   5. 笔记本/外接屏主机在待机 keepWarm 或断线宽限期内不抢占主屏；进入远控会话后再切主屏
#if canImport(CGVirtualDisplayBridge)
import CGVirtualDisplayBridge
#endif
import CoreGraphics
import Foundation

struct SavedDisplayState: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Int?
    var height: Int?
    var pixelWidth: Int?
    var pixelHeight: Int?
    var refreshRate: Double?

    func matches(_ id: CGDirectDisplayID) -> Bool {
        let origin = CGDisplayBounds(id).origin
        if abs(origin.x - x) > 1.0 || abs(origin.y - y) > 1.0 { return false }
        if let w = width, let h = height {
            guard let mode = CGDisplayCopyDisplayMode(id) else { return false }
            if mode.width != w || mode.height != h { return false }
            if let pw = pixelWidth, let ph = pixelHeight,
               (mode.pixelWidth != pw || mode.pixelHeight != ph) {
                return false
            }
        }
        return true
    }
}

protocol VirtualDisplayHandle: AnyObject {
    var displayID: CGDirectDisplayID { get }
    func applyDisplaySettings(_ settings: CGVirtualDisplaySettings) -> Bool
}

extension CGVirtualDisplay: VirtualDisplayHandle {
    func applyDisplaySettings(_ settings: CGVirtualDisplaySettings) -> Bool {
        apply(settings)
    }
}

final class DisplayManager {
    /// 通用有界重试与休眠退避状态机（消除各恢复/操作子系统散落的 failCount + pausedUntilWake + gaveUp 布尔组合）
    struct RetryGate: Equatable {
        enum State: Equatable {
            case ready(failures: Int)
            case sleeping(priorFailures: Int)
            case exhausted
        }

        let maxRetries: Int
        let wakeResetsExhausted: Bool
        private(set) var state: State = .ready(failures: 0)

        init(maxRetries: Int, wakeResetsExhausted: Bool = true) {
            self.maxRetries = max(1, maxRetries)
            self.wakeResetsExhausted = wakeResetsExhausted
        }

        static func canTransition(from: State, to: State, maxRetries: Int, wakeResetsExhausted: Bool) -> Bool {
            let cap = max(1, maxRetries)
            switch (from, to) {
            case (.ready, .ready(0)):
                return true
            case (.ready(let n), .ready(let m)):
                return m == n + 1 && m < cap
            case (.ready(let n), .exhausted):
                return n + 1 >= cap
            case (.ready(let n), .sleeping(let p)):
                return p == n
            case (.sleeping(let p), .ready(let m)):
                return m == p || m == 0
            case (.exhausted, .ready(0)):
                return true
            default:
                return from == to
            }
        }

        var canAttempt: Bool {
            if case .ready = state { return true }
            return false
        }

        var isExhausted: Bool { state == .exhausted }

        var isSleeping: Bool {
            if case .sleeping = state { return true }
            return false
        }

        var failureCount: Int {
            switch state {
            case .ready(let n): return n
            case .sleeping(let p): return p
            case .exhausted: return maxRetries
            }
        }

        private mutating func transition(to next: State) {
            precondition(
                Self.canTransition(from: state, to: next, maxRetries: maxRetries, wakeResetsExhausted: wakeResetsExhausted),
                "Invalid RetryGate transition: \(state) -> \(next) (max=\(maxRetries))"
            )
            state = next
        }

        mutating func recordSuccess() {
            transition(to: .ready(failures: 0))
        }

        /// 记录一次失败；返回 true 表示刚刚触达上限进入 `.exhausted`
        @discardableResult
        mutating func recordFailure() -> Bool {
            switch state {
            case .ready(let n):
                let nextCount = n + 1
                if nextCount >= maxRetries {
                    transition(to: .exhausted)
                    return true
                }
                transition(to: .ready(failures: nextCount))
                return false
            case .sleeping, .exhausted:
                return false
            }
        }

        mutating func pauseForSleep() {
            if case .ready(let n) = state {
                transition(to: .sleeping(priorFailures: n))
            }
        }

        /// 唤醒事件：解除 `.sleeping(p)`；若 `wakeResetsExhausted == true` 则同时重置 `.exhausted`/失败计数
        mutating func onWake() {
            switch state {
            case .sleeping(let p):
                transition(to: .ready(failures: wakeResetsExhausted ? 0 : p))
            case .exhausted, .ready:
                if wakeResetsExhausted {
                    transition(to: .ready(failures: 0))
                }
            }
        }

        mutating func reset() {
            transition(to: .ready(failures: 0))
        }

        mutating func resetIf(_ condition: Bool) {
            if condition {
                reset()
            }
        }
    }

    /// 带代际校验的异步重试门禁（用于内建屏亮度异步恢复，自动丢弃过期回调）
    struct VersionedRetryGate: Equatable {
        private(set) var gate: RetryGate
        private(set) var generation: UInt64 = 0

        init(maxRetries: Int = 1, wakeResetsExhausted: Bool = true) {
            self.gate = RetryGate(maxRetries: maxRetries, wakeResetsExhausted: wakeResetsExhausted)
        }

        var canAttempt: Bool { gate.canAttempt }
        var isExhausted: Bool { gate.isExhausted }

        mutating func beginAttempt() -> UInt64 {
            gate.reset()
            generation &+= 1
            return generation
        }

        mutating func complete(generation gen: UInt64, succeeded: Bool) {
            guard generation == gen else { return }
            if succeeded {
                gate.recordSuccess()
            } else {
                _ = gate.recordFailure()
            }
        }

        mutating func invalidateAndReset() {
            generation &+= 1
            gate.reset()
        }

        mutating func resetIfResolved(_ resolved: Bool) {
            gate.resetIf(resolved)
        }
    }

    /// 执行器运行模式（显式合并 recovering 与 wedged，杜绝隐式布尔组合漂移）
    enum ManagerMode: Equatable {
        case normal
        case recovering
        case wedged(resumeRecovering: Bool)

        var isWedged: Bool {
            if case .wedged = self { return true }
            return false
        }

        var isRecovering: Bool {
            self == .recovering
        }

        static func canTransition(from: ManagerMode, to: ManagerMode) -> Bool {
            switch (from, to) {
            case (.normal, .recovering),
                 (.normal, .wedged(false)),
                 (.recovering, .normal),
                 (.recovering, .wedged(true)),
                 (.wedged(true), .recovering),
                 (.wedged(false), .normal),
                 (.wedged(true), .normal):
                return true
            default:
                return from == to
            }
        }
    }

    /// 活跃虚拟屏聚合态：从类型层面保证 `(vd == nil) == (current == nil)`、上线观测、等待计数与每屏主屏重试生命周期严格同步
    struct ActiveVirtualDisplay {
        enum Phase: Equatable {
            case awaitingInitialOnline(tries: Int)
            case online
            case missingAfterOnline(tries: Int)

            static let maxOnlineWaitTries = 20

            static func canTransition(from: Phase, to: Phase) -> Bool {
                switch (from, to) {
                case (.awaitingInitialOnline(let n), .awaitingInitialOnline(let m)):
                    return m == n + 1 && m <= maxOnlineWaitTries
                case (.awaitingInitialOnline, .online):
                    return true
                case (.online, .missingAfterOnline(1)):
                    return true
                case (.missingAfterOnline(let n), .missingAfterOnline(let m)):
                    return m == n + 1 && m <= maxOnlineWaitTries
                case (.missingAfterOnline, .online):
                    return true
                default:
                    return from == to
                }
            }
        }

        let handle: any VirtualDisplayHandle
        var config: DeviceConfig
        let maxSize: (width: Int, height: Int)
        private(set) var phase: Phase = .awaitingInitialOnline(tries: 0)
        var mainPromoted = false
        var mainPromoteGate = RetryGate(maxRetries: DisplayManager.maxPhysicalRestoreRetries, wakeResetsExhausted: true)

        var displayID: CGDirectDisplayID { handle.displayID }

        /// 是否曾观测到真实上线（未首次上线前的瞬态 disabledFlag 由等待上线超时接管，绝不误杀）
        var hasEverBeenOnline: Bool {
            switch phase {
            case .awaitingInitialOnline: return false
            case .online, .missingAfterOnline: return true
            }
        }

        mutating func markOnline() {
            guard phase != .online else { return }
            precondition(Phase.canTransition(from: phase, to: .online))
            phase = .online
        }

        /// 记录一次等待上线轮询；超过 20 次上限（5 秒）返回 true 触发异常队列回收与防黑屏恢复
        mutating func recordOnlineWaitTick() -> Bool {
            switch phase {
            case .awaitingInitialOnline(let n):
                let next = n + 1
                if next > Phase.maxOnlineWaitTries { return true }
                let nextPhase = Phase.awaitingInitialOnline(tries: next)
                precondition(Phase.canTransition(from: phase, to: nextPhase))
                phase = nextPhase
                return false
            case .online:
                let nextPhase = Phase.missingAfterOnline(tries: 1)
                precondition(Phase.canTransition(from: phase, to: nextPhase))
                phase = nextPhase
                return false
            case .missingAfterOnline(let n):
                let next = n + 1
                if next > Phase.maxOnlineWaitTries { return true }
                let nextPhase = Phase.missingAfterOnline(tries: next)
                precondition(Phase.canTransition(from: phase, to: nextPhase))
                phase = nextPhase
                return false
            }
        }
    }

    static let vendorID: UInt32 = PhysicalDisplays.virtualVendorID
    /// 实测 macOS 27.2.1：maxPixels 6144×6144 支持跨尺寸原地 apply(settings) 并可干净释放
    static let defaultInPlaceMaxPixels = 6144
    static let maxPhysicalRestoreRetries = 3

    // 目标状态
    private var desired: DeviceConfig?
    private var shutdownCompletion: (() -> Void)?
    /// 是否应禁用物理屏（由 Coordinator 按连接态、设置决定）
    var shouldDisablePhysical: () -> Bool = { false }
    /// 是否允许软关闭内建屏（默认 false，保护 Apple Silicon 内建屏）
    var shouldAllowDisableBuiltIn: () -> Bool = { false }
    /// 是否在远控期间将内建屏背光调至 0（隐私暗屏）
    var shouldDimBuiltInDisplay: () -> Bool = { false }
    /// 当前是否处于活跃远控会话（仅远控期间长期持有防休眠、将虚拟屏设为主屏、启用暗屏/熄屏）
    var isRemoteSessionActive: () -> Bool = { false }
    /// 当系统设置或 UU 内部修改了当前虚拟屏分辨率并稳定后回调 (pixelWidth, pixelHeight, hiDPI)
    var onExternalModeChange: ((Int, Int, Bool) -> Void)?
    /// 虚拟屏上线/变焦/移除后回调，供窗口校准器同步边界参考框
    var onVirtualDisplayChange: ((CGDirectDisplayID?, DeviceConfig?) -> Void)?
    /// 后台异步恢复/告警核验完成后回调，通知菜单栏与设置页刷新
    var onStateRefreshNeeded: (() -> Void)?
    /// 用户手动恢复后，本次连接内不再禁用/调暗物理屏
    private var physicalOverride = false

    // 实际状态
    private var activeVD: ActiveVirtualDisplay?
    /// 换设备时的旧屏，等新屏成为主屏后释放
    private var retiring: [any VirtualDisplayHandle] = []
    /// 配置失败的虚拟屏，稳定后再释放（立即释放曾触发 WindowServer 崩溃）
    private var broken: [any VirtualDisplayHandle] = []
    /// 同一配置创建失败后不再重试，直到目标变化
    private var failedCfg: DeviceConfig?
    /// 同一配置原地变焦校验不符时记录，避免死循环原地重试，改为安全重建
    private var inPlaceFailedCfg: DeviceConfig?
    /// 建屏前各真实物理屏的完整状态（分辨率 + 原点），用于还原
    private var savedStates: [CGDirectDisplayID: SavedDisplayState] = [:]

    // 执行器与显式退避门禁
    private var busy = false
    private(set) var mode: ManagerMode = .normal
    private var bornAt: [CGDirectDisplayID: Date] = [:]
    private var serialByDisplayID: [CGDirectDisplayID: UInt32] = [:]
    private var releaseWaitStartByID: [CGDirectDisplayID: Date] = [:]
    /// 物理屏恢复连续失败达到上限后暂停自动重试并释放执行器，避免无限自旋卡死 busy=true（手动 restorePhysicalNow / 唤醒会重置）
    private var physicalRestoreGate = RetryGate(maxRetries: DisplayManager.maxPhysicalRestoreRetries, wakeResetsExhausted: true)
    private var disablePhysicalGate = RetryGate(maxRetries: DisplayManager.maxPhysicalRestoreRetries, wakeResetsExhausted: true)
    /// 布局还原门禁：物理屏休眠时进入 `.sleeping`（唤醒解除），连续失败 3 次进入 `.exhausted`（保留至手动恢复或目标变更）
    private var stateRestoreGate = RetryGate(maxRetries: 3, wakeResetsExhausted: false)
    /// 内建屏暗屏/还原失败后暂停重试，等屏幕唤醒或显示拓扑变化再试，彻底杜绝 0.4s 死循环
    private var dimGate = RetryGate(maxRetries: 1, wakeResetsExhausted: true)
    private var brightnessRestoreGate = VersionedRetryGate(maxRetries: 1, wakeResetsExhausted: true)
    private var sleepWaitLogged = false
    private var builtInSkipLogged = false
    /// 收到 CoreGraphics removeFlag 后用于应对在线列表快照滞后的有界多点复查间隔（累计 0s / 0.15s / 0.45s / 0.95s / 1.50s，不随 settleTimeScale 缩放）
    var virtualDropRecheckIntervals: [TimeInterval] = [0.15, 0.30, 0.50, 0.55]
    private var dropRecheck: (displayID: CGDirectDisplayID, workItem: DispatchWorkItem)?
    private let sleepGuard: any SleepGuarding
    /// 本程序自身执行显示配置的时间窗口，期间忽略重配置回调防止重入
    private var internalReconfigUntil = Date.distantPast
    private var externalModeWorkItem: DispatchWorkItem?
    private var reconfigRegistered = false
    static let minLifetime: TimeInterval = 2.5
    private let cgQueue = DispatchQueue(label: "uudisplay.display-config")

    static let markerURL = ConfigStore.dir.appendingPathComponent("session.json")
    private var physicalMarkerURL: URL
    private var sessionMarkerURL: URL
    private var brightnessMarkerURL: URL

    /// 内部可注入依赖（默认全走真实 CoreGraphics / DisplayServices，供状态机单测无副作用验证）
    var onlineDisplaysProvider: () -> [CGDirectDisplayID] = { PhysicalDisplays.onlineDisplays() }
    var activeDisplaysProvider: () -> [CGDirectDisplayID] = { PhysicalDisplays.activeDisplays() }
    var realPhysicalDisplaysProvider: ([CGDirectDisplayID], Bool) -> [CGDirectDisplayID] = { online, includeBuiltIn in
        PhysicalDisplays.realPhysicalDisplays(in: online, includeBuiltIn: includeBuiltIn)
    }
    var builtInDisplayIDsProvider: () -> [CGDirectDisplayID] = { PhysicalDisplays.currentHostProfile().builtInIDs }
    var isDisplayAsleepProvider: (CGDirectDisplayID) -> Bool = { CGDisplayIsAsleep($0) != 0 }
    var verifyModeProvider: ((CGDirectDisplayID, DeviceConfig) -> Bool)?
    var isMainDisplayProvider: (CGDirectDisplayID) -> Bool = { CGDisplayIsMain($0) != 0 }
    var promoteMainHandler: ((CGDirectDisplayID, [CGDirectDisplayID]) -> CGError)?
    var restoreStatesHandler: ([CGDirectDisplayID: SavedDisplayState]) -> CGError = { DisplayManager.restoreStates($0) }
    var virtualDisplayFactory: ((DeviceConfig, Int, Int, UInt32) -> (any VirtualDisplayHandle)?)?
    var physicalDisableHandler: ([CGDirectDisplayID], Bool, URL) -> CGError = { ids, allowBuiltIn, url in
        PhysicalDisplays.disable(ids, allowBuiltIn: allowBuiltIn, markerURL: url)
    }
    var physicalRestoreHandler: (String, URL) -> Bool = { reason, url in
        PhysicalDisplays.restore(reason: reason, markerURL: url)
    }
    var brightnessDimHandler: ([CGDirectDisplayID], URL) -> Bool = { ids, url in
        BuiltInBrightnessController.dim(displayIDs: ids, markerURL: url)
    }
    var brightnessRestoreHandler: (String, URL) -> Bool = { reason, url in
        BuiltInBrightnessController.restore(reason: reason, markerURL: url)
    }
    var settleTimeScale: Double = 1.0

    init(
        physicalMarkerURL: URL = PhysicalDisplays.markerURL,
        sessionMarkerURL: URL = DisplayManager.markerURL,
        brightnessMarkerURL: URL = BuiltInBrightnessController.markerURL,
        sleepGuard: any SleepGuarding = DisplaySleepGuard()
    ) {
        self.physicalMarkerURL = physicalMarkerURL
        self.sessionMarkerURL = sessionMarkerURL
        self.brightnessMarkerURL = brightnessMarkerURL
        self.sleepGuard = sleepGuard
    }

    var isActive: Bool { activeVD != nil }
    var isBusy: Bool { busy }
    var activeDisplayID: CGDirectDisplayID? { activeVD?.displayID }
    var current: DeviceConfig? { activeVD?.config }
    var wedged: Bool { mode.isWedged }
    var physicalRestorePausedUntilWake: Bool { physicalRestoreGate.isExhausted }
    var disablePhysicalPausedUntilWake: Bool { disablePhysicalGate.isExhausted }
    var stateRestoreGaveUp: Bool { stateRestoreGate.isExhausted }
    var stateRestorePausedUntilWake: Bool { stateRestoreGate.isSleeping }
    var physicalOff: Bool { PhysicalDisplays.hasRetryablePending(from: physicalMarkerURL) }
    var builtInRecoveryRequired: Bool { !PhysicalDisplays.builtInRecoveryAlerts(from: physicalMarkerURL).isEmpty }
    var builtInDimmed: Bool { !(BuiltInBrightnessController.pendingRecords(from: brightnessMarkerURL)?.isEmpty ?? true) }
    var hasSavedStates: Bool { !savedStates.isEmpty || FileManager.default.fileExists(atPath: sessionMarkerURL.path) }

    private func transitionMode(to next: ManagerMode) {
        precondition(
            ManagerMode.canTransition(from: mode, to: next),
            "Invalid DisplayManager.ManagerMode transition: \(mode) -> \(next)"
        )
        mode = next
    }

    private func cancelDropRecheck() {
        dropRecheck?.workItem.cancel()
        dropRecheck = nil
    }

    private func resetResolvedRecoveryGates() {
        physicalRestoreGate.resetIf(!hasPendingPhysicalMarkerWork)
        brightnessRestoreGate.resetIfResolved(!builtInDimmed)
    }

    private func resetGatesForWake() {
        dimGate.onWake()
        brightnessRestoreGate.invalidateAndReset()
        physicalRestoreGate.onWake()
        disablePhysicalGate.onWake()
        activeVD?.mainPromoteGate.onWake()
        stateRestoreGate.onWake()
    }

    /// 是否存在已重新在线、需要异步核验清理的内建屏 1001 告警记录
    private var hasActiveBuiltInAlertToVerify: Bool {
        let alerts = PhysicalDisplays.builtInRecoveryAlerts(from: physicalMarkerURL)
        guard !alerts.isEmpty else { return false }
        let active = Set(activeDisplaysProvider())
        return alerts.contains(where: { active.contains($0.id) })
    }

    private var hasPendingPhysicalMarkerWork: Bool {
        physicalOff || hasActiveBuiltInAlertToVerify
    }

    deinit {
        stopObservingExternalChanges()
    }

    /// 纯判断：虚拟屏是否应当提升为主屏
    /// - 活跃远控会话中始终提升为主屏
    /// - 空闲待机（keepWarm）或断线宽限期：仅无头机维持主屏，存在真实物理屏时绝不抢占本机主屏
    static func shouldPromoteVirtualToMain(isRemoteSessionActive: Bool, hasRealPhysicalDisplay: Bool) -> Bool {
        if isRemoteSessionActive { return true }
        return !hasRealPhysicalDisplay
    }

    /// 纯判断：仅确认目标虚拟屏 ID 真实在线时才允许软关闭物理屏或执行内建屏隐私暗屏，防止无虚拟屏兜底导致黑屏
    static func canBlankOrDimPhysicalDisplays(virtualDisplayID: CGDirectDisplayID?, onlineDisplays: [CGDirectDisplayID]) -> Bool {
        guard let id = virtualDisplayID else { return false }
        return onlineDisplays.contains(id)
    }

    private static func same(_ a: DeviceConfig?, _ b: DeviceConfig?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        let ea = a.effectivePixels
        let eb = b.effectivePixels
        return ea.width == eb.width && ea.height == eb.height && a.hiDPI == b.hiDPI
    }

    /// 已是同规格虚拟屏则不动
    func matches(_ cfg: DeviceConfig) -> Bool {
        DisplayManager.same(desired, cfg) && activeVD != nil
    }

    // MARK: - 外部显示重配置监听（捕获用户在系统设置或 UU 内改分辨率）

    private static let reconfigCallback: CGDisplayReconfigurationCallBack = { display, flags, userInfo in
        guard let userInfo else { return }
        let manager = Unmanaged<DisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
        manager.handleDisplayReconfiguration(display: display, flags: flags)
    }

    func startObservingExternalChanges() {
        guard !reconfigRegistered else { return }
        let err = CGDisplayRegisterReconfigurationCallback(
            DisplayManager.reconfigCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        if err == .success {
            reconfigRegistered = true
        }
    }

    private func stopObservingExternalChanges() {
        externalModeWorkItem?.cancel()
        externalModeWorkItem = nil
        cancelDropRecheck()
        guard reconfigRegistered else { return }
        CGDisplayRemoveReconfigurationCallback(
            DisplayManager.reconfigCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        reconfigRegistered = false
    }

    private func evaluateRemovedVirtualDisplay(display: CGDirectDisplayID, recheckIndex: Int) {
        guard let vdState = activeVD, vdState.displayID == display else {
            // 仅取消针对同一显示器或无活跃虚拟屏时的复查，绝不让其他显示器的 removeFlag/disabledFlag 误取消当前虚拟屏复查
            if activeVD == nil || dropRecheck?.displayID == display {
                cancelDropRecheck()
            }
            if (physicalOff || builtInDimmed) && activeVD == nil {
                kick()
            }
            return
        }
        // 新建尚未首次上线的虚拟屏由 awaitingInitialOnline 超时门禁接管，绝不被初始化瞬态 disabledFlag 误杀
        guard vdState.hasEverBeenOnline else { return }
        let online = onlineDisplaysProvider()
        if !online.contains(display) {
            cancelDropRecheck()
            Log.info("⚠️ 检测到活跃虚拟屏 #\(display) 被移除/掉线，立即放弃该实例并触发防黑屏恢复")
            broken.append(vdState.handle)
            activeVD = nil
            failedCfg = desired
            resetResolvedRecoveryGates()
            onVirtualDisplayChange?(nil, nil)
            onStateRefreshNeeded?()
            kick()
            return
        }
        // CoreGraphics 发出 removeFlag 后 onlineDisplays 快照可能滞后（实测可达近 1 秒）：
        // 按有界多点复查序列（0s / 0.15s / 0.45s / 0.95s / 1.50s）在主线程重读最新实时状态，任一时刻离线即刻触发恢复并终止复查
        if recheckIndex < virtualDropRecheckIntervals.count {
            cancelDropRecheck()
            let delay = max(0.005, virtualDropRecheckIntervals[recheckIndex])
            let recheck = DispatchWorkItem { [weak self] in
                self?.evaluateRemovedVirtualDisplay(display: display, recheckIndex: recheckIndex + 1)
            }
            dropRecheck = (displayID: display, workItem: recheck)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: recheck)
        } else {
            dropRecheck = nil
            if physicalOff || builtInDimmed {
                kick()
            }
        }
    }

    func handleDisplayReconfiguration(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        if flags.contains(.beginConfigurationFlag) { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 当物理屏重新上线/启用（例如合盖后重新开盖），解除亮度、布局与物理屏恢复退避并触发一次恢复核验
            if (flags.contains(.addFlag) || flags.contains(.enabledFlag)),
               !PhysicalDisplays.isVirtual(display),
               !PhysicalDisplays.isHeadlessPlaceholder(display) {
                self.resetGatesForWake()
                if !self.busy,
                   self.builtInDimmed || self.physicalOff || self.builtInRecoveryRequired || !self.savedStates.isEmpty {
                    self.step()
                }
            }

            // 稳态中已追踪的活跃虚拟屏被外部移除/掉线：在主线程重读最新 activeVD/online/physicalOff/builtInDimmed 并按有界多点序列复核快照滞后
            if flags.contains(.removeFlag) || flags.contains(.disabledFlag) {
                if self.activeVD?.displayID == display {
                    self.externalModeWorkItem?.cancel()
                    self.externalModeWorkItem = nil
                }
                self.evaluateRemovedVirtualDisplay(display: display, recheckIndex: 0)
                return
            }

            guard let activeID = self.activeVD?.displayID, activeID == display else { return }
            guard Date() >= self.internalReconfigUntil else { return }

            self.externalModeWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard !self.busy,
                      var vdState = self.activeVD, vdState.displayID == display,
                      Date() >= self.internalReconfigUntil,
                      Date().timeIntervalSince(self.bornAt[display] ?? .distantPast) >= 1.5,
                      let mode = CGDisplayCopyDisplayMode(display) else { return }
                let pw = mode.pixelWidth
                let ph = mode.pixelHeight
                let hiDPI = mode.pixelWidth > mode.width
                guard DeviceConfig.validSize.contains(pw), DeviceConfig.validSize.contains(ph) else { return }
                let cur = vdState.config
                let ep = cur.effectivePixels
                if ep.width == pw && ep.height == ph && cur.hiDPI == hiDPI { return }
                let updated = DeviceConfig(
                    name: cur.name,
                    kind: cur.kind,
                    width: pw,
                    height: ph,
                    hiDPI: hiDPI,
                    customEnabled: true
                )
                vdState.config = updated
                self.activeVD = vdState
                self.desired = updated
                Log.info("捕获外部虚拟屏分辨率变更：#\(display) → \(updated.sizeLabel)")
                self.onVirtualDisplayChange?(display, updated)
                self.onExternalModeChange?(pw, ph, hiDPI)
            }
            self.externalModeWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: item)
        }
    }

    private func markInternalReconfig(_ duration: TimeInterval = 2.0) {
        let target = Date().addingTimeInterval(duration)
        if target > internalReconfigUntil {
            internalReconfigUntil = target
        }
    }

    // MARK: - 对外接口：只改目标状态

    func create(_ cfg: DeviceConfig) {
        let targetChanged = !DisplayManager.same(desired, cfg)
        if targetChanged {
            failedCfg = nil
            inPlaceFailedCfg = nil
            stateRestoreGate.reset()
            sleepWaitLogged = false
            builtInSkipLogged = false
            dimGate.reset()
            disablePhysicalGate.reset()
            activeVD?.mainPromoteGate.reset()
        }
        desired = cfg
        resetResolvedRecoveryGates()
        // 同规格幂等 create()（目标配置未变）绝不取消进行中的 removeFlag 掉线复查；
        // 若后续 createDisplay 真正新建替换了虚拟屏实例，会在 createDisplay 内终止旧实例复查
        kick()
    }

    func remove(completion: (() -> Void)? = nil) {
        let hadTarget = (desired != nil)
        // 会话结束/断开路径一律清除本次会话的手动恢复覆盖标志，避免 noAdjust 手动恢复后遗留到下一会话导致禁屏失效；
        // 同时绝不顺带清零未清除磁盘标记的恢复门禁状态
        physicalOverride = false
        if let completion {
            if let existing = shutdownCompletion {
                shutdownCompletion = {
                    existing()
                    completion()
                }
            } else {
                shutdownCompletion = completion
            }
        }
        resetResolvedRecoveryGates()

        // desired 已为 nil 且无新状态迁移（如轮询反复进入 noAdjust 或重复 remove）时保持严格幂等：
        // 绝不清零恢复失败计数，也绝不唤醒已达上限的退避态
        guard hadTarget else {
            if !busy {
                let hasPendingWork =
                    activeVD != nil ||
                    !retiring.isEmpty ||
                    !broken.isEmpty ||
                    mode.isRecovering ||
                    (builtInDimmed && brightnessRestoreGate.canAttempt) ||
                    (hasPendingPhysicalMarkerWork && physicalRestoreGate.canAttempt) ||
                    (!savedStates.isEmpty && stateRestoreGate.canAttempt)
                if hasPendingWork {
                    kick()
                } else if let done = shutdownCompletion {
                    shutdownCompletion = nil
                    done()
                }
            }
            return
        }

        sleepGuard.beginClosing()
        desired = nil
        failedCfg = nil
        inPlaceFailedCfg = nil
        stateRestoreGate.reset()
        sleepWaitLogged = false
        builtInSkipLogged = false
        dimGate.reset()
        disablePhysicalGate.reset()
        activeVD?.mainPromoteGate.reset()
        // 绝不清零 physicalRestoreGate / brightnessRestoreGate，
        // 保证物理屏与亮度恢复在 remove() 与失败路径共享严格有界重试上限
        cancelDropRecheck()
        kick()
    }

    /// 清除当前会话的手动恢复覆盖标志（供断线转入 keepWarm / 宽限期调用，绝不触碰重试计数）
    func clearPhysicalOverride() {
        physicalOverride = false
    }

    func disablePhysicalIfNeeded() {
        builtInSkipLogged = false
        disablePhysicalGate.reset()
        kick()
    }

    /// 远控会话状态变更时同步触发状态机评估（如 keepWarm/宽限期转入远控会话需设主屏/防休眠/暗屏，断开宽限期需还主屏/恢复亮度）。
    /// 绝不清零已耗尽的恢复重试计数或退避标志（仅在磁盘标记已清零时自动解除）。
    func syncSessionState(resetDimPause: Bool = false) {
        if resetDimPause {
            dimGate.reset()
        }
        activeVD?.mainPromoteGate.reset()
        resetResolvedRecoveryGates()
        kick()
    }

    private func dispatchImmediateBrightnessRestore(reason: String) {
        let gen = brightnessRestoreGate.beginAttempt()
        let brightnessURL = brightnessMarkerURL
        let restoreBrightness = brightnessRestoreHandler
        cgQueue.async { [weak self] in
            let ok = restoreBrightness(reason, brightnessURL)
            DispatchQueue.main.async {
                guard let self else { return }
                self.brightnessRestoreGate.complete(generation: gen, succeeded: ok && !self.builtInDimmed)
                self.onStateRefreshNeeded?()
            }
        }
    }

    /// 立刻还原内建屏亮度（例如断线进入宽限期时先还回亮度，不耽误本地查看）
    func restoreBuiltInBrightnessNow(reason: String) {
        guard builtInDimmed else { return }
        dispatchImmediateBrightnessRestore(reason: reason)
    }

    /// 屏幕唤醒后立即推进一次状态检查（唤醒后尽快完成延迟的分辨率、亮度与物理屏还原，并统一经状态机有界核验内建屏告警）
    func pokeAfterWake() {
        resetGatesForWake()
        guard !busy else { return }
        if hasPendingPhysicalMarkerWork || builtInDimmed || !savedStates.isEmpty || desired != nil {
            step()
        }
    }

    /// 快捷键 / 菜单 / 关闭开关：立即恢复物理屏与内建屏亮度，虚拟屏保留（无条件穿透 failedCfg、wedged 与退避保护）
    func restorePhysicalNow(override: Bool = true) {
        if override {
            physicalOverride = true
            if case .wedged(let resumeRecovering) = mode {
                transitionMode(to: resumeRecovering ? .recovering : .normal)
            }
            failedCfg = nil
            inPlaceFailedCfg = nil
            stateRestoreGate.reset()
            activeVD?.mainPromoteGate.reset()
        }
        physicalRestoreGate.reset()
        if busy {
            if builtInDimmed {
                dispatchImmediateBrightnessRestore(reason: override ? "手动恢复" : "配置关闭")
            } else {
                brightnessRestoreGate.invalidateAndReset()
            }
            return
        }
        brightnessRestoreGate.invalidateAndReset()
        kick()
    }

    /// 纯判断：是否允许用户手动清空恢复标记（保护活跃远控会话与正常软关闭/暗屏中的有效恢复记录；
    /// 即使存在内建屏 1001 告警，只要仍有待恢复的外接物理屏或隐私暗屏，同样绝不允许一键整包清删）
    static func canClearResidualMarkers(
        isRemoteSessionActive: Bool,
        physicalOff: Bool,
        builtInDimmed: Bool,
        wedged: Bool,
        builtInRecoveryRequired: Bool
    ) -> (allowed: Bool, reason: String) {
        if isRemoteSessionActive {
            return (false, "当前处于活跃远控会话中，为防丢失恢复记录已禁止直接清理；请先断开远控或按 ⌃⌥⌘9 恢复所有屏幕。")
        }
        if (physicalOff || builtInDimmed) && !wedged {
            return (false, "当前存在正常关闭的物理屏或隐私暗屏记录，请先点「立即恢复所有屏幕」(⌃⌥⌘9) 恢复后再清理。")
        }
        return (true, "已手动清理残留恢复记录并重置保护状态。")
    }

    /// 清理本地残留恢复记录（用于诊断页用户手动重置；活跃状态与正常熄屏/暗屏期间受保护不被误删）
    @discardableResult
    func clearResidualMarkers() -> (cleared: Bool, message: String) {
        let check = DisplayManager.canClearResidualMarkers(
            isRemoteSessionActive: isRemoteSessionActive(),
            physicalOff: physicalOff,
            builtInDimmed: builtInDimmed,
            wedged: wedged,
            builtInRecoveryRequired: builtInRecoveryRequired
        )
        guard check.allowed else {
            Log.info("🛡️ 拒绝清理恢复标记：\(check.reason)")
            return (false, check.reason)
        }
        var failedFiles: [String] = []
        if !PhysicalDisplays.clearMarker(at: physicalMarkerURL) {
            failedFiles.append(physicalMarkerURL.lastPathComponent)
        }
        if !BuiltInBrightnessController.clearMarker(at: brightnessMarkerURL) {
            failedFiles.append(brightnessMarkerURL.lastPathComponent)
        }
        let sessionCleared = MarkerIO.removeStrict(at: sessionMarkerURL)
        if sessionCleared {
            savedStates = [:]
        } else {
            failedFiles.append(sessionMarkerURL.lastPathComponent)
        }
        guard failedFiles.isEmpty else {
            let msg = "清理残留恢复标记失败，无法删除：\(failedFiles.joined(separator: "、"))（请检查目录写入权限）"
            Log.info("❌ \(msg)")
            return (false, msg)
        }
        transitionMode(to: .normal)
        physicalRestoreGate.reset()
        disablePhysicalGate.reset()
        activeVD?.mainPromoteGate.reset()
        stateRestoreGate.reset()
        dimGate.reset()
        brightnessRestoreGate.invalidateAndReset()
        Log.info("已手动清理残留恢复记录并重置保护状态")
        onStateRefreshNeeded?()
        return (true, check.reason)
    }

    /// 仅清理内建屏 1001 不可软恢复告警（用户合盖重开或重启确认屏幕恢复后点击）
    @discardableResult
    func clearBuiltInRecoveryAlert() -> Bool {
        let ok = PhysicalDisplays.clearBuiltInRecoveryAlerts(at: physicalMarkerURL)
        if ok {
            Log.info("已清理内建屏恢复告警记录")
        } else {
            Log.info("❌ 清理内建屏恢复告警记录失败（请检查 \(physicalMarkerURL.lastPathComponent) 所在目录写入权限）")
        }
        return ok
    }

    /// 启动时：读回上次未收尾的布局记录（兼容旧 [x, y] 与新 SavedDisplayState）；
    /// 所有显示恢复（含内建屏告警核验）均在 cgQueue 异步执行，绝不在主线程同步调 applyDisplayConfig 避免重配置回调死锁。
    func recoverIfNeeded(
        physicalMarkerURL: URL? = nil,
        sessionMarkerURL: URL? = nil,
        brightnessMarkerURL: URL? = nil,
        observeExternalChanges: Bool = true
    ) {
        if let physicalMarkerURL { self.physicalMarkerURL = physicalMarkerURL }
        if let sessionMarkerURL { self.sessionMarkerURL = sessionMarkerURL }
        if let brightnessMarkerURL { self.brightnessMarkerURL = brightnessMarkerURL }
        let activeSessionURL = self.sessionMarkerURL
        if observeExternalChanges {
            startObservingExternalChanges()
        }
        var sessionConfirmedEmpty = false
        let loadedSession: MarkerLoadResult<[CGDirectDisplayID: SavedDisplayState]> = MarkerIO.loadStrict(from: activeSessionURL) { data in
            var parsed: [CGDirectDisplayID: SavedDisplayState] = [:]
            if let dict = try? JSONDecoder().decode([String: SavedDisplayState].self, from: data) {
                for (k, v) in dict {
                    if let id = UInt32(k), !PhysicalDisplays.isVirtual(id), !PhysicalDisplays.isHeadlessPlaceholder(id) {
                        parsed[id] = v
                    }
                }
                return parsed
            }
            if let legacy = try? JSONSerialization.jsonObject(with: data) as? [String: [Double]] {
                for (k, v) in legacy where v.count == 2 {
                    if let id = UInt32(k), !PhysicalDisplays.isVirtual(id), !PhysicalDisplays.isHeadlessPlaceholder(id) {
                        parsed[id] = SavedDisplayState(x: v[0], y: v[1])
                    }
                }
                return parsed
            }
            return nil
        }
        switch loadedSession {
        case .missing:
            break
        case .loaded(let parsed):
            for (id, st) in parsed {
                savedStates[id] = st
            }
            sessionConfirmedEmpty = savedStates.isEmpty
        case .failed(let detail):
            Log.info("⚠️ \(detail)，保留原文件以防丢失布局恢复记录")
        }

        // 仅当外屏与暗屏均无待恢复任务且已明确解码确认 session.json 为空时才清理，
        // 严禁在读取报 EACCES/I/O 错或外屏仍待恢复时误删有效的 session.json
        if sessionConfirmedEmpty && !physicalOff && !builtInDimmed {
            try? FileManager.default.removeItem(at: activeSessionURL)
        }
        // 所有启动恢复（含已重新在线的内建屏告警核验与可重试外接物理屏）统一归入 step() / runCG 的 3 轮有界重试计数，
        // 绝不旁路额外派发未计数的 cgQueue 恢复任务，同时确保绝不在主线程同步调用 applyDisplayConfig。
        if !savedStates.isEmpty || hasPendingPhysicalMarkerWork || builtInDimmed {
            Log.info("发现上次未收尾的显示记录，先尝试恢复内建屏亮度、物理屏与显示器布局")
            if !mode.isWedged {
                transitionMode(to: .recovering)
            }
        }
        kick()
    }

    // MARK: - 执行器

    private func kick() {
        guard !busy else { return }
        step()
    }

    /// 完成一步后等待 settle 秒再评估下一步
    private func finish(settle: TimeInterval) {
        let delay = max(0, settle * settleTimeScale)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.busy = false
            self.step()
        }
    }

    /// 在 cgQueue 执行配置事务，回到主线程后进入稳定等待；事务超时则进入保护状态
    private func runCG(settle: TimeInterval, _ work: @escaping () -> CGError, onDone: ((CGError) -> Void)? = nil) {
        busy = true
        markInternalReconfig(settle + 1.5)
        cgQueue.async {
            let err = work()
            DispatchQueue.main.async {
                if err == .cannotComplete || err.rawValue == 1014 { self.enterWedged(err) }
                onDone?(err)
                self.finish(settle: settle)
            }
        }
    }

    private func enterWedged(_ err: CGError) {
        guard !mode.isWedged else { return }
        transitionMode(to: .wedged(resumeRecovering: mode.isRecovering))
        Log.info("⛔️ WindowServer 显示配置无响应（CGError=\(err.rawValue)），暂停自动显示切换；可在菜单栏点「立即恢复所有屏幕」重试或重启 Mac")
        onStateRefreshNeeded?()
    }

    private func runStepBrightnessRestore(reason: String, settle: TimeInterval) {
        let brightnessURL = brightnessMarkerURL
        let restoreBrightness = brightnessRestoreHandler
        let gen = brightnessRestoreGate.beginAttempt()
        runCG(settle: settle, {
            restoreBrightness(reason, brightnessURL) ? .success : .failure
        }, onDone: { [weak self] err in
            guard let self else { return }
            self.brightnessRestoreGate.complete(generation: gen, succeeded: err == .success && !self.builtInDimmed)
            self.onStateRefreshNeeded?()
        })
    }

    private func runStepPhysicalRestore(reason: String, settle: TimeInterval, wedgedContext: Bool) {
        let physicalURL = physicalMarkerURL
        let restorePhysical = physicalRestoreHandler
        runCG(settle: settle, {
            restorePhysical(reason, physicalURL) ? .success : .failure
        }, onDone: { [weak self] err in
            guard let self else { return }
            // 仅当恢复成功且磁盘标记确已清除（!hasPendingPhysicalMarkerWork）才清零计数；否则统一按失败累加，杜绝混合标记 1+3=4 轮或只读自旋
            if err == .success && !self.hasPendingPhysicalMarkerWork {
                self.physicalRestoreGate.recordSuccess()
            } else if self.physicalRestoreGate.recordFailure() {
                if wedgedContext {
                    Log.info("⚠️ 保护状态下恢复物理屏连续失败 \(self.physicalRestoreGate.failureCount) 次，暂停自动重试并释放执行器")
                } else {
                    Log.info("⚠️ 恢复物理屏连续失败 \(self.physicalRestoreGate.failureCount) 次，暂停自动重试并退出忙态（可按 ⌃⌥⌘9 手动恢复或唤醒后自动重试）")
                }
            }
            self.onStateRefreshNeeded?()
        })
    }

    /// 释放前按显示器 ID 独立确认每块屏已存活足够久（>= minLifetime）且上线；最多等 8 秒。
    /// 若已明确允许释放成熟离线屏（broken 中已掉线且存活满 minLifetime 的实例），不再额外干等 8 秒。
    private func readyToRelease(_ displays: [any VirtualDisplayHandle], allowOfflineIfMature: Bool = false) -> Bool {
        let now = Date()
        let activeIDs = Set(displays.map(\.displayID))
        releaseWaitStartByID = releaseWaitStartByID.filter { activeIDs.contains($0.key) }

        let online = Set(onlineDisplaysProvider())
        let minAge = DisplayManager.minLifetime * settleTimeScale
        let maxWait = 8.0 * settleTimeScale
        var anyWaiting = false

        for d in displays {
            let id = d.displayID
            let age = now.timeIntervalSince(bornAt[id] ?? .distantPast)
            let isOnline = online.contains(id)
            let needsWait: Bool
            if age < minAge {
                needsWait = true
            } else if !isOnline && !allowOfflineIfMature {
                needsWait = true
            } else {
                needsWait = false
            }
            if !needsWait {
                releaseWaitStartByID.removeValue(forKey: id)
                continue
            }
            let waitStart = releaseWaitStartByID[id] ?? now
            releaseWaitStartByID[id] = waitStart
            if now.timeIntervalSince(waitStart) <= maxWait {
                anyWaiting = true
            } else {
                releaseWaitStartByID.removeValue(forKey: id)
            }
        }
        return !anyWaiting
    }

    private func step() {
        guard !busy else { return }
        let physicalURL = physicalMarkerURL
        let sessionURL = sessionMarkerURL
        let brightnessURL = brightnessMarkerURL
        let disablePhysical = physicalDisableHandler
        let dimBrightness = brightnessDimHandler
        let getOnlineDisplays = onlineDisplaysProvider
        let promoteMain = promoteMainHandler

        if mode.isWedged {
            // 保护状态：优先恢复内建屏亮度与物理屏，其余全部停止（均受有界重试保护，绝不无限自旋）
            if builtInDimmed && brightnessRestoreGate.canAttempt {
                runStepBrightnessRestore(reason: "保护状态", settle: 1.0)
                return
            }
            if hasPendingPhysicalMarkerWork && physicalRestoreGate.canAttempt {
                runStepPhysicalRestore(reason: "保护状态", settle: 3.0, wedgedContext: true)
                return
            }
            sleepGuard.end()
            if let done = shutdownCompletion { shutdownCompletion = nil; done() }
            return
        }

        // 防黑屏安全不变量（优先级高于 broken 释放等待、awaitingInitialOnline 与 failedCfg 提前返回）：
        // 只要存在已调暗的内建屏或已关闭的物理屏，且当前不应继续关闭/暗屏（含手动 restorePhysicalNow、远程结束或开关关闭）
        // 或当前已无活跃虚拟屏（activeVD == nil，如虚拟屏 5 秒未上线移入 broken / 外部移除 / failedCfg 命中 / 建屏失败），立即优先恢复！
        let hasTarget = (desired != nil && !mode.isRecovering)
        let wantOffNow = hasTarget && shouldDisablePhysical() && !physicalOverride
        let allowBuiltInNow = shouldAllowDisableBuiltIn()
        let wantDimNow = hasTarget && shouldDimBuiltInDisplay() && !physicalOverride && isRemoteSessionActive() && !(wantOffNow && allowBuiltInNow)
        let hasActiveVirtual = (activeVD != nil)

        if builtInDimmed && brightnessRestoreGate.canAttempt && (!wantDimNow || !hasActiveVirtual) {
            let reason: String
            if !hasActiveVirtual && hasTarget {
                reason = "虚拟屏不可用自动防黑屏恢复"
            } else if physicalOverride {
                reason = "手动恢复"
            } else if !hasTarget {
                reason = "远程结束"
            } else {
                reason = isRemoteSessionActive() ? "手动或配置取消暗屏" : "离开远控会话"
            }
            if hasTarget { sleepGuard.beginSession() } else { sleepGuard.beginClosing() }
            runStepBrightnessRestore(reason: reason, settle: 0.4)
            return
        }

        let needBuiltInAlertVerify = hasActiveBuiltInAlertToVerify
        // 会话中关闭「允许软关闭内建屏」时，若 disabled-displays.json 中存在可重试的内建屏记录，立即触发恢复避免内建屏滞留关闭态
        let hasDisallowedDisabledBuiltIn = !allowBuiltInNow && (PhysicalDisplays.pendingRecords(from: physicalURL)?.contains { $0.isBuiltIn && !$0.isRecoveryRequired } ?? false)
        let needPhysicalRestore = (physicalOff && (!wantOffNow || !hasActiveVirtual || hasDisallowedDisabledBuiltIn)) || needBuiltInAlertVerify
        if needPhysicalRestore && physicalRestoreGate.canAttempt {
            let reason: String
            if !physicalOff && needBuiltInAlertVerify {
                reason = mode.isRecovering ? "启动核验内建屏在线" : "屏幕唤醒自动核验"
            } else if hasDisallowedDisabledBuiltIn && wantOffNow && hasActiveVirtual {
                reason = "关闭允许软关闭内建屏开关"
            } else if !hasActiveVirtual && hasTarget {
                reason = "虚拟屏不可用自动防黑屏恢复"
            } else if physicalOverride {
                reason = "手动恢复"
            } else if !hasTarget {
                reason = "远程结束"
            } else {
                reason = "配置关闭"
            }
            if hasTarget { sleepGuard.beginSession() } else { sleepGuard.beginClosing() }
            runStepPhysicalRestore(reason: reason, settle: 1.5, wedgedContext: false)
            return
        }

        // 1. 配置失败或已掉线的屏：确认满足最小存活期后释放（已成熟离线屏不再干等 8s）
        if !broken.isEmpty {
            guard readyToRelease(broken, allowOfflineIfMature: true) else { busy = true; return finish(settle: 0.5) }
            busy = true
            release(&broken)
            return finish(settle: 1.5)
        }

        guard let want = mode.isRecovering ? nil : desired else {
            // 目标=无：恢复内建屏亮度与物理屏已在上方安全不变量处理 → 释放虚拟屏 → 还原布局与分辨率
            // 注意：此处绝不重置 physicalRestoreGate，确保 remove() 路径同样严格遵守 3 次有界上限
            if activeVD != nil || !retiring.isEmpty {
                let toRelease = retiring + [activeVD?.handle].compactMap { $0 }
                guard readyToRelease(toRelease) else { busy = true; return finish(settle: 0.5) }
                busy = true
                var all = toRelease
                retiring = []
                activeVD = nil
                release(&all)
                onVirtualDisplayChange?(nil, nil)
                onStateRefreshNeeded?()
                return finish(settle: 1.5)
            }
            // 只要外屏、暗屏或磁盘上仍有未完成/不可读的恢复标记，绝不因外屏尚未上线（targets.isEmpty）而删除 session.json
            let hasUnfinishedDisplayRecovery =
                hasPendingPhysicalMarkerWork ||
                builtInDimmed ||
                builtInRecoveryRequired ||
                PhysicalDisplays.hasAnyMarkerOrReadError(at: physicalURL) ||
                BuiltInBrightnessController.hasAnyMarkerOrReadError(at: brightnessURL)
            if !savedStates.isEmpty && stateRestoreGate.canAttempt && !hasUnfinishedDisplayRecovery {
                let online = Set(getOnlineDisplays())
                let realSet = Set(realPhysicalDisplaysProvider(Array(online), true))
                let targets = savedStates.filter { realSet.contains($0.key) }
                if targets.isEmpty {
                    savedStates = [:]
                    try? FileManager.default.removeItem(at: sessionURL)
                } else if targets.keys.contains(where: { isDisplayAsleepProvider($0) }) {
                    // 物理屏休眠时退出忙态并挂起布局还原直到屏幕唤醒，绝不 2s 无限忙等阻塞 recovering / pokeAfterWake / shutdown
                    stateRestoreGate.pauseForSleep()
                    if !sleepWaitLogged {
                        sleepWaitLogged = true
                        Log.info("物理屏处于休眠状态，暂停布局还原等待唤醒后再自动恢复（保留 session.json）")
                    }
                } else if targets.allSatisfy({ $0.value.matches($0.key) }) {
                    savedStates = [:]
                    try? FileManager.default.removeItem(at: sessionURL)
                    Log.info("✅ 显示器分辨率与布局已匹配，无需额外配置")
                } else {
                    sleepWaitLogged = false
                    let restoreStatesFn = restoreStatesHandler
                    return runCG(settle: 0.5, {
                        restoreStatesFn(targets)
                    }, onDone: { err in
                        if err == .success {
                            self.savedStates = [:]
                            self.stateRestoreGate.recordSuccess()
                            try? FileManager.default.removeItem(at: sessionURL)
                        } else if self.stateRestoreGate.recordFailure() {
                            Log.info("⚠️ 还原显示器布局连续失败 \(self.stateRestoreGate.failureCount) 次（保留恢复记录），可在菜单栏手动重试")
                        }
                        self.onStateRefreshNeeded?()
                    })
                }
            }
            if mode.isRecovering {
                transitionMode(to: .normal)
                resetResolvedRecoveryGates()
                Log.info("残留状态处理完成")
                if desired != nil { return step() }
            }
            sleepGuard.end()
            if let done = shutdownCompletion {
                shutdownCompletion = nil
                done()
            }
            return
        }

        // 目标=某设备的虚拟屏
        // 必须在创建虚拟屏之前捕获真实物理屏基线，否则系统可能已联动修改物理屏模式
        if savedStates.isEmpty && activeVD == nil {
            captureBaseline(from: getOnlineDisplays())
        }

        // 优先原地变焦：同一块 CGVirtualDisplay 上直接 apply(settings) 并核验生效模式，失败再回退安全重建
        if let vdState = activeVD, !DisplayManager.same(vdState.config, want) {
            let (w, h) = want.effectivePixels
            let eligibleInPlace = w <= vdState.maxSize.width
                && h <= vdState.maxSize.height
                && !DisplayManager.same(inPlaceFailedCfg, want)
            if eligibleInPlace {
                sleepGuard.beginSession()
                busy = true
                markInternalReconfig(2.2)
                let settings = makeSettings(for: want)
                let applied = autoreleasepool { vdState.handle.applyDisplaySettings(settings) }
                if applied {
                    let targetID = vdState.displayID
                    let verifyDelay = max(0.005, 0.45 * settleTimeScale)
                    DispatchQueue.main.asyncAfter(deadline: .now() + verifyDelay) { [weak self] in
                        guard let self else { return }
                        self.markInternalReconfig(2.2)
                        // 若 0.45s 验证窗口内虚拟屏已被移除或替换，绝不覆写 activeVD.config 造成状态撕裂
                        guard var currentVD = self.activeVD, currentVD.displayID == targetID else {
                            self.busy = false
                            self.step()
                            return
                        }
                        let matched = self.verifyModeProvider?(targetID, want) ?? self.verifyMode(displayID: targetID, expected: want)
                        if matched {
                            currentVD.config = want
                            self.activeVD = currentVD
                            self.inPlaceFailedCfg = nil
                            Log.info("✅ 原地调整虚拟屏 #\(targetID) → \(want.sizeLabel)")
                            self.onVirtualDisplayChange?(targetID, want)
                            self.onStateRefreshNeeded?()
                            self.busy = false
                            self.step()
                        } else {
                            let actual = CGDisplayCopyDisplayMode(targetID).map {
                                "\($0.pixelWidth)×\($0.pixelHeight)px (logical \($0.width)×\($0.height))"
                            } ?? "未知"
                            Log.info("ℹ️ 原地调整 #\(targetID) 实得 \(actual) 与目标 \(want.sizeLabel) 不符，自动回退安全重建")
                            self.inPlaceFailedCfg = want
                            self.busy = false
                            self.step()
                        }
                    }
                    return
                } else {
                    markInternalReconfig(2.2)
                    Log.info("ℹ️ 原地 applySettings 返回 false，自动回退安全重建")
                    inPlaceFailedCfg = want
                    busy = false
                }
            }
        }

        if activeVD == nil || !DisplayManager.same(activeVD?.config, want) {
            guard !DisplayManager.same(failedCfg, want) else {
                // 替换建屏失败/超时后，仍须排空 retiring 中的旧虚拟屏，绝不泄漏幽灵显示器
                if !retiring.isEmpty {
                    guard readyToRelease(retiring) else { busy = true; return finish(settle: 0.5) }
                    busy = true
                    release(&retiring)
                    onStateRefreshNeeded?()
                    return finish(settle: 1.5)
                }
                if !isRemoteSessionActive() { sleepGuard.end() }
                return
            }
            sleepGuard.beginSession()
            busy = true
            if let old = activeVD?.handle { retiring.append(old) }
            activeVD = nil
            // 若刚因原地变焦不符回退重建（常见于大尺寸非 HiDPI），采用精确边界描述符确保系统不降档
            let useExactBounds = DisplayManager.same(inPlaceFailedCfg, want) && !want.hiDPI
            if !createDisplay(want, exactBounds: useExactBounds) {
                failedCfg = want
                // 未创建出任何虚拟屏且无残留物理/暗屏变更时，清理本次刚写出的空基线避免误报需恢复
                if activeVD == nil && retiring.isEmpty && broken.isEmpty && !physicalOff && !builtInDimmed && !savedStates.isEmpty {
                    savedStates = [:]
                    try? FileManager.default.removeItem(at: sessionURL)
                }
                onStateRefreshNeeded?()
            }
            return finish(settle: 1.0)
        }

        // 确认虚拟屏上线并按主机形态决定是否设为主屏（带真实物理屏在待机 keepWarm / 断线宽限期绝不抢主屏）
        if var vdState = activeVD {
            let id = vdState.displayID
            let online = getOnlineDisplays()
            let isOnline = online.contains(id)
            if !isOnline {
                sleepGuard.beginSession()
                if vdState.recordOnlineWaitTick() {
                    Log.info("⚠️ 虚拟屏 #\(id) 5 秒内未上线，移入异常队列并放弃本次切换（禁止关闭物理屏或暗屏）")
                    broken.append(vdState.handle)
                    activeVD = nil
                    failedCfg = want
                    onVirtualDisplayChange?(nil, nil)
                    onStateRefreshNeeded?()
                    busy = true
                    return finish(settle: 1.0)
                } else {
                    activeVD = vdState
                    busy = true
                    return finish(settle: 0.25)
                }
            } else {
                vdState.markOnline()
                activeVD = vdState
                if savedStates.isEmpty {
                    captureBaseline(from: online)
                }
                let hasRealPhysical = !realPhysicalDisplaysProvider(online, true).isEmpty
                let shouldBeMain = DisplayManager.shouldPromoteVirtualToMain(
                    isRemoteSessionActive: isRemoteSessionActive(),
                    hasRealPhysicalDisplay: hasRealPhysical
                )

                let canRetryMain = vdState.mainPromoteGate.canAttempt
                if shouldBeMain && (!vdState.mainPromoted || !isMainDisplayProvider(id)) && canRetryMain {
                    sleepGuard.beginSession()
                    vdState.mainPromoted = true
                    activeVD = vdState
                    // 设为主屏后等待 1.0s，留出窗口让 UURemoteServer 的 ScreenCaptureKit / AudioTap 平滑迁移
                    return runCG(settle: 1.0) {
                        let err: CGError
                        if let promoteMain {
                            err = promoteMain(id, online)
                        } else {
                            err = applyDisplayConfig { cfg in
                                let t = CGDisplayBounds(id).origin
                                for d in online {
                                    let o = CGDisplayBounds(d).origin
                                    CGConfigureDisplayOrigin(cfg, d, Int32(o.x - t.x), Int32(o.y - t.y))
                                }
                            }
                        }
                        Log.info(err == .success ? "✅ 虚拟屏已设为主屏" : "⚠️ 设主屏失败 CGError=\(err.rawValue)")
                        return err
                    } onDone: { [weak self] err in
                        guard let self else { return }
                        if var latest = self.activeVD, latest.displayID == id {
                            if err == .success && self.isMainDisplayProvider(id) {
                                latest.mainPromoteGate.recordSuccess()
                            } else if latest.mainPromoteGate.recordFailure() {
                                Log.info("⚠️ 设为主屏连续 \(latest.mainPromoteGate.failureCount) 次未生效，暂停自动重试避免无限自旋")
                            }
                            self.activeVD = latest
                        }
                        self.onVirtualDisplayChange?(id, self.current)
                        self.onStateRefreshNeeded?()
                    }
                } else if !shouldBeMain && (vdState.mainPromoted || isMainDisplayProvider(id)) && canRetryMain {
                    // 非远控状态（待机 keepWarm 或断线宽限期）且存在真实物理屏：将主屏交还物理屏，不干扰本机使用
                    vdState.mainPromoted = false
                    activeVD = vdState
                    if let physMain = preferredPhysicalMain(in: online) {
                        return runCG(settle: 0.6) {
                            let err: CGError
                            if let promoteMain {
                                err = promoteMain(physMain, online)
                            } else {
                                err = applyDisplayConfig { cfg in
                                    let t = CGDisplayBounds(physMain).origin
                                    for d in online {
                                        let o = CGDisplayBounds(d).origin
                                        CGConfigureDisplayOrigin(cfg, d, Int32(o.x - t.x), Int32(o.y - t.y))
                                    }
                                }
                            }
                            Log.info(err == .success ? "✅ 待机/宽限期已将主屏交还物理屏 #\(physMain)" : "⚠️ 交还物理主屏 CGError=\(err.rawValue)")
                            return err
                        } onDone: { [weak self] err in
                            guard let self else { return }
                            if var latest = self.activeVD, latest.displayID == id {
                                if err == .success && !self.isMainDisplayProvider(id) {
                                    latest.mainPromoteGate.recordSuccess()
                                } else if latest.mainPromoteGate.recordFailure() {
                                    Log.info("⚠️ 交还物理主屏连续 \(latest.mainPromoteGate.failureCount) 次未生效，暂停自动重试避免无限自旋")
                                }
                                self.activeVD = latest
                            }
                            self.onStateRefreshNeeded?()
                        }
                    }
                }
            }
        }

        if !retiring.isEmpty {
            sleepGuard.beginSession()
            guard readyToRelease(retiring) else { busy = true; return finish(settle: 0.5) }
            busy = true
            release(&retiring)
            return finish(settle: 1.5)
        }

        // 外接物理屏软关闭（默认跳过 MacBook 内建屏以防 M3 1001 不可软恢复黑屏；硬前置断言虚拟屏必须真实在线；有界重试防自旋）
        let wantOff = wantOffNow
        let allowBuiltIn = allowBuiltInNow
        if wantOff, disablePhysicalGate.canAttempt, let id = activeVD?.displayID {
            let online = getOnlineDisplays()
            if DisplayManager.canBlankOrDimPhysicalDisplays(virtualDisplayID: id, onlineDisplays: online) {
                let alreadyRecordedIDs = Set(PhysicalDisplays.pendingRecords(from: physicalURL)?.map(\.id) ?? [])
                let physical = realPhysicalDisplaysProvider(online, allowBuiltIn).filter {
                    $0 != id && !alreadyRecordedIDs.contains($0)
                }
                if !physical.isEmpty {
                    sleepGuard.beginSession()
                    return runCG(settle: 1.5, {
                        guard DisplayManager.canBlankOrDimPhysicalDisplays(virtualDisplayID: id, onlineDisplays: getOnlineDisplays()) else {
                            Log.info("🛡️ 虚拟屏 #\(id) 在执行前已离线，取消关闭物理屏")
                            return .success
                        }
                        let err = disablePhysical(physical, allowBuiltIn, physicalURL)
                        Log.info(err == .success ? "✅ 已关闭物理屏 \(physical)，只保留虚拟屏 #\(id)" : "⚠️ 关闭物理屏失败 CGError=\(err.rawValue)")
                        return err
                    }, onDone: { err in
                        if err == .success {
                            self.disablePhysicalGate.recordSuccess()
                        } else if self.disablePhysicalGate.recordFailure() {
                            Log.info("⚠️ 关闭物理屏连续失败 \(self.disablePhysicalGate.failureCount) 次，暂停自动重试避免无限自旋")
                        }
                        self.onStateRefreshNeeded?()
                    })
                } else if !allowBuiltIn && !realPhysicalDisplaysProvider(online, true).isEmpty && !builtInSkipLogged {
                    builtInSkipLogged = true
                    Log.info("🛡️ 已自动跳过 MacBook 内建屏软关闭（防止 Apple Silicon 1001 不可恢复黑屏）；如需暗屏可启用「内建屏隐私暗屏」")
                }
            } else {
                Log.info("🛡️ 虚拟屏 #\(id) 未在线，禁止关闭物理屏以防黑屏")
            }
        }

        // 内建屏隐私暗屏模式（不卸载 Display ID，无损恢复；硬前置断言虚拟屏真实在线；失败或离线后退避至唤醒/开盖再试，绝不 0.4s 死循环）
        let wantDim = wantDimNow
        if wantDim, !builtInDimmed, dimGate.canAttempt, let id = activeVD?.displayID {
            let online = getOnlineDisplays()
            if DisplayManager.canBlankOrDimPhysicalDisplays(virtualDisplayID: id, onlineDisplays: online) {
                let builtInIDs = builtInDisplayIDsProvider()
                if !builtInIDs.isEmpty {
                    sleepGuard.beginSession()
                    return runCG(settle: 0.4, {
                        guard DisplayManager.canBlankOrDimPhysicalDisplays(virtualDisplayID: id, onlineDisplays: getOnlineDisplays()) else {
                            Log.info("🛡️ 虚拟屏 #\(id) 在执行前已离线，取消内建屏隐私暗屏")
                            return .success
                        }
                        return dimBrightness(builtInIDs, brightnessURL) ? .success : .failure
                    }, onDone: { err in
                        if err == .success {
                            self.dimGate.recordSuccess()
                            self.brightnessRestoreGate.invalidateAndReset()
                        } else {
                            _ = self.dimGate.recordFailure()
                        }
                        self.onStateRefreshNeeded?()
                    })
                }
            } else {
                Log.info("🛡️ 虚拟屏 #\(id) 未在线，禁止执行内建屏隐私暗屏以防黑屏")
            }
        }

        // 所有显示拓扑步骤已收敛：远控中继续持有防休眠；纯待机 keepWarm 或宽限期立即释放断言让屏幕可正常休眠
        if isRemoteSessionActive() {
            sleepGuard.beginSession()
        } else {
            sleepGuard.end()
        }
    }

    // MARK: - 单步操作

    private func preferredPhysicalMain(in online: [CGDirectDisplayID]) -> CGDirectDisplayID? {
        let real = realPhysicalDisplaysProvider(online, true)
        guard !real.isEmpty else { return nil }
        if let savedOriginZero = real.first(where: { id in
            guard let st = savedStates[id] else { return false }
            return abs(st.x) < 1.0 && abs(st.y) < 1.0
        }) {
            return savedOriginZero
        }
        return real.first(where: { PhysicalDisplays.isBuiltIn($0) }) ?? real.first
    }

    private func makeSettings(for cfg: DeviceConfig) -> CGVirtualDisplaySettings {
        let (w, h) = cfg.effectivePixels
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = cfg.hiDPI
        let mw = cfg.hiDPI ? w / 2 : w
        let mh = cfg.hiDPI ? h / 2 : h
        if let mode = CGVirtualDisplayMode(width: UInt(mw), height: UInt(mh), refreshRate: 60) {
            settings.modes = [mode]
        }
        return settings
    }

    private func verifyMode(displayID: CGDirectDisplayID, expected cfg: DeviceConfig) -> Bool {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return false }
        let (pw, ph) = cfg.effectivePixels
        let (lw, lh) = cfg.logicalSize
        return mode.pixelWidth == pw && mode.pixelHeight == ph && mode.width == lw && mode.height == lh
    }

    private func nextAvailableSerial(name: String, pixelWidth: Int, pixelHeight: Int, hiDPI: Bool) -> UInt32 {
        let inUse = Set(serialByDisplayID.values)
        for salt: UInt32 in 0..<16 {
            let candidate = DeviceConfig.stableSerial(name: name, pixelWidth: pixelWidth, pixelHeight: pixelHeight, hiDPI: hiDPI, salt: salt)
            if !inUse.contains(candidate) { return candidate }
        }
        return UInt32.random(in: 1...0xFFFF_FFF0)
    }

    private func createDisplay(_ cfg: DeviceConfig, exactBounds: Bool = false) -> Bool {
        let (w, h) = cfg.effectivePixels
        let maxW = exactBounds ? w : min(max(w, DisplayManager.defaultInPlaceMaxPixels), DeviceConfig.validSize.upperBound)
        let maxH = exactBounds ? h : min(max(h, DisplayManager.defaultInPlaceMaxPixels), DeviceConfig.validSize.upperBound)
        let ppi = cfg.hiDPI ? 220.0 : (exactBounds ? 110.0 : 80.0)
        let primarySerial = nextAvailableSerial(name: cfg.name, pixelWidth: w, pixelHeight: h, hiDPI: cfg.hiDPI)

        markInternalReconfig(2.5)

        func makeVirtualDisplay(serial: UInt32) -> (any VirtualDisplayHandle)? {
            if let factory = virtualDisplayFactory {
                return factory(cfg, maxW, maxH, serial)
            }
            let desc = CGVirtualDisplayDescriptor()
            desc.name = "UUyc companion · \(cfg.name)"  // 显示在 UU 的多显示屏列表、系统显示器设置中
            desc.maxPixelsWide = UInt32(maxW)
            desc.maxPixelsHigh = UInt32(maxH)
            desc.sizeInMillimeters = CGSize(width: Double(w) / ppi * 25.4, height: Double(h) / ppi * 25.4)
            desc.vendorID = DisplayManager.vendorID
            desc.productID = 0x0001
            desc.serialNum = serial
            return autoreleasepool { CGVirtualDisplay(descriptor: desc) }
        }

        var usedSerial = primarySerial
        var created = makeVirtualDisplay(serial: primarySerial)
        if created == nil {
            let inUse = Set(serialByDisplayID.values)
            for salt: UInt32 in 1...4 {
                let candidate = DeviceConfig.stableSerial(name: cfg.name, pixelWidth: w, pixelHeight: h, hiDPI: cfg.hiDPI, salt: salt)
                if candidate == primarySerial || inUse.contains(candidate) { continue }
                Log.info("⚠️ 主稳定序列号建屏返回 nil，尝试确定性备用盐 #\(salt)")
                if let retry = makeVirtualDisplay(serial: candidate) {
                    created = retry
                    usedSerial = candidate
                    break
                }
            }
        }
        if created == nil {
            let fallbackSerial = UInt32.random(in: 1...0xFFFF_FFF0)
            Log.info("⚠️ 确定性序列号重试均返回 nil，回退随机序列号")
            created = makeVirtualDisplay(serial: fallbackSerial)
            usedSerial = fallbackSerial
        }

        guard let display = created else {
            Log.info("❌ 创建虚拟屏失败（CGVirtualDisplay 返回 nil）")
            return false
        }

        let settings = makeSettings(for: cfg)
        guard autoreleasepool(invoking: { display.applyDisplaySettings(settings) }) else {
            Log.info("❌ 虚拟屏 applySettings 失败，稳定后释放")
            bornAt[display.displayID] = Date()
            serialByDisplayID[display.displayID] = usedSerial
            broken.append(display)
            return false
        }
        activeVD = ActiveVirtualDisplay(
            handle: display,
            config: cfg,
            maxSize: (maxW, maxH)
        )
        bornAt[display.displayID] = Date()
        serialByDisplayID[display.displayID] = usedSerial
        cancelDropRecheck()
        // 仅当磁盘恢复标记已实际清零时重置退避计数；若仍存在未清除的只读/待恢复标记（例如 keepWarm 启动路径），
        // 绝不无条件清零导致 3+3=6 次自动恢复
        resetResolvedRecoveryGates()
        dimGate.reset()
        Log.info("✅ 已创建虚拟屏 #\(display.displayID) \(cfg.name) \(cfg.sizeLabel)（上限 \(maxW)×\(maxH)）")
        onVirtualDisplayChange?(display.displayID, cfg)
        onStateRefreshNeeded?()
        return true
    }

    private func release(_ displays: inout [any VirtualDisplayHandle]) {
        guard !displays.isEmpty else { return }
        markInternalReconfig(2.0)
        let ids = displays.map { "#\($0.displayID)" }.joined(separator: " ")
        for d in displays {
            bornAt.removeValue(forKey: d.displayID)
            serialByDisplayID.removeValue(forKey: d.displayID)
            releaseWaitStartByID.removeValue(forKey: d.displayID)
        }
        autoreleasepool { displays.removeAll() }
        Log.info("✅ 已移除虚拟屏 \(ids)")
    }

    private func captureBaseline(from online: [CGDirectDisplayID]) {
        let physical = realPhysicalDisplaysProvider(online, true)
        guard !physical.isEmpty else { return }
        var map: [CGDirectDisplayID: SavedDisplayState] = [:]
        for id in physical {
            let origin = CGDisplayBounds(id).origin
            let mode = CGDisplayCopyDisplayMode(id)
            map[id] = SavedDisplayState(
                x: Double(origin.x),
                y: Double(origin.y),
                width: mode?.width,
                height: mode?.height,
                pixelWidth: mode?.pixelWidth,
                pixelHeight: mode?.pixelHeight,
                refreshRate: mode?.refreshRate
            )
        }
        savedStates = map
        writeMarker()
    }

    private static func bestMatchingMode(for id: CGDirectDisplayID, saved: SavedDisplayState) -> CGDisplayMode? {
        guard let targetW = saved.width, let targetH = saved.height else { return nil }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let rawModes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else { return nil }
        let candidates = rawModes.filter { $0.width == targetW && $0.height == targetH && $0.isUsableForDesktopGUI() }
        guard !candidates.isEmpty else { return nil }
        let pixelMatched: [CGDisplayMode]
        if let pw = saved.pixelWidth, let ph = saved.pixelHeight {
            let exact = candidates.filter { $0.pixelWidth == pw && $0.pixelHeight == ph }
            pixelMatched = exact.isEmpty ? candidates : exact
        } else {
            pixelMatched = candidates
        }
        if let targetHz = saved.refreshRate, targetHz > 0 {
            return pixelMatched.min { abs($0.refreshRate - targetHz) < abs($1.refreshRate - targetHz) }
        }
        return pixelMatched.first
    }

    private static func restoreStates(_ states: [CGDirectDisplayID: SavedDisplayState]) -> CGError {
        let err = applyDisplayConfig { cfg in
            for (id, st) in states {
                if let mode = bestMatchingMode(for: id, saved: st) {
                    CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
                }
                CGConfigureDisplayOrigin(cfg, id, Int32(st.x.rounded()), Int32(st.y.rounded()))
            }
        }
        Log.info(err == .success ? "✅ 已还原显示器分辨率与布局" : "⚠️ 还原布局 CGError=\(err.rawValue)")
        return err
    }

    private func writeMarker() {
        let dict = Dictionary(uniqueKeysWithValues: savedStates.map { ("\($0.key)", $0.value) })
        _ = MarkerIO.writeJSONAtomic(dict, to: sessionMarkerURL)
    }
}
