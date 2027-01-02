// Coordinator 状态机、WindowCalibratorModel 与 Log 轮转/折叠 端到端全隔离测试（零触碰真实显示器、真实 UURemote 与 ~/Library）
import AppKit
import CoreGraphics
import Foundation

private final class FakeVirtualDisplay: VirtualDisplayHandle {
    let displayID: CGDirectDisplayID
    var applyResult: Bool
    init(displayID: CGDirectDisplayID, applyResult: Bool = true) {
        self.displayID = displayID
        self.applyResult = applyResult
    }
    func applyDisplaySettings(_ settings: CGVirtualDisplaySettings) -> Bool { applyResult }
}

private final class NoopSleepGuard: SleepGuarding {
    func beginSession() {}
    func beginClosing() {}
    func end() {}
}

private func waitUntil(_ timeout: TimeInterval = 2.0, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}

@main struct CoordinatorTests {
    static func main() {
        Log.writeToFile = false
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("uuyc-coord-test-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // MARK: - 1. P0-2 回归：swapOrientation() 绝不能在下一次周期 AX 回调时二次翻转打回原方向
        do {
            let cfgURL = tempDir.appendingPathComponent("swap-config.json")
            let store = ConfigStore(url: cfgURL)
            precondition(store.update { cfg in
                cfg.devices = [DeviceConfig(name: "iPad Air", kind: .tablet, width: 2360, height: 1640, hiDPI: true, customEnabled: true)]
                cfg.rememberLastResolution = false
            })

            var onlineIDs: [CGDirectDisplayID] = []
            var nextVD: CGDirectDisplayID = 8100
            let dm = DisplayManager(
                physicalMarkerURL: tempDir.appendingPathComponent("swap-p.json"),
                sessionMarkerURL: tempDir.appendingPathComponent("swap-s.json"),
                brightnessMarkerURL: tempDir.appendingPathComponent("swap-d.json"),
                sleepGuard: NoopSleepGuard()
            )
            dm.settleTimeScale = 0.005
            dm.realPhysicalDisplaysProvider = { _, _ in [] }
            dm.builtInDisplayIDsProvider = { [] }
            dm.onlineDisplaysProvider = { onlineIDs }
            dm.isMainDisplayProvider = { onlineIDs.contains($0) }
            dm.promoteMainHandler = { _, _ in .success }
            dm.verifyModeProvider = { _, _ in true }
            dm.virtualDisplayFactory = { _, _, _, _ in
                nextVD += 1
                onlineIDs = [nextVD]
                return FakeVirtualDisplay(displayID: nextVD)
            }

            let axLock = NSLock()
            var controllers: [String]? = ["iPad Air"]
            let monitor = UUMonitor(
                trusted: { true },
                readControllers: { axLock.lock(); defer { axLock.unlock() }; return controllers },
                hasOverlay: { true },
                isUURunning: { true },
                tickInterval: 0.05,
                cacheTTL: 0.25,
                staleReadLimit: 1.0,
                idleAXInterval: 0.08,
                stableAXInterval: 0.08,
                disconnectDebounce: 0.15
            )
            let wakeCenter = NotificationCenter()
            let coord = Coordinator(
                store: store,
                display: dm,
                monitor: monitor,
                isTrusted: { true },
                hasUUMainWindow: { true },
                showUUMainWindow: {},
                physicalAvailable: { false },
                hasBuiltInOnline: { false },
                wakeNotificationCenter: wakeCenter,
                timeScale: 0.01,
                observeExternalChanges: false
            )
            coord.start()
            defer { coord.shutdown {} }

            precondition(waitUntil(2.0) { dm.isActive && !dm.isBusy && dm.current?.width == 2360 && dm.current?.height == 1640 },
                         "连入 iPad Air 后应创建 2360×1640 虚拟屏")

            coord.swapOrientation()
            precondition(waitUntil(2.0) { dm.isActive && !dm.isBusy && dm.current?.width == 1640 && dm.current?.height == 2360 },
                         "swapOrientation 后应切换为 1640×2360 竖屏")

            // 等待多轮 stableAXInterval (0.08s) 周期 AX 回调，验证绝不会被二次翻转回 2360×1640！
            RunLoop.main.run(until: Date().addingTimeInterval(0.30))
            precondition(dm.current?.width == 1640 && dm.current?.height == 2360,
                         "周期 AX 回调到达后 swapOrientation 必须稳定保持 1640×2360 绝不二次翻转回横屏，实际 \(String(describing: dm.current))")

            // MARK: - 2. P1-9 回归：rememberLastResolution == false 时，外部切屏（handleExternalModeChange）写入会话 manualOverride 不被 5s AX 轮询打回
            dm.onExternalModeChange?(1920, 1080, false)
            precondition(coord.manualOverride?.width == 1920 && coord.manualOverride?.height == 1080,
                         "关闭跨会话记忆时，外部切屏仍须更新 manualOverride")
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            precondition(coord.manualOverride?.width == 1920 && coord.manualOverride?.height == 1080,
                         "周期 AX 轮询绝不能覆盖会话内外部切屏结果")

            // MARK: - 3. P2-15 回归：从控制端 A 切换到控制端 B 时，清除 A 的 manualOverride 使 B 正常应用自身配置
            precondition(store.update { cfg in
                cfg.devices.append(DeviceConfig(name: "iPhone 17", kind: .phone, width: 2622, height: 1206, hiDPI: true, customEnabled: true))
            })
            axLock.lock(); controllers = ["iPhone 17"]; axLock.unlock()
            precondition(waitUntil(2.0) { coord.controllerName == "iPhone 17" && !dm.isBusy && dm.current?.width == 2622 && dm.current?.height == 1206 },
                         "切换到 iPhone 17 时必须清除 iPad Air 的 manualOverride 并匹配 2622×1206，实际 \(String(describing: dm.current))")
        }

        // MARK: - 4. P1-5 回归：UU 主窗口已打开但未读到控制端名时，openUUWindowOnceIfNeeded 严格封顶 2 次，绝不无限 2s 循环
        do {
            let store = ConfigStore(url: tempDir.appendingPathComponent("retry-config.json"))
            let dm = DisplayManager(
                physicalMarkerURL: tempDir.appendingPathComponent("retry-p.json"),
                sessionMarkerURL: tempDir.appendingPathComponent("retry-s.json"),
                brightnessMarkerURL: tempDir.appendingPathComponent("retry-d.json"),
                sleepGuard: NoopSleepGuard()
            )
            dm.settleTimeScale = 0.005
            dm.realPhysicalDisplaysProvider = { _, _ in [] }
            dm.onlineDisplaysProvider = { [] }

            let countLock = NSLock()
            var hasMainChecks = 0
            var showMainCalls = 0
            let monitor = UUMonitor(
                trusted: { true },
                readControllers: { nil },
                hasOverlay: { true },
                isUURunning: { true },
                tickInterval: 0.20,
                cacheTTL: 0.30,
                staleReadLimit: 1.0,
                idleAXInterval: 0.5,
                stableAXInterval: 0.5,
                disconnectDebounce: 0.2
            )
            let coord = Coordinator(
                store: store,
                display: dm,
                monitor: monitor,
                isTrusted: { true },
                hasUUMainWindow: {
                    countLock.lock(); hasMainChecks += 1; countLock.unlock()
                    return true
                },
                showUUMainWindow: {
                    countLock.lock(); showMainCalls += 1; countLock.unlock()
                },
                physicalAvailable: { false },
                hasBuiltInOnline: { false },
                wakeNotificationCenter: NotificationCenter(),
                timeScale: 0.015, // 2.0s * 0.015 = 30ms
                observeExternalChanges: false
            )
            coord.start()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            coord.shutdown {}
            countLock.lock()
            let totalChecks = hasMainChecks
            let totalShows = showMainCalls
            countLock.unlock()
            precondition(totalChecks == 2 && totalShows == 1,
                         "UU 主窗口已打开时 openUUWindowOnceIfNeeded 必须恰好检查 2 次（第 2 次补唤起 1 次）后停止，绝不无限循环！实际 checks=\(totalChecks), shows=\(totalShows)")
        }

        // MARK: - 5. P2-15 回归：宽限期未知重连 + fallbackToLastOnUnknown==true 但无历史自定义记忆 -> 必须移除孤儿虚拟屏；paused 连入仍通知 onChange；离线不调整不泄漏 sessionNoAdjust；shutdown 拒绝后续变更
        do {
            let store = ConfigStore(url: tempDir.appendingPathComponent("grace-config.json"))
            precondition(store.update { cfg in
                cfg.devices = [DeviceConfig(name: "PadA", kind: .tablet, width: 2360, height: 1640, hiDPI: true, customEnabled: true)]
                cfg.disconnectGraceSeconds = 8
                cfg.fallbackToLastOnUnknown = true
                cfg.rememberLastResolution = false // 无任何 lastUsedByDevice 自定义记忆
            })

            var onlineIDs: [CGDirectDisplayID] = []
            var nextVD: CGDirectDisplayID = 8200
            let dm = DisplayManager(
                physicalMarkerURL: tempDir.appendingPathComponent("grace-p.json"),
                sessionMarkerURL: tempDir.appendingPathComponent("grace-s.json"),
                brightnessMarkerURL: tempDir.appendingPathComponent("grace-d.json"),
                sleepGuard: NoopSleepGuard()
            )
            dm.settleTimeScale = 0.005
            dm.realPhysicalDisplaysProvider = { _, _ in [] }
            dm.onlineDisplaysProvider = { onlineIDs }
            dm.isMainDisplayProvider = { onlineIDs.contains($0) }
            dm.promoteMainHandler = { _, _ in .success }
            dm.virtualDisplayFactory = { _, _, _, _ in
                nextVD += 1
                onlineIDs = [nextVD]
                return FakeVirtualDisplay(displayID: nextVD)
            }

            let axLock = NSLock()
            var overlayOn = true
            var controllers: [String]? = ["PadA"]
            let monitor = UUMonitor(
                trusted: { true },
                readControllers: { axLock.lock(); defer { axLock.unlock() }; return controllers },
                hasOverlay: { axLock.lock(); defer { axLock.unlock() }; return overlayOn },
                isUURunning: { true },
                tickInterval: 0.04,
                cacheTTL: 0.15,
                staleReadLimit: 1.0,
                idleAXInterval: 0.1,
                stableAXInterval: 0.1,
                disconnectDebounce: 0.08
            )
            let wakeCenter = NotificationCenter()
            var changeCount = 0
            let coord = Coordinator(
                store: store,
                display: dm,
                monitor: monitor,
                isTrusted: { true },
                hasUUMainWindow: { true },
                showUUMainWindow: {},
                physicalAvailable: { false },
                hasBuiltInOnline: { false },
                wakeNotificationCenter: wakeCenter,
                timeScale: 0.02, // 4.5s * 0.02 = 90ms, 8s * 0.02 = 160ms
                observeExternalChanges: false
            )
            coord.onChange = { changeCount += 1 }
            coord.start()

            precondition(waitUntil(2.0) { dm.isActive && !dm.isBusy && coord.controllerName == "PadA" })

            // 断开进入宽限期
            axLock.lock(); overlayOn = false; controllers = []; axLock.unlock()
            precondition(waitUntil(2.0) { !coord.connected && coord.graceState.active && dm.isActive },
                         "断开应进入宽限期保留虚拟屏")

            // 宽限期内以未知控制端重连（overlay=true, controllers=[]），fallbackToLastOnUnknown=true 但无记忆
            axLock.lock(); overlayOn = true; controllers = []; axLock.unlock()
            precondition(waitUntil(2.0) { coord.connected })
            // 等待 settleGrace (90ms) + teardown
            precondition(waitUntil(2.0) { !coord.graceState.active && !dm.isActive && !dm.isBusy },
                         "宽限期未知重连且无可用回退规格时，到期必须移除孤儿虚拟屏")

            // 测试 system didWakeNotification 触发 onChange
            let beforeWake = changeCount
            wakeCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
            precondition(waitUntil(0.5) { changeCount > beforeWake }, "didWakeNotification 必须唤醒 Coordinator")

            // 测试暂停状态下连入仍触发 onChange
            precondition(coord.setPaused(true))
            let beforePausedConnect = changeCount
            coord.simulatedName = "PadA"
            coord.handleConnect()
            precondition(changeCount > beforePausedConnect, "paused==true 时 handleConnect 也必须通知 onChange")
            coord.simulatedName = nil
            precondition(coord.setPaused(false))

            // 离线状态下 selectNoAdjustForCurrentSession 绝不泄漏 sessionNoAdjust = true
            axLock.lock(); overlayOn = false; controllers = []; axLock.unlock()
            precondition(waitUntil(2.0) { !coord.connected })
            coord.selectNoAdjustForCurrentSession(remember: false)
            precondition(!coord.sessionNoAdjust, "离线点选不调整绝不能泄漏 sessionNoAdjust = true")

            // shutdown 后拒绝一切后续 mutator
            var shutDone = false
            coord.shutdown { shutDone = true }
            precondition(waitUntil(2.0) { shutDone })
            coord.applyManualOverride(DeviceConfig(name: "Late", kind: .tablet, width: 1920, height: 1080, hiDPI: false, customEnabled: true))
            precondition(!dm.isActive && coord.manualOverride == nil, "shutdown 后 applyManualOverride 必须被忽略")
            let lateFit = coord.applyWindowFit(device: "Win", width: 1920, height: 1080, hiDPI: false, save: false, slotName: nil)
            precondition(!lateFit.ok && lateFit.errorCode == .shuttingDown)
        }

        // MARK: - 6. P2-14 回归：setDisablePhysical(false) 写盘失败回滚时，仍以 override=true 强制恢复物理屏
        do {
            let roDir = tempDir.appendingPathComponent("ro-coord-cfg")
            try! FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: roDir.path) }
            let cfgURL = roDir.appendingPathComponent("config.json")
            let store = ConfigStore(url: cfgURL)
            precondition(store.update { $0.disablePhysical = true })

            let physMarker = tempDir.appendingPathComponent("ro-coord-phys.json")
            var restoredOnRollback = 0
            let dm = DisplayManager(
                physicalMarkerURL: physMarker,
                sessionMarkerURL: tempDir.appendingPathComponent("ro-coord-s.json"),
                brightnessMarkerURL: tempDir.appendingPathComponent("ro-coord-d.json"),
                sleepGuard: NoopSleepGuard()
            )
            dm.settleTimeScale = 0.005
            dm.realPhysicalDisplaysProvider = { _, _ in [] }
            dm.onlineDisplaysProvider = { [8301] }
            dm.isMainDisplayProvider = { $0 == 8301 }
            dm.promoteMainHandler = { _, _ in .success }
            dm.virtualDisplayFactory = { _, _, _, _ in FakeVirtualDisplay(displayID: 8301) }
            dm.physicalRestoreHandler = { _, url in
                restoredOnRollback += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }
            let monitor = UUMonitor(trusted: { false }, readControllers: { nil }, hasOverlay: { false }, isUURunning: { false }, tickInterval: 10.0)
            let coord = Coordinator(
                store: store,
                display: dm,
                monitor: monitor,
                isTrusted: { true },
                hasUUMainWindow: { true },
                showUUMainWindow: {},
                physicalAvailable: { true },
                hasBuiltInOnline: { false },
                wakeNotificationCenter: NotificationCenter(),
                timeScale: 0.01,
                observeExternalChanges: false
            )
            coord.simulatedName = "MacClient"
            coord.start()
            defer { coord.shutdown {} }
            dm.create(DeviceConfig(name: "MacClient", kind: .tablet, width: 2360, height: 1640, hiDPI: true, customEnabled: true))
            precondition(waitUntil(2.0) { dm.isActive && !dm.isBusy })
            // 稳态中已有虚拟屏在线且物理屏处于软关闭状态
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: physMarker)
            precondition(dm.physicalOff && restoredOnRollback == 0)

            // 锁只读目录 -> setDisablePhysical(false) 写盘失败回滚 -> 仍必须通过 override=true 强制恢复物理屏
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: roDir.path)
            let saved = coord.setDisablePhysical(false)
            precondition(!saved && store.config.shouldDisablePhysical == true)
            precondition(waitUntil(2.0) { !dm.physicalOff && restoredOnRollback == 1 },
                         "setDisablePhysical(false) 写盘失败回滚时仍必须强制恢复物理屏，实际 restored=\(restoredOnRollback)")
        }

        // MARK: - 7. WindowCalibratorModel 纯状态机与边界单元测试
        do {
            let m = WindowCalibratorModel(deviceName: "WinPC", width: 99999, height: 101, hiDPI: true)
            precondition(m.width == DeviceConfig.validSize.upperBound && m.height == DeviceConfig.validSize.lowerBound,
                         "WindowCalibratorModel.init 必须钳制上下界并偶数对齐，实际 \(m.width)x\(m.height)")

            let cal = WindowCalibratorModel(deviceName: "WinPC", width: 2560, height: 1440, hiDPI: true)
            var lastPreview: (Int, Int, Bool)?
            cal.onApplyPreview = { w, h, hi in lastPreview = (w, h, hi) }
            precondition(cal.stepPixels == 64 && cal.logicalSize == (1280, 720))
            precondition(cal.aspectRatioText.hasPrefix("16:9"))

            cal.fineStep = true
            precondition(cal.stepPixels == 16)
            cal.adjust(dw: 16, dh: -16)
            precondition(cal.width == 2576 && cal.height == 1424 && lastPreview?.0 == 2576 && lastPreview?.1 == 1424)

            cal.swapOrientation()
            precondition(cal.width == 1424 && cal.height == 2576)

            for preset in CalibratorAspectPreset.allCases {
                cal.applyAspect(preset)
                precondition(DeviceConfig.validSize.contains(cal.width) && DeviceConfig.validSize.contains(cal.height))
                precondition(cal.width % 2 == 0 && cal.height % 2 == 0)
            }

            cal.setHiDPI(false)
            precondition(!cal.hiDPI && cal.logicalSize == (cal.width, cal.height))

            // P0-1 回归：WindowCalibratorModel.setHiDPI 切换 1x ↔ 2x 时锁定逻辑显示大小不变
            let lockCal = WindowCalibratorModel(deviceName: "home win11", width: 1920, height: 1080, hiDPI: false)
            precondition(lockCal.logicalSize == (1920, 1080))
            lockCal.setHiDPI(true)
            precondition(lockCal.hiDPI && lockCal.width == 3840 && lockCal.height == 2160 && lockCal.logicalSize == (1920, 1080),
                         "校准器 1x → 2x 必须保持逻辑 1920×1080 且物理倍增为 3840×2160，实际 \(lockCal.width)×\(lockCal.height)")
            lockCal.setHiDPI(false)
            precondition(!lockCal.hiDPI && lockCal.width == 1920 && lockCal.height == 1080 && lockCal.logicalSize == (1920, 1080),
                         "校准器 2x → 1x 必须保持逻辑 1920×1080 且物理折半为 1920×1080，实际 \(lockCal.width)×\(lockCal.height)")
            let hugeCal = WindowCalibratorModel(deviceName: "Big", width: 9000, height: 5000, hiDPI: false)
            hugeCal.setHiDPI(true)
            precondition(hugeCal.hiDPI && hugeCal.width == 16384 && hugeCal.height == 10000, "校准器切 2x 超上限应安全夹紧至 16384")

            cal.slotName = "  半屏  "
            var savedSlotArg: String?
            cal.onSave = { _, _, _, slot in
                savedSlotArg = slot
                return (true, "OK-saved")
            }
            cal.saveToDevice()
            precondition(savedSlotArg == "半屏" && cal.savedHint && cal.statusNote == "OK-saved")

            cal.onSave = { _, _, _, _ in (false, "槽位已满") }
            cal.saveToDevice()
            precondition(!cal.savedHint && cal.statusNote == "槽位已满")
        }

        // MARK: - 8. Log 隔离文件写入、连续重复行折叠、flushRepeatSummary 与 256B 自动轮转测试
        do {
            let logDir = tempDir.appendingPathComponent("log-test")
            try! FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            let logFile = logDir.appendingPathComponent("test.log")
            let backupFile = logDir.appendingPathComponent("test.log.1")
            defer {
                Log.resetConfigurationForTesting()
                Log.writeToFile = false
            }

            Log.resetConfigurationForTesting()
            Log.writeToStdout = false
            Log.writeToFile = true
            Log.fileURL = logFile
            Log.backupURL = backupFile
            Log.maxBytes = 256

            // 连续重复 5 次相同日志：只写出前 2 次，flush 后输出「重复省略 3 次」
            for _ in 0..<5 { Log.info("dup-line") }
            Log.flushRepeatSummary()
            let content = try! String(contentsOf: logFile, encoding: .utf8)
            let dupMatches = content.components(separatedBy: "dup-line").count - 1
            precondition(dupMatches == 2, "连续 5 次重复日志应仅输出 2 行原文，实际 \(dupMatches)")
            precondition(content.contains("重复省略 3 次"), "flushRepeatSummary 应输出省略计数，实际 \(content)")

            // 写入超过 256B 触发轮转生成 .1 备份文件
            for i in 0..<10 {
                Log.info("rotate-payload-entry-\(i)-abcdefghijklmnopqrstuvwxyz")
            }
            precondition(FileManager.default.fileExists(atPath: backupFile.path), "超过 maxBytes 后必须轮转生成备份文件")
            precondition(FileManager.default.fileExists(atPath: logFile.path), "轮转后新日志应继续写入主日志文件")
        }

        // MARK: - 9. Coordinator 显式状态机转换表校验 + 回归测试（断线宽限期内 swapOrientation 必须取消宽限定时器，防止到期误删虚拟屏）
        do {
            precondition(Coordinator.Lifecycle.canTransition(from: .created, to: .running))
            precondition(Coordinator.Lifecycle.canTransition(from: .running, to: .shuttingDown))
            precondition(!Coordinator.Lifecycle.canTransition(from: .shuttingDown, to: .running))
            precondition(!Coordinator.Lifecycle.canTransition(from: .running, to: .created))

            precondition(!Coordinator.SessionOverridePolicy.canTransition(from: .automatic, to: .noAdjust, isConnected: false),
                         "离线态禁止进入 sessionNoAdjust")
            precondition(Coordinator.SessionOverridePolicy.canTransition(from: .automatic, to: .noAdjust, isConnected: true))
            precondition(Coordinator.SessionOverridePolicy.canTransition(from: .manual, to: .automatic, isConnected: false))

            precondition(Coordinator.UUWindowProbe.canTransition(from: .idle, to: .opening))
            precondition(!Coordinator.UUWindowProbe.canTransition(from: .opening, to: .opening))
            precondition(!Coordinator.UUWindowProbe.canTransition(from: .exhausted, to: .opening))
            precondition(Coordinator.UUWindowProbe.canTransition(from: .exhausted, to: .idle))

            let store = ConfigStore(url: tempDir.appendingPathComponent("swap-grace-config.json"))
            precondition(store.update { cfg in
                cfg.devices = [DeviceConfig(name: "GracePad", kind: .tablet, width: 2360, height: 1640, hiDPI: true, customEnabled: true)]
                cfg.disconnectGraceSeconds = 8
            })
            var onlineIDs: [CGDirectDisplayID] = []
            var nextVD: CGDirectDisplayID = 8400
            let dm = DisplayManager(
                physicalMarkerURL: tempDir.appendingPathComponent("sg-p.json"),
                sessionMarkerURL: tempDir.appendingPathComponent("sg-s.json"),
                brightnessMarkerURL: tempDir.appendingPathComponent("sg-d.json"),
                sleepGuard: NoopSleepGuard()
            )
            dm.settleTimeScale = 0.005
            dm.realPhysicalDisplaysProvider = { _, _ in [] }
            dm.onlineDisplaysProvider = { onlineIDs }
            dm.isMainDisplayProvider = { onlineIDs.contains($0) }
            dm.promoteMainHandler = { _, _ in .success }
            dm.verifyModeProvider = { _, _ in true }
            dm.virtualDisplayFactory = { _, _, _, _ in
                nextVD += 1
                onlineIDs = [nextVD]
                return FakeVirtualDisplay(displayID: nextVD)
            }
            let axLock = NSLock()
            var overlayOn = true
            var controllers: [String]? = ["GracePad"]
            let monitor = UUMonitor(
                trusted: { true },
                readControllers: { axLock.lock(); defer { axLock.unlock() }; return controllers },
                hasOverlay: { axLock.lock(); defer { axLock.unlock() }; return overlayOn },
                isUURunning: { true },
                tickInterval: 0.04,
                cacheTTL: 0.15,
                staleReadLimit: 1.0,
                idleAXInterval: 0.1,
                stableAXInterval: 0.1,
                disconnectDebounce: 0.06
            )
            let coord = Coordinator(
                store: store,
                display: dm,
                monitor: monitor,
                isTrusted: { true },
                hasUUMainWindow: { true },
                showUUMainWindow: {},
                physicalAvailable: { false },
                hasBuiltInOnline: { false },
                wakeNotificationCenter: NotificationCenter(),
                timeScale: 0.015, // 8s * 0.015 = 120ms 宽限期
                observeExternalChanges: false
            )
            coord.start()
            defer { coord.shutdown {} }

            precondition(waitUntil(2.0) { dm.isActive && !dm.isBusy && coord.controllerName == "GracePad" })
            axLock.lock(); overlayOn = false; controllers = []; axLock.unlock()
            precondition(waitUntil(2.0) { !coord.connected && coord.graceState.active && dm.isActive })

            // 在宽限期内手动横竖屏互换：必须取消宽限态及宽限定时器，到期后仍保持 1640×2360 不被删除！
            coord.swapOrientation()
            precondition(!coord.graceState.active && coord.manualOverride?.width == 1640 && coord.manualOverride?.height == 2360)
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            precondition(dm.isActive && dm.current?.width == 1640 && dm.current?.height == 2360,
                         "断线宽限期内 swapOrientation 后宽限定时器不得误删已切换的虚拟屏，实际 active=\(dm.isActive), current=\(String(describing: dm.current))")
        }

        // MARK: - 10. P0-2 & P0-4 回归：一键升级 1x → 2x 高清、原地 2x ↔ 1x 切换与设置页编辑当前设备自动解除旧 manualOverride
        do {
            let store = ConfigStore(url: tempDir.appendingPathComponent("p0-hidpi-config.json"))
            precondition(store.update { cfg in
                cfg.devices = [
                    DeviceConfig(name: "home win11", kind: .computer, width: 0, height: 0, hiDPI: true, uuComputer: true, customEnabled: false),
                    DeviceConfig(name: "OtherPC", kind: .computer, width: 2560, height: 1440, hiDPI: false, uuComputer: true, customEnabled: true),
                ]
                cfg.rememberLastResolution = true
            })

            var onlineIDs: [CGDirectDisplayID] = []
            var nextVD: CGDirectDisplayID = 8500
            let headless1xSnap = LiveDisplaySnapshot(
                displayID: 1,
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
            let dm = DisplayManager(
                physicalMarkerURL: tempDir.appendingPathComponent("p0-p.json"),
                sessionMarkerURL: tempDir.appendingPathComponent("p0-s.json"),
                brightnessMarkerURL: tempDir.appendingPathComponent("p0-d.json"),
                sleepGuard: NoopSleepGuard()
            )
            dm.settleTimeScale = 0.005
            dm.realPhysicalDisplaysProvider = { _, _ in [] }
            dm.builtInDisplayIDsProvider = { [] }
            dm.onlineDisplaysProvider = { onlineIDs }
            dm.isMainDisplayProvider = { onlineIDs.contains($0) }
            dm.promoteMainHandler = { _, _ in .success }
            dm.verifyModeProvider = { _, _ in true }
            dm.virtualDisplayFactory = { _, _, _, _ in
                nextVD += 1
                onlineIDs = [nextVD]
                return FakeVirtualDisplay(displayID: nextVD)
            }

            let monitor = UUMonitor(
                trusted: { true },
                readControllers: { ["home win11"] },
                hasOverlay: { true },
                isUURunning: { true },
                tickInterval: 0.05,
                cacheTTL: 0.25,
                staleReadLimit: 1.0,
                idleAXInterval: 0.1,
                stableAXInterval: 0.1,
                disconnectDebounce: 0.15
            )
            let coord = Coordinator(
                store: store,
                display: dm,
                monitor: monitor,
                isTrusted: { true },
                hasUUMainWindow: { true },
                showUUMainWindow: {},
                physicalAvailable: { false },
                hasBuiltInOnline: { false },
                liveDisplaySnapshotProvider: { preferredID in
                    if preferredID == nil { return headless1xSnap }
                    return nil
                },
                wakeNotificationCenter: NotificationCenter(),
                timeScale: 0.01,
                observeExternalChanges: false
            )
            coord.start()
            defer { coord.shutdown {} }

            precondition(waitUntil(2.0) { coord.connected && coord.controllerName == "home win11" && !dm.isActive })
            precondition(coord.canUpgradeCurrentTo2xHiDPI, "连入 1080p 1x 无头占位屏时应允许一键升级 2x 高清")
            precondition(coord.currentHiDPIToggleInfo?.menuTitle.contains("1x → 2x 高清") == true)
            precondition(coord.statusSummary.primary.contains("显示 1920×1080 · 1x 标准"),
                         "未建虚拟屏时状态栏应回显当前真实屏幕：\(coord.statusSummary.primary)")

            // 一键升级为 1080p 2x 高清 (3840×2160)
            precondition(coord.upgradeCurrentTo2xHiDPI())
            precondition(waitUntil(2.0) { dm.isActive && !dm.isBusy && dm.current?.width == 3840 && dm.current?.height == 2160 && dm.current?.hiDPI == true },
                         "一键切 2x 高清应创建 3840×2160 HiDPI 虚拟屏，实际 \(String(describing: dm.current))")
            precondition(!coord.canUpgradeCurrentTo2xHiDPI)
            precondition(coord.currentHiDPIToggleInfo?.menuTitle.contains("2x → 1x 标准") == true)
            precondition(coord.statusSummary.primary.contains("显示 1920×1080 · 2x 高清 (3840×2160)"),
                         "活跃 2x 虚拟屏状态摘要应展示统一逻辑+物理格式，实际：\(coord.statusSummary.primary)")
            precondition(store.config.rememberedChoice(for: "home win11")?.width == 3840)

            // 一级菜单再切回 1x 标准（锁定逻辑 1920×1080）
            precondition(coord.toggleCurrentHiDPI())
            precondition(waitUntil(2.0) { dm.isActive && !dm.isBusy && dm.current?.width == 1920 && dm.current?.height == 1080 && dm.current?.hiDPI == false },
                         "再切 1x 标准应锁定逻辑 1920×1080 并将渲染像素降为 1920×1080，实际 \(String(describing: dm.current))")
            precondition(coord.manualOverride != nil && store.config.rememberedChoice(for: "home win11")?.width == 1920)

            // 编辑其他设备不影响当前会话的 manualOverride
            coord.configChanged(editedDeviceNames: ["OtherPC"])
            precondition(coord.manualOverride?.width == 1920, "编辑非当前设备不应解除当前手动覆盖")

            // 在设置页显式编辑当前设备 home win11 为 2K 高清 (5120×2880) 并清除旧记忆 -> configChanged 必须解除 manualOverride 并立即生效！
            let editedWin = DeviceConfig(name: "home win11", kind: .computer, width: 5120, height: 2880, hiDPI: true, uuComputer: true, customEnabled: true)
            var changedNames: Set<String> = []
            precondition(store.update { cfg in
                changedNames = cfg.mergeEditedDeviceRows([editedWin], clearRememberedForEdited: true)
            })
            precondition(changedNames == ["home win11"] && store.config.rememberedChoice(for: "home win11") == nil)
            coord.configChanged(editedDeviceNames: changedNames)
            precondition(coord.manualOverride == nil, "修改当前已连接设备后必须解除旧 manualOverride")
            precondition(waitUntil(2.0) { dm.isActive && !dm.isBusy && dm.current?.width == 5120 && dm.current?.height == 2880 && dm.current?.hiDPI == true },
                         "修改当前设备默认分辨率后必须立即原地生效为 5120×2880 2x，实际 \(String(describing: dm.current))")
        }

        print("PASS: Coordinator swapOrientation/openUUWindow-cap/externalMode/controllerSwitch/graceOrphan/graceSwap/paused/shutdown/rollback/explicitStateTables/P0-HiDPI-toggle-and-configChanged-override, WindowCalibratorModel & Log rotation/folding")
    }
}
