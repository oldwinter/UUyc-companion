// IOKit 电源断言工具：
// 1. 检测 UURemoteServer 是否持有 PreventUserIdleDisplaySleep（零权限、跨全屏、不抖动的原生远控在线信号）
// 2. 在远控建屏与断开收尾窗口持有伴侣自己的防屏幕休眠断言，避免断开瞬间空闲休眠导致 CGError=1014
import Foundation
import IOKit.pwr_mgt

enum UUPowerAssertion {
    /// 纯字典解析（便于单元测试，无需触碰真实 IOKit）
    static func hasUUDisplayAssertion(in dict: [AnyHashable: Any]) -> Bool {
        for value in dict.values {
            guard let list = value as? [[String: Any]] else { continue }
            for item in list {
                let proc = (item["Process Name"] as? String) ?? ""
                let type = (item[kIOPMAssertionTypeKey as String] as? String)
                    ?? (item["AssertType"] as? String) ?? ""
                if proc == "UURemoteServer",
                   type == kIOPMAssertionTypePreventUserIdleDisplaySleep || type == "PreventUserIdleDisplaySleep" {
                    return true
                }
            }
        }
        return false
    }

    /// UURemoteServer 正在推流/被控时系统会持有 PreventUserIdleDisplaySleep 断言
    static func uuServerHasDisplayAssertion() -> Bool {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let dict = raw?.takeRetainedValue() as? [AnyHashable: Any] else {
            return false
        }
        return hasUUDisplayAssertion(in: dict)
    }
}

protocol SleepGuarding: AnyObject {
    func beginSession()
    func beginClosing()
    func end()
}

/// 远控会话期间的防屏幕休眠守护（限时断言 + DispatchSourceTimer 平滑续期，不受菜单栏 RunLoop 模式冻结影响）
final class DisplaySleepGuard: SleepGuarding {
    private enum Mode { case idle, session, closing }

    private var assertionID: IOPMAssertionID = IOPMAssertionID(0)
    private var renewTimer: DispatchSourceTimer?
    private var mode: Mode = .idle
    private var generation: UInt64 = 0
    private let queue = DispatchQueue(label: "uudisplay.sleep-guard")
    private let lock = NSLock()
    private let renewInterval: TimeInterval
    private let createAssertion: (CFTimeInterval, String) -> IOPMAssertionID?
    private let releaseAssertion: (IOPMAssertionID) -> Void

    init(
        renewInterval: TimeInterval = 20,
        createAssertion: @escaping (CFTimeInterval, String) -> IOPMAssertionID? = DisplaySleepGuard.liveCreateAssertion,
        releaseAssertion: @escaping (IOPMAssertionID) -> Void = DisplaySleepGuard.liveReleaseAssertion
    ) {
        self.renewInterval = max(0.01, renewInterval)
        self.createAssertion = createAssertion
        self.releaseAssertion = releaseAssertion
    }

    deinit {
        end()
    }

    static func liveCreateAssertion(timeout: CFTimeInterval, reason: String) -> IOPMAssertionID? {
        var nextID: IOPMAssertionID = IOPMAssertionID(0)
        let rc = IOPMAssertionCreateWithDescription(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            reason as CFString,
            nil, nil, nil,
            timeout,
            kIOPMAssertionTimeoutActionRelease as CFString,
            &nextID
        )
        return (rc == kIOReturnSuccess && nextID != IOPMAssertionID(0)) ? nextID : nil
    }

    static func liveReleaseAssertion(_ id: IOPMAssertionID) {
        if id != IOPMAssertionID(0) {
            IOPMAssertionRelease(id)
        }
    }

    func beginSession() {
        lock.lock()
        if mode == .session && renewTimer != nil {
            lock.unlock()
            return
        }
        generation &+= 1
        let gen = generation
        mode = .session
        let oldTimer = renewTimer
        let t = DispatchSource.makeTimerSource(queue: queue)
        let intervalMs = max(10, Int((renewInterval * 1000).rounded()))
        t.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(1000, intervalMs / 2))
        )
        t.setEventHandler { [weak self] in
            self?.acquire(timeout: 45, reason: "UUyc companion active remote display session", expectedGeneration: gen)
        }
        renewTimer = t
        lock.unlock()

        oldTimer?.cancel()
        t.resume()
        acquire(timeout: 45, reason: "UUyc companion active remote display session", expectedGeneration: gen)
    }

    /// 断开阶段：停止续期，换为 30 秒不续期的收尾保护断言
    func beginClosing() {
        lock.lock()
        generation &+= 1
        let gen = generation
        mode = .closing
        let t = renewTimer
        renewTimer = nil
        lock.unlock()

        t?.cancel()
        acquire(timeout: 30, reason: "UUyc companion display teardown handoff", expectedGeneration: gen)
    }

    func end() {
        lock.lock()
        generation &+= 1
        mode = .idle
        let t = renewTimer
        renewTimer = nil
        let old = assertionID
        assertionID = IOPMAssertionID(0)
        lock.unlock()

        t?.cancel()
        if old != IOPMAssertionID(0) {
            releaseAssertion(old)
        }
    }

    private func acquire(timeout: CFTimeInterval, reason: String, expectedGeneration: UInt64) {
        guard let nextID = createAssertion(timeout, reason), nextID != IOPMAssertionID(0) else { return }
        lock.lock()
        // 若在创建断言期间外部调用了 end()/beginClosing()/新一轮 beginSession()，立即释放过期断言避免 45s 泄漏
        if generation != expectedGeneration || mode == .idle {
            lock.unlock()
            releaseAssertion(nextID)
            return
        }
        let old = assertionID
        assertionID = nextID
        lock.unlock()
        if old != IOPMAssertionID(0) {
            releaseAssertion(old)
        }
    }
}
