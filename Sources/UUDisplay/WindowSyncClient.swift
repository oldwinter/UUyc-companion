// macOS 控制端窗口尺寸上报客户端模式：
// 用法：UUDisplay --sync-window-to <url> [--token-env <VAR> | --token-file <path>] [--device <name>] [--slot <name>] [--titlebar-pt <pt>] [--inset-top <px>] [--inset-bottom <px>] [--save] [--watch]
// 通过 CGWindowListCopyWindowInfo 定位本机 UURemote 远控窗口几何区域，优先读取 CGDisplayCopyDisplayMode 实时像素比
//（不可用时回退 NSScreen.backingScaleFactor），扣除标题栏与可选工具栏 inset 计算精确物理像素；--watch 模式监听窗口变化，停稳 500ms 后自动 POST 上报。
import AppKit
import CoreGraphics
import Foundation

struct WindowSyncClientOptions: Equatable {
    var targetURL: String
    var tokenEnv: String = "UUYC_SYNC_TOKEN"
    var tokenFile: String?
    var device: String?
    var slotName: String?
    var insetTopPx: Int = 0
    var insetBottomPx: Int = 0
    var save: Bool = false
    var watch: Bool = false
    var titleBarPoints: CGFloat = 28
    var debounceSeconds: TimeInterval = 0.5
}

struct WindowCandidate: Equatable {
    let ownerName: String
    let title: String
    let layer: Int
    let bounds: CGRect
}

struct ComputedWindowPixels: Equatable {
    let width: Int
    let height: Int
    let scale: Double
    let hiDPI: Bool
}

enum WindowSyncClient {
    static func parseArgs(_ args: [String]) -> WindowSyncClientOptions? {
        guard let idx = args.firstIndex(of: "--sync-window-to"), idx + 1 < args.count else {
            return nil
        }
        var opts = WindowSyncClientOptions(targetURL: args[idx + 1])
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--sync-window-to":
                i += 2
            case "--token-env":
                if i + 1 < args.count { opts.tokenEnv = args[i + 1]; i += 2 } else { i += 1 }
            case "--token-file":
                if i + 1 < args.count { opts.tokenFile = args[i + 1]; i += 2 } else { i += 1 }
            case "--device":
                if i + 1 < args.count { opts.device = args[i + 1]; i += 2 } else { i += 1 }
            case "--slot":
                if i + 1 < args.count { opts.slotName = args[i + 1]; i += 2 } else { i += 1 }
            case "--inset-top":
                if i + 1 < args.count { opts.insetTopPx = max(0, Int(args[i + 1]) ?? 0); i += 2 } else { i += 1 }
            case "--inset-bottom":
                if i + 1 < args.count { opts.insetBottomPx = max(0, Int(args[i + 1]) ?? 0); i += 2 } else { i += 1 }
            case "--titlebar-pt":
                if i + 1 < args.count {
                    if let parsed = Double(args[i + 1]), parsed.isFinite {
                        opts.titleBarPoints = min(500, max(0, CGFloat(parsed)))
                    }
                    i += 2
                } else {
                    i += 1
                }
            case "--save":
                opts.save = true; i += 1
            case "--watch":
                opts.watch = true; i += 1
            default:
                i += 1
            }
        }
        return opts
    }

    /// 从窗口列表中挑选面积最大的 UURemote 主/远控窗口（排除菜单栏层与小浮窗）
    static func selectUURemoteWindow(from candidates: [WindowCandidate]) -> WindowCandidate? {
        candidates
            .filter { cand in
                let owner = cand.ownerName.lowercased()
                let isUU = owner == "uuremote" || owner.contains("uuremote") || cand.ownerName.contains("UU远程")
                return isUU && !owner.contains("server") && !owner.contains("helper") && !owner.contains("daemon")
                    && cand.layer == 0
                    && cand.bounds.width >= 320 && cand.bounds.height >= 240
            }
            .max { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) }
    }

    /// 根据窗口 bounds、所在屏幕缩放因子与 inset 计算目标物理像素（偶数对齐）
    static func computeTargetPixels(
        windowBounds: CGRect,
        screenBounds: CGRect?,
        scale: Double,
        titleBarPoints: CGFloat,
        insetTopPx: Int,
        insetBottomPx: Int
    ) -> ComputedWindowPixels? {
        guard scale.isFinite, titleBarPoints.isFinite, titleBarPoints >= 0, titleBarPoints <= 500,
              windowBounds.width.isFinite, windowBounds.height.isFinite,
              windowBounds.width > 0, windowBounds.height > 0 else {
            return nil
        }
        let effScale = min(8.0, max(1.0, scale))
        // 若窗口占满整个屏幕（全屏模式），不再扣除标准窗口标题栏
        let isFullscreen: Bool
        if let sb = screenBounds {
            isFullscreen = abs(windowBounds.width - sb.width) <= 2 && abs(windowBounds.height - sb.height) <= 2
        } else {
            isFullscreen = false
        }
        let deductedTitlePx = isFullscreen ? 0 : Int((titleBarPoints * CGFloat(effScale)).rounded())
        let rawW = Int((windowBounds.width * CGFloat(effScale)).rounded())
        let rawH = Int((windowBounds.height * CGFloat(effScale)).rounded()) - deductedTitlePx - max(0, insetTopPx) - max(0, insetBottomPx)
        let alignedW = rawW & ~1
        let alignedH = rawH & ~1
        guard DeviceConfig.validSize.contains(alignedW), DeviceConfig.validSize.contains(alignedH) else {
            return nil
        }
        return ComputedWindowPixels(width: alignedW, height: alignedH, scale: effScale, hiDPI: effScale >= 1.5)
    }

    private static func currentCandidates() -> [WindowCandidate] {
        let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return raw.compactMap { item in
            guard let owner = item[kCGWindowOwnerName as String] as? String,
                  let layer = item[kCGWindowLayer as String] as? Int,
                  let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict) else {
                return nil
            }
            let title = (item[kCGWindowName as String] as? String) ?? ""
            return WindowCandidate(ownerName: owner, title: title, layer: layer, bounds: rect)
        }
    }

    private static func screenInfo(for cgRect: CGRect) -> (bounds: CGRect?, scale: Double) {
        let center = CGPoint(x: cgRect.midX, y: cgRect.midY)
        let displays = PhysicalDisplays.onlineDisplays()
        let matchedID = displays.first { CGDisplayBounds($0).contains(center) } ?? CGMainDisplayID()
        let bounds = CGDisplayBounds(matchedID)
        // CLI --watch 进程无 AppKit RunLoop，优先信任实时 CoreGraphics 显示模式像素比，避免 NSScreen.screens 缓存失真
        if let mode = CGDisplayCopyDisplayMode(matchedID), mode.width > 0 {
            return (bounds, Double(mode.pixelWidth) / Double(mode.width))
        }
        var scale = 2.0
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == matchedID {
                scale = Double(screen.backingScaleFactor)
                break
            }
        }
        return (bounds, scale)
    }

    static func resolveToken(opts: WindowSyncClientOptions) -> String? {
        if let file = opts.tokenFile {
            let expanded = (file as NSString).expandingTildeInPath
            if let raw = try? String(contentsOfFile: expanded, encoding: .utf8) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            return nil
        }
        if let envVal = ProcessInfo.processInfo.environment[opts.tokenEnv]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envVal.isEmpty {
            return envVal
        }
        return nil
    }

    static func endpointURL(base: String) -> URL? {
        var cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        let full = cleaned.hasSuffix("/v1/fit-window") ? cleaned : "\(cleaned)/v1/fit-window"
        guard let comps = URLComponents(string: full),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        return comps.url
    }

    private struct FitResponseStatusEnvelope: Decodable {
        let ok: Bool?
        let error: String?
        let detail: String?
    }

    /// 单次落定（first-wins）的请求结果状态机，杜绝 completed 与 timedOut 同时为真
    final class SendFitState: @unchecked Sendable {
        enum PhaseKind: Equatable { case pending, completed, timedOut }

        enum Phase {
            case pending
            case completed((ok: Bool, statusCode: Int, message: String))
            case timedOut

            var kind: PhaseKind {
                switch self {
                case .pending: return .pending
                case .completed: return .completed
                case .timedOut: return .timedOut
                }
            }
        }

        static let timeoutFallback: (ok: Bool, statusCode: Int, message: String) = (false, 0, "request timed out")

        static func canTransition(from: PhaseKind, to: PhaseKind) -> Bool {
            from == .pending && (to == .completed || to == .timedOut)
        }

        private let lock = NSLock()
        private var phase: Phase = .pending

        var phaseKind: PhaseKind {
            lock.lock(); defer { lock.unlock() }
            return phase.kind
        }

        func complete(with value: (ok: Bool, statusCode: Int, message: String)) {
            lock.lock()
            if Self.canTransition(from: phase.kind, to: .completed) {
                phase = .completed(value)
            }
            lock.unlock()
        }

        func markTimedOut() -> (ok: Bool, statusCode: Int, message: String) {
            lock.lock()
            defer { lock.unlock() }
            if Self.canTransition(from: phase.kind, to: .timedOut) {
                phase = .timedOut
            }
            return readLocked()
        }

        func readResult() -> (ok: Bool, statusCode: Int, message: String) {
            lock.lock()
            defer { lock.unlock() }
            return readLocked()
        }

        private func readLocked() -> (ok: Bool, statusCode: Int, message: String) {
            switch phase {
            case .completed(let value): return value
            case .pending, .timedOut: return Self.timeoutFallback
            }
        }
    }

    /// 直连局域网 / Tailscale 专用会话：禁用系统 HTTP 代理，防止明文 Bearer Token 经本机代理泄露或被代理拦截
    private static let directSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    static func sendFit(
        url: URL,
        token: String,
        payload: FitWindowRequest,
        requestTimeout: TimeInterval = 5.0,
        waitTimeout: TimeInterval = 6.0
    ) -> (ok: Bool, statusCode: Int, message: String) {
        guard let bodyData = try? JSONEncoder().encode(payload) else {
            return (false, 0, "failed to encode payload")
        }
        var req = URLRequest(url: url, timeoutInterval: max(0.1, requestTimeout))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = bodyData

        let sema = DispatchSemaphore(value: 0)
        let state = SendFitState()

        let task = directSession.dataTask(with: req) { data, resp, err in
            defer { sema.signal() }
            let computed: (ok: Bool, statusCode: Int, message: String)
            if let err {
                computed = (false, 0, err.localizedDescription)
            } else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let envelope = data.flatMap { try? JSONDecoder().decode(FitResponseStatusEnvelope.self, from: $0) }
                let payloadOK = (envelope?.ok == true)
                let succeeded = (200..<300).contains(code) && payloadOK
                let message: String
                if !succeeded, let errCode = envelope?.error, !errCode.isEmpty {
                    let suffix = envelope?.detail.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
                    message = "\(errCode)\(suffix) | \(body)"
                } else {
                    message = body
                }
                computed = (succeeded, code, message)
            }
            state.complete(with: computed)
        }
        task.resume()

        let waitResult = sema.wait(timeout: .now() + max(0.05, waitTimeout))
        if waitResult == .timedOut {
            let out = state.markTimedOut()
            task.cancel()
            return out
        }

        return state.readResult()
    }

    static func runCLI(args: [String]) -> Int32 {
        guard let opts = parseArgs(args) else {
            fputs("用法：UUDisplay --sync-window-to <url> [--token-env <VAR> | --token-file <path>] [--device <name>] [--slot <name>] [--titlebar-pt <pt>] [--inset-top <px>] [--inset-bottom <px>] [--save] [--watch]\n", stderr)
            return 2
        }
        guard let url = endpointURL(base: opts.targetURL) else {
            fputs("❌ 无效目标地址：\(opts.targetURL)\n", stderr)
            return 2
        }
        guard let token = resolveToken(opts: opts) else {
            let sourceDesc = opts.tokenFile.map { "文件 \($0)" } ?? "环境变量 \(opts.tokenEnv)"
            fputs("❌ 未读取到 Bearer Token（请检查 \(sourceDesc)）\n", stderr)
            return 2
        }

        func captureCurrent() -> ComputedWindowPixels? {
            guard let win = selectUURemoteWindow(from: currentCandidates()) else { return nil }
            let info = screenInfo(for: win.bounds)
            return computeTargetPixels(
                windowBounds: win.bounds,
                screenBounds: info.bounds,
                scale: info.scale,
                titleBarPoints: opts.titleBarPoints,
                insetTopPx: opts.insetTopPx,
                insetBottomPx: opts.insetBottomPx
            )
        }

        let resolvedDevice = opts.device ?? Host.current().localizedName

        func report(_ px: ComputedWindowPixels) -> Bool {
            let payload = FitWindowRequest(
                device: resolvedDevice,
                width: px.width,
                height: px.height,
                scale: px.scale,
                hiDPI: px.hiDPI,
                save: opts.save || (opts.slotName != nil),
                slotName: opts.slotName
            )
            let res = sendFit(url: url, token: token, payload: payload)
            if res.ok {
                print("✅ 已上报 \(px.width)×\(px.height)（scale=\(String(format: "%.1f", px.scale)), hiDPI=\(px.hiDPI)）→ HTTP \(res.statusCode) \(res.message)")
                return true
            }
            fputs("⚠️ 上报失败 HTTP \(res.statusCode)：\(res.message)\n", stderr)
            return false
        }

        if !opts.watch {
            guard let px = captureCurrent() else {
                fputs("❌ 未检测到可见的 UURemote 远控窗口（请确认 UU远程 已打开远控画面）\n", stderr)
                return 1
            }
            return report(px) ? 0 : 1
        }

        print("👀 正在监听本机 UURemote 窗口大小变化（停稳 \(Int(opts.debounceSeconds * 1000))ms 自动上报，Ctrl+C 退出）…")
        var lastSent: ComputedWindowPixels?
        var pending: ComputedWindowPixels?
        var pendingSince: TimeInterval = 0

        while true {
            autoreleasepool {
                let now = ProcessInfo.processInfo.systemUptime
                if let px = captureCurrent() {
                    if px != pending {
                        pending = px
                        pendingSince = now
                    } else if px != lastSent, (now - pendingSince) >= opts.debounceSeconds {
                        if report(px) {
                            lastSent = px
                        } else {
                            // 必须基于调用返回后的单调时钟计算退避，避免 5s 超时后立即 0 退避重试风暴
                            pendingSince = ProcessInfo.processInfo.systemUptime + 1.5
                        }
                    }
                } else {
                    pending = nil
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
}
