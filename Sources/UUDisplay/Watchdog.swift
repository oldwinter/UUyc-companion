// 看门狗：由 launchd 托管（KeepAlive）的独立进程，兜底恢复被禁用的物理屏与被调暗的内建屏背光
// 触发条件（存在待恢复物理屏记录或内建屏暗屏记录时）：
//   - 主程序不在 -> 立即恢复内建屏亮度 + 物理屏
//   - 心跳连续 2 次超时（appMaxAge = 25s）-> 强杀卡死主程序并恢复
//   - UU 已断开超过 5 秒 -> 恢复内建屏亮度 + 物理屏
// 抗误杀保护：
//   - 心跳记录单调时钟 systemUptime（兼容旧版 pid:connected 格式），免疫系统时间跳变
//   - 检测 sleep 期间壁钟跳变（> interval + 4s，系统休眠/DarkWake 唤醒），自动重置超时计数并给予唤醒宽限
import Darwin
import Foundation
import ServiceManagement

struct HeartbeatReading: Equatable {
    let pid: pid_t
    let connected: Bool
    let uptime: TimeInterval?
    let age: TimeInterval
    let startTime: UInt64?

    init(pid: pid_t, connected: Bool, uptime: TimeInterval?, age: TimeInterval, startTime: UInt64? = nil) {
        self.pid = pid
        self.connected = connected
        self.uptime = uptime
        self.age = age
        self.startTime = startTime
    }
}

enum Heartbeat {
    static let appURL = ConfigStore.dir.appendingPathComponent("heartbeat-app")
    static let watchdogURL = ConfigStore.dir.appendingPathComponent("heartbeat-watchdog")

    static func format(
        pid: pid_t = getpid(),
        connected: Bool = false,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        startTime: UInt64? = Watchdog.processStartTime(for: getpid())
    ) -> String {
        if let startTime {
            return String(format: "%d:%d:%.2f:%llu", pid, connected ? 1 : 0, uptime, startTime)
        }
        return String(format: "%d:%d:%.2f", pid, connected ? 1 : 0, uptime)
    }

    static func beat(_ url: URL, connected: Bool = false, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        try? format(pid: getpid(), connected: connected, uptime: uptime).write(to: url, atomically: true, encoding: .utf8)
    }

    /// 解析心跳文本：兼容旧格式 `pid` / `pid:connected` / `pid:connected:uptime` 与新版 `pid:connected:uptime:startSec`
    static func parse(
        _ raw: String,
        fileMtime: Date,
        now: Date = Date(),
        currentUptime: TimeInterval? = ProcessInfo.processInfo.systemUptime
    ) -> HeartbeatReading? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard let pidPart = parts.first, let pid = pid_t(pidPart) else { return nil }
        let connected = parts.count > 1 ? (parts[1] == "1") : false
        let uptime: TimeInterval? = parts.count > 2 ? TimeInterval(parts[2]) : nil
        let startTime: UInt64? = parts.count > 3 ? UInt64(parts[3]) : nil

        let mtimeAge = max(0, now.timeIntervalSince(fileMtime))
        let age: TimeInterval
        if let uptime, let currentUptime, currentUptime >= uptime {
            // 单调时钟有效（未重启）：优先使用单调耗时，避免系统时间校时/时区切换引发误判
            age = max(0, currentUptime - uptime)
        } else {
            age = mtimeAge
        }
        return HeartbeatReading(pid: pid, connected: connected, uptime: uptime, age: age, startTime: startTime)
    }

    static func read(_ url: URL, now: Date = Date(), currentUptime: TimeInterval? = ProcessInfo.processInfo.systemUptime) -> HeartbeatReading? {
        guard let s = try? String(contentsOf: url, encoding: .utf8),
              let m = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else {
            return nil
        }
        return parse(s, fileMtime: m, now: now, currentUptime: currentUptime)
    }

    static func alive(_ url: URL, maxAge: TimeInterval) -> Bool {
        guard let hb = read(url) else { return false }
        return kill(hb.pid, 0) == 0 && hb.age < maxAge
    }
}

struct WatchdogAction: Equatable {
    var killPid: pid_t?
    var restoreReason: String?
}

/// 可测试的纯看门狗决策状态机（显式状态枚举：互斥隔离 wakeGrace / heartbeatTimingOut / uuGone，杜绝跨态污染）
struct WatchdogEvaluator {
    enum PhaseKind: Equatable {
        case idle
        case wakeGrace
        case monitoring
        case heartbeatTimingOut
        case uuGone
    }

    enum Phase: Equatable {
        case idle
        case wakeGrace(until: Date)
        case monitoring
        case heartbeatTimingOut(count: Int)
        case uuGone(since: Date)

        var kind: PhaseKind {
            switch self {
            case .idle: return .idle
            case .wakeGrace: return .wakeGrace
            case .monitoring: return .monitoring
            case .heartbeatTimingOut: return .heartbeatTimingOut
            case .uuGone: return .uuGone
            }
        }
    }

    let interval: TimeInterval
    let appMaxAge: TimeInterval
    let uuGoneLimit: TimeInterval
    let consecutiveTimeoutThreshold: Int
    let wakeGraceSeconds: TimeInterval

    private(set) var phase: Phase = .idle

    var consecutiveTimeoutCount: Int {
        if case .heartbeatTimingOut(let count) = phase { return count }
        return 0
    }

    init(
        interval: TimeInterval = Watchdog.interval,
        appMaxAge: TimeInterval = Watchdog.appMaxAge,
        uuGoneLimit: TimeInterval = Watchdog.uuGoneLimit,
        consecutiveTimeoutThreshold: Int = Watchdog.consecutiveTimeoutThreshold,
        wakeGraceSeconds: TimeInterval = Watchdog.wakeGraceSeconds
    ) {
        self.interval = interval
        self.appMaxAge = appMaxAge
        self.uuGoneLimit = uuGoneLimit
        self.consecutiveTimeoutThreshold = max(1, consecutiveTimeoutThreshold)
        self.wakeGraceSeconds = wakeGraceSeconds
    }

    static func canTransition(from: PhaseKind, to: PhaseKind) -> Bool {
        switch (from, to) {
        case (.wakeGrace, .monitoring),
             (.wakeGrace, .heartbeatTimingOut),
             (.wakeGrace, .uuGone):
            // 唤醒宽限期必须先自然到期或因无待恢复/主进程退出回到 idle，绝不能直接进入超时/断线判定
            return false
        default:
            return true
        }
    }

    private mutating func transition(to next: Phase) {
        precondition(
            Self.canTransition(from: phase.kind, to: next.kind),
            "Invalid WatchdogEvaluator transition: \(phase.kind) -> \(next.kind)"
        )
        if case .heartbeatTimingOut(let count) = next {
            precondition(count >= 1 && count < consecutiveTimeoutThreshold)
        }
        phase = next
    }

    /// 记录一次 sleep(interval) 实际消耗的壁钟时长；若明显超过 interval + 4s，说明刚经历休眠/DarkWake
    @discardableResult
    mutating func recordSleepElapsed(_ actualElapsed: TimeInterval, now: Date) -> Bool {
        if actualElapsed > interval + 4.0 {
            transition(to: .wakeGrace(until: now.addingTimeInterval(wakeGraceSeconds)))
            return true
        }
        return false
    }

    mutating func evaluate(
        now: Date,
        hasPendingWork: Bool,
        heartbeat: HeartbeatReading?,
        appProcessExists: Bool,
        uuActiveSignal: Bool
    ) -> WatchdogAction {
        guard hasPendingWork else {
            transition(to: .idle)
            return WatchdogAction()
        }

        // 系统刚从休眠唤醒：若主程序进程还在，绝不在宽限期内误杀或误判超时
        if case .wakeGrace(let graceUntil) = phase {
            if now < graceUntil {
                if !appProcessExists {
                    transition(to: .idle)
                    return WatchdogAction(killPid: nil, restoreReason: "看门狗：主程序不在")
                }
                return WatchdogAction()
            } else {
                transition(to: .idle)
            }
        }

        if !appProcessExists {
            transition(to: .idle)
            return WatchdogAction(killPid: nil, restoreReason: "看门狗：主程序不在")
        }

        let appHealthy = (heartbeat?.age ?? .infinity) < appMaxAge
        if !appHealthy {
            let nextCount = consecutiveTimeoutCount + 1
            if nextCount >= consecutiveTimeoutThreshold {
                transition(to: .idle)
                return WatchdogAction(
                    killPid: heartbeat?.pid,
                    restoreReason: "看门狗：主程序卡死（连续 \(nextCount) 次心跳超时）"
                )
            }
            transition(to: .heartbeatTimingOut(count: nextCount))
            return WatchdogAction()
        }

        let uuActive = uuActiveSignal || (heartbeat?.connected ?? false)
        if uuActive {
            transition(to: .monitoring)
            return WatchdogAction()
        }

        let goneAt: Date
        if case .uuGone(let since) = phase {
            goneAt = since
        } else {
            goneAt = now
            transition(to: .uuGone(since: now))
        }
        if now.timeIntervalSince(goneAt) > uuGoneLimit {
            return WatchdogAction(killPid: nil, restoreReason: "看门狗：UU 已断开但屏幕未恢复")
        }
        return WatchdogAction()
    }
}

enum Watchdog {
    /// 旧版用 SMAppService 注册的标识，迁移时注销
    static let legacyLabel = "com.corndog.uudisplay.watchdog"
    /// 检查间隔（5 秒低开销）
    static let interval: TimeInterval = 5
    /// 主程序心跳超时阈值（由 10s 放宽至 25s，且需连续 2 次超时才 SIGKILL）
    static let appMaxAge: TimeInterval = 25
    static let consecutiveTimeoutThreshold = 2
    static let wakeGraceSeconds: TimeInterval = 15
    static let uuGoneLimit: TimeInterval = 5

    /// 心跳超时须大于检查间隔，留出一个间隔的余量
    static var isRunning: Bool { Heartbeat.alive(Heartbeat.watchdogURL, maxAge: interval * 2 + 2) }

    private static let assumeUU = ProcessInfo.processInfo.environment["UUDISPLAY_WATCHDOG_ASSUME_UU"] == "1"

    /// 通过 proc_pidpath 获取目标 PID 真实可执行路径（防 PID 复用误杀无关进程）
    static func processPath(for pid: pid_t) -> String? {
        guard pid > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 通过 proc_pidinfo(PROC_PIDTBSDINFO) 获取目标 PID 启动时间戳（秒）
    static func processStartTime(for pid: pid_t) -> UInt64? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard rc == expectedSize else { return nil }
        return info.pbi_start_tvsec
    }

    /// 推算与当前看门狗同 .app 包下的主程序路径（Contents/MacOS/UUDisplay）
    static func expectedAppExecutablePath(watchdogPath: String? = Bundle.main.executablePath) -> String? {
        guard let watchdogPath, !watchdogPath.isEmpty else { return nil }
        let resolved = URL(fileURLWithPath: watchdogPath).standardizedFileURL.resolvingSymlinksInPath()
        let dir = resolved.deletingLastPathComponent()
        if dir.lastPathComponent == "MacOS" && dir.deletingLastPathComponent().lastPathComponent == "Contents" {
            return dir.appendingPathComponent("UUDisplay").standardizedFileURL.path
        }
        return nil
    }

    /// 严格校验目标 PID 是否确为本应用 UUDisplay 主进程（排除自身/init/已退出/PID 复用进程）
    static func isVerifiedUUDisplayProcess(
        pid: pid_t,
        expectedStartTime: UInt64? = nil,
        currentPid: pid_t = getpid(),
        expectedExecutablePath: String? = expectedAppExecutablePath(),
        livenessCheck: (pid_t) -> Bool = { Darwin.kill($0, 0) == 0 },
        pathLookup: (pid_t) -> String? = processPath,
        startTimeLookup: (pid_t) -> UInt64? = processStartTime
    ) -> Bool {
        guard pid > 1, pid != currentPid else { return false }
        guard livenessCheck(pid) else { return false }
        guard let rawPath = pathLookup(pid), !rawPath.isEmpty else { return false }

        let resolvedTarget = URL(fileURLWithPath: rawPath).standardizedFileURL.resolvingSymlinksInPath()
        if let expectedExecutablePath, !expectedExecutablePath.isEmpty {
            let resolvedExpected = URL(fileURLWithPath: expectedExecutablePath).standardizedFileURL.resolvingSymlinksInPath()
            guard resolvedTarget.path == resolvedExpected.path else { return false }
        } else {
            // 非 .app 调试运行模式：要求可执行文件名为 UUDisplay（绝不匹配 UUDisplayWatchdog 或其他进程）
            guard resolvedTarget.lastPathComponent == "UUDisplay" else { return false }
        }

        if let expectedStartTime {
            guard let actualStartTime = startTimeLookup(pid) else { return false }
            let diff = actualStartTime >= expectedStartTime ? (actualStartTime - expectedStartTime) : (expectedStartTime - actualStartTime)
            guard diff <= 1 else { return false }
        }
        return true
    }

    /// 经进程身份二次校验后再发送 SIGKILL；若 PID 已被复用或非 UUDisplay，拒绝杀进程并返回 false
    @discardableResult
    static func safeKillTarget(
        pid: pid_t,
        expectedStartTime: UInt64? = nil,
        currentPid: pid_t = getpid(),
        expectedExecutablePath: String? = expectedAppExecutablePath(),
        livenessCheck: (pid_t) -> Bool = { Darwin.kill($0, 0) == 0 },
        pathLookup: (pid_t) -> String? = processPath,
        startTimeLookup: (pid_t) -> UInt64? = processStartTime,
        killFn: (pid_t, Int32) -> Int32 = Darwin.kill
    ) -> Bool {
        guard isVerifiedUUDisplayProcess(
            pid: pid,
            expectedStartTime: expectedStartTime,
            currentPid: currentPid,
            expectedExecutablePath: expectedExecutablePath,
            livenessCheck: livenessCheck,
            pathLookup: pathLookup,
            startTimeLookup: startTimeLookup
        ) else {
            Log.info("[看门狗] PID=\(pid) 未通过 UUDisplay 进程身份校验（疑似 PID 复用），拒绝 SIGKILL 并直接走兜底恢复")
            return false
        }
        _ = killFn(pid, SIGKILL)
        return true
    }

    static func run() -> Never {
        Darwin.signal(SIGPIPE, SIG_IGN)
        try? FileManager.default.createDirectory(at: ConfigStore.dir, withIntermediateDirectories: true)
        let expectedAppPath = expectedAppExecutablePath()
        Log.info("[看门狗] 启动 pid=\(getpid())（appMaxAge=\(Int(appMaxAge))s, 连续超时阈值=\(consecutiveTimeoutThreshold)）")
        var evaluator = WatchdogEvaluator()
        while true {
            autoreleasepool {
                let now = Date()
                Heartbeat.beat(Heartbeat.watchdogURL)
                let hasPendingWork = PhysicalDisplays.hasRetryablePending || BuiltInBrightnessController.hasPending
                guard hasPendingWork else {
                    _ = evaluator.evaluate(now: now, hasPendingWork: false, heartbeat: nil, appProcessExists: true, uuActiveSignal: true)
                    return
                }

                let hb = Heartbeat.read(Heartbeat.appURL, now: now)
                // 仅当目标 PID 经 proc_pidpath + 启动时间校验确为 UUDisplay 主进程时才视作存活
                let appExists = hb.map {
                    isVerifiedUUDisplayProcess(
                        pid: $0.pid,
                        expectedStartTime: $0.startTime,
                        expectedExecutablePath: expectedAppPath
                    )
                } ?? false
                let uuSignal = assumeUU || UUMonitor.overlayPresent() || UUPowerAssertion.uuServerHasDisplayAssertion()

                let action = evaluator.evaluate(
                    now: now,
                    hasPendingWork: true,
                    heartbeat: hb,
                    appProcessExists: appExists,
                    uuActiveSignal: uuSignal
                )

                if let pid = action.killPid {
                    Log.info("[看门狗] 主程序连续心跳超时（age=\(Int(hb?.age ?? 0))s），校验进程身份后结束 pid=\(pid)")
                    let killed = safeKillTarget(
                        pid: pid,
                        expectedStartTime: hb?.startTime,
                        expectedExecutablePath: expectedAppPath
                    )
                    if killed {
                        // 等待被强杀的主进程真正退出且 WindowServer 释放其虚拟屏端口后再恢复物理屏
                        let deadline = ProcessInfo.processInfo.systemUptime + 2.0
                        while Darwin.kill(pid, 0) == 0 && ProcessInfo.processInfo.systemUptime < deadline {
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                        Thread.sleep(forTimeInterval: 0.3)
                    }
                }
                if let reason = action.restoreReason {
                    // 先恢复内建屏亮度，再恢复被禁用的物理屏
                    if BuiltInBrightnessController.hasPending {
                        BuiltInBrightnessController.restore(reason: reason)
                    }
                    if PhysicalDisplays.hasRetryablePending {
                        PhysicalDisplays.restore(reason: reason)
                    }
                } else if appExists, (hb?.age ?? .infinity) >= appMaxAge, evaluator.consecutiveTimeoutCount > 0 {
                    Log.info("[看门狗] 主程序心跳第 \(evaluator.consecutiveTimeoutCount)/\(consecutiveTimeoutThreshold) 次超时（age=\(Int(hb?.age ?? 0))s），等待下次复核")
                }
            }
            let beforeSleep = Date()
            Thread.sleep(forTimeInterval: interval)
            let nowAfterSleep = Date()
            let elapsed = nowAfterSleep.timeIntervalSince(beforeSleep)
            if evaluator.recordSleepElapsed(elapsed, now: nowAfterSleep) {
                Log.info("[看门狗] 检测到系统休眠/唤醒壁钟跳变（sleep 实际耗时 \(Int(elapsed))s），重置超时计数并给予 \(Int(wakeGraceSeconds))s 唤醒宽限")
            }
        }
    }
}

/// 看门狗的 LaunchAgent 安装（~/Library/LaunchAgents + launchctl）。
/// 不用 SMAppService.agent：自签证书（无 Team ID）签名时，BTM 生成的启动约束为空 cdhash 列表，
/// launchd 持续 spawn 失败（EX_CONFIG / OS_REASON_CODESIGNING）。
enum WatchdogAgent {
    static let label = "com.corndog.uudisplay.watchdog-agent"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var executable: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/UUDisplayWatchdog") }
    private static var domain: String { "gui/\(getuid())" }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    static var isLoaded: Bool { launchctl(["print", "\(domain)/\(label)"]) == 0 }

    private static var plistData: Data {
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable.path, "--watchdog"],
            "KeepAlive": true,
            // 被结束后最快 5 秒重新拉起（launchd 默认 10 秒），也避免反复崩溃时频繁重启
            "ThrottleInterval": 5,
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            // 让「登录项与扩展」把它显示为本 App（名称、图标），而不是一个陌生的可执行文件
            "AssociatedBundleIdentifiers": [Bundle.main.bundleIdentifier ?? "com.corndog.uudisplay"],
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
    }

    /// 写入（路径变化时更新）并加载；已加载且配置未变则不动
    static func ensureInstalled() {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            Log.info("⚠️ 找不到看门狗可执行文件，跳过安装：\(executable.path)")
            return
        }
        migrateFromSMAppService()
        let data = plistData
        let changed = (try? Data(contentsOf: plistURL)) != data
        if changed {
            do {
                try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: plistURL, options: .atomic)
            } catch {
                Log.info("❌ 写入看门狗 LaunchAgent 配置失败，跳过加载：\(error.localizedDescription)")
                return
            }
        }
        if changed && isLoaded { launchctl(["bootout", "\(domain)/\(label)"]) }
        if !isLoaded {
            let rc = launchctl(["bootstrap", domain, plistURL.path])
            Log.info(rc == 0 ? "✅ 看门狗已加载" : "⚠️ 看门狗加载失败（launchctl 返回 \(rc)），可能被「登录项与扩展」中的后台开关关闭")
        }
    }

    /// 停止本次登录中的看门狗，保留 LaunchAgent 配置（下次打开 App 或重新登录时恢复）
    static func stopForSession() {
        guard isLoaded else { return }
        launchctl(["bootout", "\(domain)/\(label)"])
        try? FileManager.default.removeItem(at: Heartbeat.watchdogURL)
        Log.info("已停止本次登录中的看门狗")
    }

    /// 卸载：停止并移除 LaunchAgent（用户在设置里关闭看门狗，或从未开启）
    static func uninstall() {
        migrateFromSMAppService()
        let loaded = isLoaded
        if loaded { launchctl(["bootout", "\(domain)/\(label)"]) }
        let existed = FileManager.default.fileExists(atPath: plistURL.path)
        try? FileManager.default.removeItem(at: plistURL)
        if loaded || existed { Log.info("已卸载看门狗") }
        try? FileManager.default.removeItem(at: Heartbeat.watchdogURL)
    }

    /// 清理旧版 SMAppService 注册的看门狗（launchd 中仍在反复 spawn 失败）
    private static func migrateFromSMAppService() {
        guard launchctl(["print", "\(domain)/\(Watchdog.legacyLabel)"]) == 0 else { return }
        SMAppService.agent(plistName: "\(Watchdog.legacyLabel).plist").unregister { error in
            Log.info(error == nil ? "已注销旧版看门狗（SMAppService）" : "⚠️ 注销旧版看门狗：\(error!.localizedDescription)")
        }
        launchctl(["bootout", "\(domain)/\(Watchdog.legacyLabel)"])
    }
}
