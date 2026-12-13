// Watchdog 抗误杀单元测试：心跳新旧格式解析、单调时钟优先、连续超时阈值、休眠唤醒壁钟跳变宽限、主程序不在/UU断开兜底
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

        print("PASS: Watchdog heartbeat compat, monotonic uptime, 2x consecutive timeout, wake-jump grace, and UU-gone fallback")
    }
}
