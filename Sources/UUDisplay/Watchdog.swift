// 看门狗：由 launchd 托管（KeepAlive）的独立进程，兜底恢复被禁用的物理屏与被调暗的内建屏背光
// 触发条件（存在待恢复物理屏记录或内建屏暗屏记录时）：
//   - 主程序不在 -> 立即恢复内建屏亮度 + 物理屏
//   - 心跳连续 2 次超时（appMaxAge = 25s）-> 强杀卡死主程序并恢复
//   - UU 已断开超过 5 秒 -> 恢复内建屏亮度 + 物理屏
// 抗误杀保护：
//   - 心跳记录单调时钟 systemUptime（兼容旧版 pid:connected 格式），免疫系统时间跳变
//   - 检测 sleep 期间壁钟跳变（> interval + 4s，系统休眠/DarkWake 唤醒），自动重置超时计数并给予唤醒宽限
import CoreGraphics
import Foundation
import ServiceManagement

struct HeartbeatReading: Equatable {
    let pid: pid_t
    let connected: Bool
    let uptime: TimeInterval?
    let age: TimeInterval
}

enum Heartbeat {
    static let appURL = ConfigStore.dir.appendingPathComponent("heartbeat-app")
    static let watchdogURL = ConfigStore.dir.appendingPathComponent("heartbeat-watchdog")

    static func format(pid: pid_t = getpid(), connected: Bool = false, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String {
        String(format: "%d:%d:%.2f", pid, connected ? 1 : 0, uptime)
    }

    static func beat(_ url: URL, connected: Bool = false, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        try? format(pid: getpid(), connected: connected, uptime: uptime).write(to: url, atomically: true, encoding: .utf8)
    }

    /// 解析心跳文本：兼容旧格式 `pid` / `pid:connected` 与新格式 `pid:connected:uptime`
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

        let mtimeAge = max(0, now.timeIntervalSince(fileMtime))
        let age: TimeInterval
        if let uptime, let currentUptime, currentUptime >= uptime {
            // 单调时钟有效（未重启）：优先使用单调耗时，避免系统时间校时/时区切换引发误判
            age = max(0, currentUptime - uptime)
        } else {
            age = mtimeAge
        }
        return HeartbeatReading(pid: pid, connected: connected, uptime: uptime, age: age)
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

/// 可测试的纯看门狗决策状态机（连续超时确认 + 休眠/唤醒跳变防误杀）
struct WatchdogEvaluator {
    let interval: TimeInterval
    let appMaxAge: TimeInterval
    let uuGoneLimit: TimeInterval
    let consecutiveTimeoutThreshold: Int
    let wakeGraceSeconds: TimeInterval

    private(set) var consecutiveTimeoutCount = 0
    private(set) var uuGoneSince: Date?
    private(set) var wakeGraceUntil: Date?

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

    /// 记录一次 sleep(interval) 实际消耗的壁钟时长；若明显超过 interval + 4s，说明刚经历休眠/DarkWake
    @discardableResult
    mutating func recordSleepElapsed(_ actualElapsed: TimeInterval, now: Date) -> Bool {
        if actualElapsed > interval + 4.0 {
            consecutiveTimeoutCount = 0
            uuGoneSince = nil
            wakeGraceUntil = now.addingTimeInterval(wakeGraceSeconds)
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
            consecutiveTimeoutCount = 0
            uuGoneSince = nil
            return WatchdogAction()
        }

        // 系统刚从休眠唤醒：若主程序进程还在，绝不在宽限期内误杀或误判超时
        if let graceUntil = wakeGraceUntil {
            if now < graceUntil {
                if !appProcessExists {
                    consecutiveTimeoutCount = 0
                    return WatchdogAction(killPid: nil, restoreReason: "看门狗：主程序不在")
                }
                consecutiveTimeoutCount = 0
                uuGoneSince = nil
                return WatchdogAction()
            } else {
                wakeGraceUntil = nil
            }
        }

        if !appProcessExists {
            consecutiveTimeoutCount = 0
            return WatchdogAction(killPid: nil, restoreReason: "看门狗：主程序不在")
        }

        let appHealthy = (heartbeat?.age ?? .infinity) < appMaxAge
        if !appHealthy {
            consecutiveTimeoutCount += 1
            if consecutiveTimeoutCount >= consecutiveTimeoutThreshold {
                let count = consecutiveTimeoutCount
                consecutiveTimeoutCount = 0
                return WatchdogAction(
                    killPid: heartbeat?.pid,
                    restoreReason: "看门狗：主程序卡死（连续 \(count) 次心跳超时）"
                )
            }
            return WatchdogAction()
        }

        consecutiveTimeoutCount = 0
        let uuActive = uuActiveSignal || (heartbeat?.connected ?? false)
        if uuActive {
            uuGoneSince = nil
            return WatchdogAction()
        }

        uuGoneSince = uuGoneSince ?? now
        if let goneAt = uuGoneSince, now.timeIntervalSince(goneAt) > uuGoneLimit {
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

    static func run() -> Never {
        try? FileManager.default.createDirectory(at: ConfigStore.dir, withIntermediateDirectories: true)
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
                let appExists = hb.map { kill($0.pid, 0) == 0 } ?? false
                let uuSignal = assumeUU || UUMonitor.overlayPresent() || UUPowerAssertion.uuServerHasDisplayAssertion()

                let action = evaluator.evaluate(
                    now: now,
                    hasPendingWork: true,
                    heartbeat: hb,
                    appProcessExists: appExists,
                    uuActiveSignal: uuSignal
                )

                if let pid = action.killPid {
                    Log.info("[看门狗] 主程序连续心跳超时（age=\(Int(hb?.age ?? 0))s），强制结束 pid=\(pid)")
                    kill(pid, SIGKILL)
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
            try? FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: plistURL, options: .atomic)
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
