// 合并覆盖窗口、UURemoteServer 防息屏断言与 UU 被控设备表格，兼容无覆盖窗口/跨平台远控会话。
// 采用三档自适应轮询：空闲待机 & 稳定远控降频读取 AX，状态切换瞬间零等待唤醒。
import CoreGraphics
import Foundation

final class UUMonitor {
    enum LifecycleKind: Equatable { case stopped, running }

    private enum Lifecycle {
        case stopped(generation: UInt64)
        case running(generation: UInt64, timer: Timer)

        var kind: LifecycleKind {
            switch self {
            case .stopped: return .stopped
            case .running: return .running
            }
        }

        var generation: UInt64 {
            switch self {
            case .stopped(let g), .running(let g, _): return g
            }
        }

        static func canTransition(from: LifecycleKind, to: LifecycleKind) -> Bool {
            switch (from, to) {
            case (.stopped, .stopped),
                 (.stopped, .running),
                 (.running, .stopped):
                return true
            default:
                return false
            }
        }
    }

    enum AXFlightKind: Equatable { case idle, inFlight }

    enum AXFlight: Equatable {
        case idle
        case inFlight(generation: UInt64, axGeneration: UInt64, startedUptime: TimeInterval)

        var kind: AXFlightKind {
            switch self {
            case .idle: return .idle
            case .inFlight: return .inFlight
            }
        }

        static func canTransition(from: AXFlightKind, to: AXFlightKind) -> Bool {
            switch (from, to) {
            case (.idle, .idle),
                 (.idle, .inFlight),
                 (.inFlight, .idle):
                return true
            default:
                return false
            }
        }
    }

    enum AXPollingTier: Equatable {
        case idle
        case discover
        case stableOverlay
    }

    private enum AXCache {
        case empty
        case cached(controllers: [String]?, readAt: Date)
    }

    static func canTransitionLifecycle(from: LifecycleKind, to: LifecycleKind) -> Bool {
        Lifecycle.canTransition(from: from, to: to)
    }

    static func canTransitionAXFlight(from: AXFlightKind, to: AXFlightKind) -> Bool {
        AXFlight.canTransition(from: from, to: to)
    }

    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onControllersUpdate: (([String]?) -> Void)?
    var onTrustChange: ((Bool) -> Void)?
    var connected: Bool { session.connected }
    var currentController: String? { session.controller }

    private var lifecycle: Lifecycle = .stopped(generation: 0)
    private var lastTrusted: Bool?
    private var session: UUConnectionState
    private let disconnectDebounce: TimeInterval
    private let readerQueue = DispatchQueue(label: "uudisplay.controller-reader", qos: .utility)
    private var axFlight: AXFlight = .idle
    private var axCache: AXCache = .empty
    private var forceNextAXRead = false
    private var lastOverlay = false
    /// 会话/覆盖窗口掉线或权限/进程失效代际：丢弃之前启动的在途 AX 快照，杜绝幽灵重连
    private var axReadGeneration: UInt64 = 0

    private let trusted: () -> Bool
    private let readControllers: () -> [String]?
    private let hasOverlay: () -> Bool
    private let isUURunning: () -> Bool
    private let tickInterval: TimeInterval
    private let cacheTTL: TimeInterval
    private let staleReadLimit: TimeInterval
    private let idleAXInterval: TimeInterval
    private let stableAXInterval: TimeInterval

    init(trusted: @escaping () -> Bool = { UUReader.isTrusted },
         readControllers: @escaping () -> [String]? = { UUReader.readControllers() },
         hasOverlay: @escaping () -> Bool = { UUPowerAssertion.uuServerHasDisplayAssertion() || UUMonitor.overlayPresent() },
         isUURunning: @escaping () -> Bool = { true },
         tickInterval: TimeInterval = 1.0,
         cacheTTL: TimeInterval = 3.5,
         staleReadLimit: TimeInterval = 2.5,
         idleAXInterval: TimeInterval = 5.0,
         stableAXInterval: TimeInterval = 5.0,
         disconnectDebounce: TimeInterval = 1.5) {
        self.trusted = trusted
        self.readControllers = readControllers
        self.hasOverlay = hasOverlay
        self.isUURunning = isUURunning
        self.tickInterval = tickInterval
        self.cacheTTL = cacheTTL
        self.staleReadLimit = staleReadLimit
        self.idleAXInterval = idleAXInterval
        self.stableAXInterval = stableAXInterval
        self.disconnectDebounce = disconnectDebounce
        self.session = UUConnectionState(debounce: disconnectDebounce)
    }

    static func overlayPresent() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { ($0[kCGWindowOwnerName as String] as? String) == "UURemoteServer" }
    }

    private func transitionLifecycle(to next: Lifecycle) {
        precondition(Lifecycle.canTransition(from: lifecycle.kind, to: next.kind))
        lifecycle = next
    }

    private func transitionAXFlight(to next: AXFlight) {
        precondition(AXFlight.canTransition(from: axFlight.kind, to: next.kind))
        axFlight = next
    }

    /// 失效缓存并递增代际（使任何在途 AX 回调失效），彻底杜绝权限撤销、UU 退出、覆盖窗消失或断线后的幽灵重连
    private func invalidateAXCacheAndFlight(bumpAlways: Bool = false) {
        if bumpAlways || axFlight != .idle {
            axReadGeneration &+= 1
        }
        axCache = .empty
    }

    func start() {
        stop()
        let nextGen = lifecycle.generation
        let t = Timer(timeInterval: tickInterval, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = min(0.15, tickInterval * 0.15)
        RunLoop.main.add(t, forMode: .common)
        transitionLifecycle(to: .running(generation: nextGen, timer: t))
        tick()
    }

    func stop() {
        let nextGen = lifecycle.generation &+ 1
        if case .running(_, let timer) = lifecycle {
            timer.invalidate()
        }
        transitionLifecycle(to: .stopped(generation: nextGen))
        transitionAXFlight(to: .idle)
        invalidateAXCacheAndFlight(bumpAlways: true)
        session = UUConnectionState(debounce: disconnectDebounce)
        lastOverlay = false
        forceNextAXRead = false
    }

    /// 唤醒后立即刷新一次，跳过空闲节流周期（不清空仍在有效缓存期内的纯 AX 控制端，避免唤醒瞬间误断线）
    func poke() {
        forceNextAXRead = true
        if case .running = lifecycle {
            tick()
        }
    }

    private func pollingTier(overlayNow: Bool) -> AXPollingTier {
        if !connected && !overlayNow {
            return .idle
        }
        if connected && overlayNow && session.controller != nil {
            return .stableOverlay
        }
        return .discover
    }

    private func tick() {
        guard case .running(let gen, _) = lifecycle else { return }
        let isTrusted = trusted()
        if lastTrusted != isTrusted {
            lastTrusted = isTrusted
            onTrustChange?(isTrusted)
        }

        let overlayNow = hasOverlay()
        let overlayJustAppeared = overlayNow && !lastOverlay
        let overlayJustDropped = !overlayNow && lastOverlay
        lastOverlay = overlayNow

        guard isTrusted else {
            invalidateAXCacheAndFlight()
            apply(overlay: overlayNow, controllers: nil)
            return
        }

        if overlayJustDropped {
            invalidateAXCacheAndFlight(bumpAlways: true)
        }

        let tier = pollingTier(overlayNow: overlayNow)
        let effectiveCacheTTL = (tier == .stableOverlay)
            ? max(cacheTTL, stableAXInterval + staleReadLimit)
            : cacheTTL
        let now = Date()
        // 每次 tick 仍检测覆盖窗口/断言；在有效期内保留最近一次有效 AX 快照，避免慢读取或降频期间闪烁。
        let cachedControllers: [String]?
        let sinceLastRead: TimeInterval
        switch axCache {
        case .empty:
            cachedControllers = nil
            sinceLastRead = now.timeIntervalSince(.distantPast)
        case .cached(let list, let readAt):
            let age = now.timeIntervalSince(readAt)
            sinceLastRead = age
            cachedControllers = age <= effectiveCacheTTL ? list : nil
        }
        apply(overlay: overlayNow, controllers: cachedControllers)

        guard isUURunning() else {
            invalidateAXCacheAndFlight()
            return
        }

        // AX 调用可能阻塞；后台串行读取且不堆积任务。
        guard axFlight == .idle else { return }

        let forced = forceNextAXRead
        let shouldReadAX: Bool
        if forced || overlayJustAppeared || overlayJustDropped {
            shouldReadAX = true
        } else {
            switch tier {
            case .idle:
                // 档位 1：空闲待机，降低后台 AX 轮询频率
                shouldReadAX = sinceLastRead >= idleAXInterval
            case .stableOverlay:
                // 档位 3：有底层在线断言/覆盖窗口兜底的稳定会话，低频检查是否换设备
                shouldReadAX = sinceLastRead >= stableAXInterval
            case .discover:
                // 档位 2：刚连入待识别控制端，或纯 AX 无覆盖窗口会话
                shouldReadAX = true
            }
        }
        guard shouldReadAX else { return }

        forceNextAXRead = false
        let axGen = axReadGeneration
        let startedUptime = ProcessInfo.processInfo.systemUptime
        transitionAXFlight(to: .inFlight(generation: gen, axGeneration: axGen, startedUptime: startedUptime))
        let read = readControllers
        readerQueue.async { [weak self] in
            let result = read()
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedUptime)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lifecycle.generation == gen else { return }
                self.transitionAXFlight(to: .idle)
                // 丢弃延迟过久或在覆盖窗口消失/断线/权限撤销/UU退出前启动的旧界面快照，彻底杜绝幽灵重连
                guard elapsed <= self.staleReadLimit, self.axReadGeneration == axGen else { return }
                let currentOverlay = self.hasOverlay()
                self.axCache = .cached(controllers: result, readAt: Date())
                // 先更新 session 与 connected 状态，再通知 onControllersUpdate，避免收到 [] 时回调读取到过期 currentController
                self.apply(overlay: currentOverlay, controllers: result)
                self.onControllersUpdate?(result)
            }
        }
    }

    private func apply(overlay: Bool, controllers: [String]?) {
        switch session.update(overlay: overlay, controllers: controllers, now: Date()) {
        case .connected:
            Log.info("检测到 UU 连入（覆盖窗口、防息屏断言或被控设备表格）")
            onConnect?()
        case .controllerChanged:
            Log.info("检测到 UU 控制端变化")
            onConnect?()
        case .disconnected:
            axReadGeneration &+= 1
            Log.info("检测到 UU 断开")
            onDisconnect?()
        case nil:
            break
        }
    }
}
