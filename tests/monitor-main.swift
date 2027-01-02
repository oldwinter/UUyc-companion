import Foundation

// 不访问真实 UU 或显示器，只替代 monitor 默认依赖。
enum UUReader {
    static var isTrusted: Bool { false }
    static func readControllers() -> [String]? { nil }
}
enum Log { static func info(_ message: String) {} }

@main struct MonitorTests {
    static func main() {
        // 用例 1：AX 极端卡顿（3 秒）不阻塞主线程，不并发堆积，过期快照被拒绝。
        let lock = NSLock()
        var reads = 0
        var overlay = true
        var connects = 0
        var disconnects = 0
        var pulses = 0
        let monitor = UUMonitor(trusted: { true }, readControllers: {
            lock.lock(); reads += 1; lock.unlock()
            Thread.sleep(forTimeInterval: 3)
            return ["stale controller"]
        }, hasOverlay: { overlay })
        monitor.onConnect = { connects += 1 }
        monitor.onDisconnect = { disconnects += 1 }
        monitor.start()
        let heartbeat = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in pulses += 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        precondition(connects == 1, "覆盖窗口检测不能等待 AX 返回")
        overlay = false
        RunLoop.main.run(until: Date().addingTimeInterval(1.9))
        precondition(disconnects == 1, "AX 阻塞时仍应按覆盖窗口缺席触发断开")
        lock.lock(); let count = reads; lock.unlock()
        precondition(count == 1, "AX 读取不能堆积或并发")
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        precondition(connects == 1, "过期的 AX 结果不能重新触发连接")
        precondition(pulses >= 30, "AX 读取不能阻塞主线程")
        heartbeat.invalidate()
        monitor.stop()

        // 用例 2：1.6 秒慢 AX + 无覆盖窗口（模拟 Android/Win11）持续期间绝不能断线重连抖动。
        var slowControllers: [String]? = ["vivo X Fold6"]
        var slowConnects = 0
        var slowDisconnects = 0
        var lastUpdated: [String]?
        let slowMonitor = UUMonitor(trusted: { true }, readControllers: {
            lock.lock(); let current = slowControllers; lock.unlock()
            Thread.sleep(forTimeInterval: 1.6)
            return current
        }, hasOverlay: { false })
        slowMonitor.onConnect = { slowConnects += 1 }
        slowMonitor.onDisconnect = { slowDisconnects += 1 }
        slowMonitor.onControllersUpdate = { lastUpdated = $0 }
        slowMonitor.start()

        RunLoop.main.run(until: Date().addingTimeInterval(5.2))
        precondition(slowConnects == 1, "1.6s 慢 AX 不应反复触发重连，实际 slowConnects=\(slowConnects)")
        precondition(slowDisconnects == 0, "1.6s 慢 AX 期间不应误判断开，实际 slowDisconnects=\(slowDisconnects)")
        precondition(slowMonitor.currentController == "vivo X Fold6", "应保留当前控制端名称")
        precondition(lastUpdated == ["vivo X Fold6"], "onControllersUpdate 应送出控制端")

        // 真正断开后，1.5s 防抖期满应正确触发一次断开
        lock.lock(); slowControllers = []; lock.unlock()
        RunLoop.main.run(until: Date().addingTimeInterval(4.2))
        precondition(slowDisconnects == 1, "真实断开后应触发一次 disconnect，实际 slowDisconnects=\(slowDisconnects)")
        precondition(slowConnects == 1, "断开后不应再次触发 connect")
        precondition(slowMonitor.currentController == nil, "断开后应清空 currentController")
        slowMonitor.stop()

        // 用例 3：三档自适应节流 + overlay 零等待唤醒 + 稳定会话降频 + 断开防抖 + onTrustChange 回调
        var adaptiveOverlay = false
        var adaptiveTrust = true
        var adaptiveReads = 0
        var adaptiveControllers: [String]? = []
        var adaptiveConnects = 0
        var adaptiveDisconnects = 0
        var trustEvents: [Bool] = []

        let adaptiveMonitor = UUMonitor(
            trusted: { adaptiveTrust },
            readControllers: {
                lock.lock(); adaptiveReads += 1; let c = adaptiveControllers; lock.unlock()
                return c
            },
            hasOverlay: { adaptiveOverlay }
        )
        adaptiveMonitor.onConnect = { adaptiveConnects += 1 }
        adaptiveMonitor.onDisconnect = { adaptiveDisconnects += 1 }
        adaptiveMonitor.onTrustChange = { trustEvents.append($0) }
        adaptiveMonitor.start()

        // 空闲且无 overlay：首拍立即读取 1 次，之后 3.6 秒内不得每秒轮询
        RunLoop.main.run(until: Date().addingTimeInterval(3.6))
        lock.lock(); let idleReads = adaptiveReads; lock.unlock()
        precondition(idleReads <= 2, "空闲时不应每秒刷 AX，实际 idleReads=\(idleReads)")
        precondition(trustEvents == [true], "启动首拍应回调一次权限状态")

        // 空闲节流期间调用 poke() 应立即唤醒 AX 读取而不必等满 5 秒
        lock.lock(); adaptiveReads = 0; lock.unlock()
        adaptiveMonitor.poke()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        lock.lock(); let pokeReads = adaptiveReads; lock.unlock()
        precondition(pokeReads == 1, "poke() 应在节流窗口内立即触发一次 AX 读取，实际 pokeReads=\(pokeReads)")

        // overlay 从 false 变为 true：下一拍立即唤醒 AX 读取，无需等待 5 秒空闲间隔
        lock.lock()
        adaptiveOverlay = true
        adaptiveControllers = ["iPad Air"]
        adaptiveReads = 0
        lock.unlock()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        lock.lock(); let wakeReads = adaptiveReads; lock.unlock()
        precondition(wakeReads >= 1, "overlay 出现后应立即唤醒 AX 读取")
        precondition(adaptiveMonitor.connected && adaptiveConnects == 2, "overlay 出现并识别控制端应触发连入与控制端就绪事件，实际 adaptiveConnects=\(adaptiveConnects)")
        precondition(adaptiveMonitor.currentController == "iPad Air", "应立即识别出控制端名称")

        // 稳定已识别的 overlay 会话期间：进入低频档位，接下来 3.5 秒内保持控制端且不再频繁读 AX
        lock.lock(); adaptiveReads = 0; lock.unlock()
        RunLoop.main.run(until: Date().addingTimeInterval(3.5))
        lock.lock(); let stableReads = adaptiveReads; lock.unlock()
        precondition(stableReads <= 1, "稳定会话期间应降频读 AX，实际 stableReads=\(stableReads)")
        precondition(adaptiveDisconnects == 0, "稳定会话期间不应断开")

        // overlay 消失后应失效缓存并在 2 秒内干净断开
        lock.lock()
        adaptiveOverlay = false
        adaptiveControllers = []
        lock.unlock()
        RunLoop.main.run(until: Date().addingTimeInterval(2.2))
        precondition(adaptiveDisconnects == 1, "overlay 消失后应在 2 秒内干净断开，实际 disconnects=\(adaptiveDisconnects)")

        // 权限状态翻转回调
        adaptiveTrust = false
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        adaptiveTrust = true
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        precondition(trustEvents == [true, false, true], "权限状态变化应实时回调 onTrustChange，实际 \(trustEvents)")
        adaptiveMonitor.stop()

        // 用例 4：回归测试：stop() 递增代际计数，彻底丢弃停止后才回到主线程的在途 AX 回调
        var ghostUpdates: [[String]?] = []
        var ghostConnects = 0
        let genMonitor = UUMonitor(
            trusted: { true },
            readControllers: {
                Thread.sleep(forTimeInterval: 0.30)
                return ["Ghost Device"]
            },
            hasOverlay: { false }
        )
        genMonitor.onControllersUpdate = { ghostUpdates.append($0) }
        genMonitor.onConnect = { ghostConnects += 1 }
        genMonitor.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        genMonitor.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.55))
        precondition(ghostUpdates.isEmpty, "stop() 后返回的在途 AX 回调必须被代际计数丢弃，实际 \(ghostUpdates)")
        precondition(ghostConnects == 0 && !genMonitor.connected && genMonitor.currentController == nil,
                     "stop() 后迟到的 AX 回调绝不能触发连接或污染状态")

        // stop() 后立即重启：旧代际在途读取结果被丢弃，新代际读取结果正常生效
        var phase = 0
        var restartUpdates: [[String]?] = []
        let restartMonitor = UUMonitor(
            trusted: { true },
            readControllers: {
                lock.lock()
                phase += 1
                let currentPhase = phase
                lock.unlock()
                if currentPhase == 1 {
                    Thread.sleep(forTimeInterval: 0.25)
                    return ["Old Ghost"]
                }
                return ["Fresh Device"]
            },
            hasOverlay: { false }
        )
        restartMonitor.onControllersUpdate = { restartUpdates.append($0) }
        restartMonitor.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        restartMonitor.stop()
        restartMonitor.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.65))
        precondition(!restartUpdates.contains(where: { $0 == ["Old Ghost"] }),
                     "重启前的旧代际回调必须被丢弃，实际 \(restartUpdates)")
        precondition(restartMonitor.currentController == "Fresh Device",
                     "重启后的新代际读取结果应正常生效，实际 \(String(describing: restartMonitor.currentController))")
        restartMonitor.stop()
        precondition(!restartMonitor.connected && restartMonitor.currentController == nil,
                     "stop() 后必须清空 connected 与 currentController")

        // 用例 5：回归测试：覆盖窗口消失前启动的慢 AX 读取（未超 staleReadLimit）绝不能在断开后引发幽灵重连！
        let ghostStartSema = DispatchSemaphore(value: 0)
        let ghostReleaseSema = DispatchSemaphore(value: 0)
        var ghostOverlay = true
        var ghostSessionConnects = 0
        var ghostSessionDisconnects = 0
        var ghostReads = 0
        let staleDropMonitor = UUMonitor(
            trusted: { true },
            readControllers: {
                lock.lock(); ghostReads += 1; let idx = ghostReads; lock.unlock()
                if idx == 1 {
                    ghostStartSema.signal()
                    _ = ghostReleaseSema.wait(timeout: .now() + 3.0)
                    return ["Stale iPad"]
                }
                return []
            },
            hasOverlay: { ghostOverlay },
            tickInterval: 0.05,
            cacheTTL: 0.25,
            staleReadLimit: 2.5,
            idleAXInterval: 0.5,
            stableAXInterval: 0.5,
            disconnectDebounce: 0.12
        )
        staleDropMonitor.onConnect = { ghostSessionConnects += 1 }
        staleDropMonitor.onDisconnect = { ghostSessionDisconnects += 1 }
        staleDropMonitor.start()
        precondition(ghostStartSema.wait(timeout: .now() + 1.0) == .success)
        precondition(ghostSessionConnects == 1)

        // 覆盖窗口消失并等待防抖断线，随后才放行在断线前发起、耗时远小于 staleReadLimit 的慢 AX 结果
        ghostOverlay = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.30))
        precondition(ghostSessionDisconnects == 1 && !staleDropMonitor.connected,
                     "覆盖窗口消失超防抖期应干净断开，实际 disconnects=\(ghostSessionDisconnects)")
        ghostReleaseSema.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.20))
        precondition(ghostSessionConnects == 1 && !staleDropMonitor.connected && staleDropMonitor.currentController == nil,
                     "覆盖窗口消失前启动的在途 AX 快照绝不能在断线后引发幽灵重连，实际 connects=\(ghostSessionConnects)")
        staleDropMonitor.stop()

        // 用例 6：回归测试：apply 先于 onControllersUpdate 执行（回调读取到最新 currentController），且 poke() 不误断纯 AX 会话
        let orderControllers: [String]? = ["PureAX Tablet"]
        var observedControllerInCallback: String?
        var pureAXDisconnects = 0
        let orderMonitor = UUMonitor(
            trusted: { true },
            readControllers: {
                lock.lock(); let c = orderControllers; lock.unlock()
                return c
            },
            hasOverlay: { false },
            tickInterval: 0.05,
            cacheTTL: 0.4,
            staleReadLimit: 1.0,
            idleAXInterval: 0.5,
            stableAXInterval: 0.5,
            disconnectDebounce: 0.12
        )
        orderMonitor.onDisconnect = { pureAXDisconnects += 1 }
        orderMonitor.onControllersUpdate = { list in
            if list == ["PureAX Tablet"] {
                observedControllerInCallback = orderMonitor.currentController
            }
        }
        orderMonitor.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.20))
        precondition(orderMonitor.connected && observedControllerInCallback == "PureAX Tablet",
                     "onControllersUpdate 触发时 monitor.currentController 必须已同步更新，实际 \(String(describing: observedControllerInCallback))")
        // 连续 poke() 绝不把活跃纯 AX 会话误判断开
        orderMonitor.poke()
        RunLoop.main.run(until: Date().addingTimeInterval(0.10))
        precondition(pureAXDisconnects == 0 && orderMonitor.connected,
                     "poke() 绝不能清空仍在有效期内的纯 AX 缓存导致误断线")
        orderMonitor.stop()

        // 用例 7：显式转换表 + 回归测试（权限撤销或 UU 退出前启动的在途 AX 读取绝不能触发幽灵连接或回调）
        precondition(UUMonitor.canTransitionLifecycle(from: .stopped, to: .running))
        precondition(UUMonitor.canTransitionLifecycle(from: .running, to: .stopped))
        precondition(!UUMonitor.canTransitionLifecycle(from: .running, to: .running))
        precondition(UUMonitor.canTransitionAXFlight(from: .idle, to: .inFlight))
        precondition(UUMonitor.canTransitionAXFlight(from: .inFlight, to: .idle))
        precondition(!UUMonitor.canTransitionAXFlight(from: .inFlight, to: .inFlight))

        for mode in ["trustLoss", "uuExit"] {
            let startSema = DispatchSemaphore(value: 0)
            let releaseSema = DispatchSemaphore(value: 0)
            var trustedFlag = true
            var runningFlag = true
            var ghostConnect = 0
            var ghostCallbacks = 0
            var startedOnce = false
            let raceMonitor = UUMonitor(
                trusted: { lock.lock(); defer { lock.unlock() }; return trustedFlag },
                readControllers: {
                    lock.lock()
                    let first = !startedOnce
                    startedOnce = true
                    lock.unlock()
                    if first {
                        startSema.signal()
                        _ = releaseSema.wait(timeout: .now() + 2.0)
                        return ["GhostAfter\(mode)"]
                    }
                    return []
                },
                hasOverlay: { false },
                isUURunning: { lock.lock(); defer { lock.unlock() }; return runningFlag },
                tickInterval: 0.04,
                cacheTTL: 0.25,
                staleReadLimit: 2.0,
                idleAXInterval: 0.08,
                stableAXInterval: 0.08,
                disconnectDebounce: 0.1
            )
            raceMonitor.onConnect = { ghostConnect += 1 }
            raceMonitor.onControllersUpdate = { _ in ghostCallbacks += 1 }
            raceMonitor.start()
            precondition(startSema.wait(timeout: .now() + 1.0) == .success)
            lock.lock()
            if mode == "trustLoss" { trustedFlag = false } else { runningFlag = false }
            lock.unlock()
            // 等待至少一个 tick 观察到权限撤销或 UU 退出并递增 axReadGeneration
            RunLoop.main.run(until: Date().addingTimeInterval(0.10))
            releaseSema.signal()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            precondition(ghostConnect == 0 && ghostCallbacks == 0 && !raceMonitor.connected && raceMonitor.currentController == nil,
                         "\(mode) 前发起的在途 AX 读取绝不能触发幽灵连接或回调，connect=\(ghostConnect), cb=\(ghostCallbacks)")
            raceMonitor.stop()
        }

        print("PASS: blocked AX responsive + stale rejected + 1.6s slow-AX no-flap + adaptive polling, trust change, stop/drop/trustLoss/uuExit generation guard, callback order & explicit transition tables")
    }
}
