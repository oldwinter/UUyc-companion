// Watchdog 抗误杀单元测试：心跳新旧格式解析、单调时钟优先、连续超时阈值、休眠唤醒壁钟跳变宽限、主程序不在/UU断开兜底
import Darwin
import Foundation

@main struct WatchdogTests {
    static func main() {
        Log.writeToFile = false
        let baseNow = Date(timeIntervalSince1970: 10_000)

        // 1. 心跳格式解析向后兼容：旧版 `pid`、`pid:connected` 与新版 `pid:connected:uptime`
        let legacy1 = Heartbeat.parse("4242", fileMtime: baseNow.addingTimeInterval(-4), now: baseNow, currentUptime: 500)
        precondition(legacy1?.pid == 4242 && legacy1?.connected == false && legacy1?.uptime == nil)
        precondition(abs((legacy1?.age ?? -1) - 4.0) < 0.01)

        let legacy2 = Heartbeat.parse("4242:1", fileMtime: baseNow.addingTimeInterval(-7), now: baseNow, currentUptime: 500)
        precondition(legacy2?.pid == 4242 && legacy2?.connected == true && legacy2?.uptime == nil)
        precondition(abs((legacy2?.age ?? -1) - 7.0) < 0.01)

        // 新版带单调时钟：即使壁钟（fileMtime）被 NTP 向后跳变 3600 秒，单调时钟仍算出真实 3.5 秒，绝不误判超时！
        let mono = Heartbeat.parse("4242:1:1000.00", fileMtime: baseNow.addingTimeInterval(-3600), now: baseNow, currentUptime: 1003.5)
        precondition(mono?.pid == 4242 && mono?.connected == true && mono?.uptime == 1000.0)
        precondition(abs((mono?.age ?? -1) - 3.5) < 0.01, "单调时钟有效时必须免疫壁钟跳变，实际 age=\(String(describing: mono?.age))")

        // 系统重启后 currentUptime < heartbeat.uptime，自动回退 mtime 耗时
        let afterReboot = Heartbeat.parse("4242:0:99999.00", fileMtime: baseNow.addingTimeInterval(-12), now: baseNow, currentUptime: 50.0)
        precondition(abs((afterReboot?.age ?? -1) - 12.0) < 0.01, "重启后 uptime 倒退应回退到 mtime 耗时")

        // 2. 连续 2 次超时确认（appMaxAge = 25s）：第 1 次超时绝不 SIGKILL，第 2 次连续超时才 SIGKILL；中间恢复一次则清零计数
        var eval = WatchdogEvaluator(interval: 5, appMaxAge: 25, uuGoneLimit: 5, consecutiveTimeoutThreshold: 2, wakeGraceSeconds: 15)
        let staleHB = HeartbeatReading(pid: 9999, connected: true, uptime: 100, age: 26)
        let freshHB = HeartbeatReading(pid: 9999, connected: true, uptime: 120, age: 2)

        // 24s 未超 25s 阈值 -> 健康
        let ok24 = eval.evaluate(now: baseNow, hasPendingWork: true, heartbeat: HeartbeatReading(pid: 9999, connected: true, uptime: 100, age: 24), appProcessExists: true, uuActiveSignal: true)
        precondition(ok24 == WatchdogAction(), "24s 未达到 25s 阈值不应触发任何动作")

        // 第 1 次超时（26s）-> 仅计数不 SIGKILL
        let t1 = eval.evaluate(now: baseNow.addingTimeInterval(5), hasPendingWork: true, heartbeat: staleHB, appProcessExists: true, uuActiveSignal: true)
        precondition(t1.killPid == nil && t1.restoreReason == nil, "第 1 次超时绝不能 SIGKILL")
        precondition(eval.consecutiveTimeoutCount == 1)

        // 下一次心跳恢复健康 -> 计数清零
        let recovered = eval.evaluate(now: baseNow.addingTimeInterval(10), hasPendingWork: true, heartbeat: freshHB, appProcessExists: true, uuActiveSignal: true)
        precondition(recovered == WatchdogAction() && eval.consecutiveTimeoutCount == 0, "心跳恢复后超时计数应清零")

        // 连续 2 次超时 -> 第 2 次才触发 SIGKILL + 恢复
        let c1 = eval.evaluate(now: baseNow.addingTimeInterval(15), hasPendingWork: true, heartbeat: staleHB, appProcessExists: true, uuActiveSignal: true)
        precondition(c1.killPid == nil)
        let c2 = eval.evaluate(now: baseNow.addingTimeInterval(20), hasPendingWork: true, heartbeat: staleHB, appProcessExists: true, uuActiveSignal: true)
        precondition(c2.killPid == 9999 && c2.restoreReason != nil, "连续 2 次超时应触发 SIGKILL 与兜底恢复")

        // 3. 休眠/DarkWake 壁钟跳变防误杀：sleep(5) 实际耗时 45 秒 -> 重置计数并给予 15s 唤醒宽限
        var sleepEval = WatchdogEvaluator(interval: 5, appMaxAge: 25, uuGoneLimit: 5, consecutiveTimeoutThreshold: 2, wakeGraceSeconds: 15)
        // 休眠前已有 1 次超时
        _ = sleepEval.evaluate(now: baseNow, hasPendingWork: true, heartbeat: staleHB, appProcessExists: true, uuActiveSignal: true)
        precondition(sleepEval.consecutiveTimeoutCount == 1)

        let wakeNow = baseNow.addingTimeInterval(45)
        let jumped = sleepEval.recordSleepElapsed(45, now: wakeNow)
        precondition(jumped == true, "sleep 实际耗时 > interval+4s 应识别为系统休眠唤醒")
        precondition(sleepEval.consecutiveTimeoutCount == 0)

        // 唤醒瞬间心跳显得很旧（age=48s），且主程序进程仍在 -> 唤醒宽限期内绝不误杀！
        let veryStale = HeartbeatReading(pid: 8888, connected: true, uptime: 100, age: 48)
        let duringGrace1 = sleepEval.evaluate(now: wakeNow.addingTimeInterval(2), hasPendingWork: true, heartbeat: veryStale, appProcessExists: true, uuActiveSignal: false)
        let duringGrace2 = sleepEval.evaluate(now: wakeNow.addingTimeInterval(10), hasPendingWork: true, heartbeat: veryStale, appProcessExists: true, uuActiveSignal: false)
        precondition(duringGrace1 == WatchdogAction() && duringGrace2 == WatchdogAction(), "唤醒宽限期内绝不能误杀存活主程序")

        // 唤醒宽限期结束后，若主程序真的彻底死了（appProcessExists == false）-> 立刻兜底恢复（无需 SIGKILL）
        let deadApp = sleepEval.evaluate(now: wakeNow.addingTimeInterval(20), hasPendingWork: true, heartbeat: veryStale, appProcessExists: false, uuActiveSignal: false)
        precondition(deadApp.killPid == nil && deadApp.restoreReason != nil, "主程序退出时应立即恢复屏幕")

        // 4. UU 已断开超过 5 秒 -> 仅恢复屏幕，不杀健康主程序
        var uuEval = WatchdogEvaluator(interval: 5, appMaxAge: 25, uuGoneLimit: 5, consecutiveTimeoutThreshold: 2, wakeGraceSeconds: 15)
        let idleHB = HeartbeatReading(pid: 7777, connected: false, uptime: 200, age: 1)
        let u1 = uuEval.evaluate(now: baseNow, hasPendingWork: true, heartbeat: idleHB, appProcessExists: true, uuActiveSignal: false)
        precondition(u1 == WatchdogAction())
        let u2 = uuEval.evaluate(now: baseNow.addingTimeInterval(6), hasPendingWork: true, heartbeat: idleHB, appProcessExists: true, uuActiveSignal: false)
        precondition(u2.killPid == nil && u2.restoreReason != nil, "UU 断开超 5 秒应触发兜底恢复且不杀健康主程序")

        // 5. 回归测试：真实无关子进程（/bin/sleep 30）PID 写入模拟心跳并超时 -> 绝不 SIGKILL 该进程，仍触发兜底恢复
        let sleepProc = Process()
        sleepProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleepProc.arguments = ["30"]
        try! sleepProc.run()
        defer {
            if sleepProc.isRunning { sleepProc.terminate() }
            sleepProc.waitUntilExit()
        }
        let sleepPID = sleepProc.processIdentifier
        let hbDir = FileManager.default.temporaryDirectory.appendingPathComponent("uuyc-wd-test-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: hbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: hbDir) }
        let fakeHBURL = hbDir.appendingPathComponent("heartbeat-app")
        // 写入带过期单调时钟的模拟心跳，指向无辜的 /bin/sleep 30
        try! "\(sleepPID):1:1.00".write(to: fakeHBURL, atomically: true, encoding: .utf8)
        let parsedFake = Heartbeat.read(fakeHBURL, now: baseNow, currentUptime: 100.0)
        precondition(parsedFake?.pid == sleepPID && (parsedFake?.age ?? 0) >= 90)

        let expectedApp = "/Applications/UUyc companion.app/Contents/MacOS/UUDisplay"
        // 身份校验必须拒绝 /bin/sleep 30 与自身 PID
        precondition(!Watchdog.isVerifiedUUDisplayProcess(pid: sleepPID, expectedExecutablePath: expectedApp),
                     "无关子进程 /bin/sleep 绝不能通过 UUDisplay 进程身份校验")
        precondition(!Watchdog.isVerifiedUUDisplayProcess(pid: getpid(), expectedExecutablePath: expectedApp),
                     "看门狗绝不能通过自身 PID 校验")

        // 即使强行调用 safeKillTarget（使用注入 mock killFn 防误发真实信号），也必须拒绝 SIGKILL 且 /bin/sleep 依然存活
        var killInvoked = false
        let didKill = Watchdog.safeKillTarget(
            pid: sleepPID,
            expectedExecutablePath: expectedApp,
            killFn: { _, _ in killInvoked = true; return 0 }
        )
        precondition(!didKill && !killInvoked, "safeKillTarget 必须拒绝杀无关进程")
        precondition(Darwin.kill(sleepPID, 0) == 0 && sleepProc.isRunning, "/bin/sleep 30 必须保持存活未被误杀")

        // 正向路径：路径与启动时间均通过校验时调用 killFn 发送 SIGKILL
        var killedPID: pid_t = 0
        var killedSig: Int32 = 0
        let verifiedKill = Watchdog.safeKillTarget(
            pid: 55555,
            expectedStartTime: 1_000_000,
            currentPid: 12345,
            expectedExecutablePath: expectedApp,
            livenessCheck: { _ in true },
            pathLookup: { _ in expectedApp },
            startTimeLookup: { _ in 1_000_000 },
            killFn: { p, s in killedPID = p; killedSig = s; return 0 }
        )
        precondition(verifiedKill && killedPID == 55555 && killedSig == SIGKILL, "通过身份校验时应调用 killFn 发送 SIGKILL")

        // 4 字段心跳格式化与解析验证
        let formatted4 = Heartbeat.format(pid: 4242, connected: true, uptime: 123.45, startTime: 987_654)
        let parsed4 = Heartbeat.parse(formatted4, fileMtime: baseNow, now: baseNow, currentUptime: 125.45)
        precondition(parsed4?.pid == 4242 && parsed4?.connected == true && parsed4?.startTime == 987_654 && abs((parsed4?.age ?? -1) - 2.0) < 0.05)

        // 唤醒宽限期内若主程序已经退出（appProcessExists == false），仍应立即触发兜底恢复
        var wakeDeadEval = WatchdogEvaluator(interval: 5, appMaxAge: 25, uuGoneLimit: 5, consecutiveTimeoutThreshold: 2, wakeGraceSeconds: 15)
        _ = wakeDeadEval.recordSleepElapsed(30, now: wakeNow)
        let wakeDeadAct = wakeDeadEval.evaluate(now: wakeNow.addingTimeInterval(3), hasPendingWork: true, heartbeat: veryStale, appProcessExists: false, uuActiveSignal: false)
        precondition(wakeDeadAct.killPid == nil && wakeDeadAct.restoreReason == "看门狗：主程序不在")

        // 配合状态机：因为 appExists=false，应立即触发「主程序不在」兜底恢复且 killPid=nil
        var reuseEval = WatchdogEvaluator()
        let appVerified = Watchdog.isVerifiedUUDisplayProcess(pid: sleepPID, expectedExecutablePath: expectedApp)
        let reuseAction = reuseEval.evaluate(now: baseNow, hasPendingWork: true, heartbeat: parsedFake, appProcessExists: appVerified, uuActiveSignal: false)
        precondition(reuseAction.killPid == nil && reuseAction.restoreReason == "看门狗：主程序不在",
                     "PID 复用时应直接走主程序不在恢复路径且不发 SIGKILL，实际 \(reuseAction)")

        // 启动时间戳校验：路径一致但 startTime 不符（同路径重建/复用）同样拒绝
        let startMismatch = Watchdog.isVerifiedUUDisplayProcess(
            pid: 55555,
            expectedStartTime: 1_000_000,
            currentPid: 12345,
            expectedExecutablePath: expectedApp,
            livenessCheck: { _ in true },
            pathLookup: { _ in expectedApp },
            startTimeLookup: { _ in 1_000_500 }
        )
        precondition(!startMismatch, "启动时间戳不符必须拒绝")
        let startMatch = Watchdog.isVerifiedUUDisplayProcess(
            pid: 55555,
            expectedStartTime: 1_000_000,
            currentPid: 12345,
            expectedExecutablePath: expectedApp,
            livenessCheck: { _ in true },
            pathLookup: { _ in expectedApp },
            startTimeLookup: { _ in 1_000_000 }
        )
        precondition(startMatch, "路径与启动时间均匹配时应放行")

        // 同包推算检查
        precondition(
            Watchdog.expectedAppExecutablePath(watchdogPath: "/Applications/UUyc companion.app/Contents/MacOS/UUDisplayWatchdog")
                == "/Applications/UUyc companion.app/Contents/MacOS/UUDisplay"
        )

        // 6. 显式状态机转换表校验 + 回归测试（uuGone 后主程序短暂卡顿再恢复，绝不复用过期 uuGoneSince 立即误触发恢复）
        precondition(!WatchdogEvaluator.canTransition(from: .wakeGrace, to: .heartbeatTimingOut))
        precondition(!WatchdogEvaluator.canTransition(from: .wakeGrace, to: .uuGone))
        precondition(!WatchdogEvaluator.canTransition(from: .wakeGrace, to: .monitoring))
        precondition(WatchdogEvaluator.canTransition(from: .wakeGrace, to: .idle))
        precondition(WatchdogEvaluator.canTransition(from: .uuGone, to: .heartbeatTimingOut))

        var crossStateEval = WatchdogEvaluator(interval: 5, appMaxAge: 25, uuGoneLimit: 5, consecutiveTimeoutThreshold: 2, wakeGraceSeconds: 15)
        let t0 = baseNow
        // t0: UU 断开 -> 进入 .uuGone(since: t0)
        precondition(crossStateEval.evaluate(now: t0, hasPendingWork: true, heartbeat: idleHB, appProcessExists: true, uuActiveSignal: false) == WatchdogAction())
        precondition(crossStateEval.phase == .uuGone(since: t0))
        // t0+3s: 主程序短暂单次超时 -> 进入 .heartbeatTimingOut(count: 1)，自动清除旧 uuGone(t0)
        precondition(crossStateEval.evaluate(now: t0.addingTimeInterval(3), hasPendingWork: true, heartbeat: staleHB, appProcessExists: true, uuActiveSignal: false) == WatchdogAction())
        precondition(crossStateEval.phase == .heartbeatTimingOut(count: 1))
        // t0+8s: 主程序心跳恢复健康但 UU 仍断开 -> 必须从 t0+8s 重新计时，绝不能按过期 t0（已过 8s > 5s）立即恢复！
        let freshAfterStall = crossStateEval.evaluate(now: t0.addingTimeInterval(8), hasPendingWork: true, heartbeat: idleHB, appProcessExists: true, uuActiveSignal: false)
        precondition(freshAfterStall == WatchdogAction() && crossStateEval.phase == .uuGone(since: t0.addingTimeInterval(8)),
                     "主程序卡顿恢复后必须重新记录 uuGone 起点，绝不能沿用过期 uuGoneSince 立即误恢复，实际 \(freshAfterStall)")
        // t0+14s: 真正满 6s > 5s 后正常触发恢复
        let expiredAfterReset = crossStateEval.evaluate(now: t0.addingTimeInterval(14), hasPendingWork: true, heartbeat: idleHB, appProcessExists: true, uuActiveSignal: false)
        precondition(expiredAfterReset.killPid == nil && expiredAfterReset.restoreReason != nil)

        print("PASS: Watchdog heartbeat compat, monotonic uptime, 2x consecutive timeout, wake-jump grace, PID verification, anti-PID-reuse & explicit Phase transition table")
    }
}
