// 局域网 / Tailscale 窗口尺寸同步内置轻量 HTTP 服务（基于 Apple 原生 Network.framework NWListener，零外部依赖）
// 安全边界：
//   - 默认关闭；开启后默认仅监听 127.0.0.1:18421，需显式开启 windowSyncBindAll 才监听 0.0.0.0（仅限可信局域网/Tailscale）
//   - 32 字节高熵随机 Bearer Token 独立保存在 ~/Library/Application Support/UUDisplay/window-sync-token（POSIX O_CREAT|O_EXCL 0600 原子写入，绝不写日志）
//   - 常量时间 Token 校验、请求总大小上限 16KB、单请求端到端超时 3 秒（含读包与主线程处理）、并发连接上限 16、严格尺寸区间校验与偶数对齐
import Darwin
import Foundation
import Network
import Security

// MARK: - 本机局域网 / Tailscale IPv4 纯只读探测（P1-7）

enum DetectedHostAddressKind: String, Codable, Equatable {
    case tailscale
    case lan
}

struct DetectedHostAddress: Equatable, Hashable, Identifiable {
    let interfaceName: String
    let ip: String
    let kind: DetectedHostAddressKind

    var id: String { "\(interfaceName)|\(ip)" }

    var displayLabel: String {
        switch kind {
        case .tailscale: return "Tailscale · \(ip) (\(interfaceName))"
        case .lan: return "局域网 · \(ip) (\(interfaceName))"
        }
    }
}

struct WindowSyncLastEvent: Equatable {
    let timestamp: Date
    let deviceName: String
    let width: Int
    let height: Int
    let hiDPI: Bool
    let slotName: String?

    var logicalSize: (width: Int, height: Int) {
        let ep = hiDPI ? (width & ~1, height & ~1) : (width, height)
        return hiDPI ? (ep.0 / 2, ep.1 / 2) : ep
    }

    var summaryText: String {
        let ls = logicalSize
        let scale = hiDPI ? "2x 高清" : "1x 标准"
        let slot = slotName.map { " [\($0)]" } ?? ""
        return "\(deviceName) · 显示 \(ls.width)×\(ls.height) · \(scale)\(slot)"
    }
}

enum NetworkAddressDetector {
    /// 纯函数校验并分类 IPv4：排除回环 (127.0.0.0/8)、未指定 (0.0.0.0/8)、链路本地 (169.254.0.0/16) 与组播/保留地址 (>= 224.0.0.0)；
    /// 识别 Tailscale CGNAT (100.64.0.0/10) 与局域网 IPv4 地址。
    static func classifyIPv4(_ ip: String) -> DetectedHostAddressKind? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for p in parts {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let v = Int(p), (0...255).contains(v) else {
                return nil
            }
            octets.append(v)
        }
        let a = octets[0], b = octets[1]
        // 排除 0.x.x.x, 127.x.x.x (loopback), 169.254.x.x (APIPA link-local), >= 224.x.x.x (multicast/reserved)
        if a == 0 || a == 127 || a >= 224 { return nil }
        if a == 169 && b == 254 { return nil }
        // Tailscale CGNAT 100.64.0.0/10 (100.64.0.0 - 100.127.255.255)
        if a == 100 && (64...127).contains(b) {
            return .tailscale
        }
        return .lan
    }

    /// 按使用直觉排序并按 IP 去重：优先常见物理网口局域网 (en0/en1)，其次 Tailscale (100.64/10)，其次其他活跃接口
    static func rankAndDeduplicate(_ raw: [(interfaceName: String, ip: String)]) -> [DetectedHostAddress] {
        var candidates: [DetectedHostAddress] = []
        for (iface, ip) in raw {
            guard let kind = classifyIPv4(ip) else { continue }
            candidates.append(DetectedHostAddress(interfaceName: iface, ip: ip, kind: kind))
        }
        func priority(_ addr: DetectedHostAddress) -> Int {
            switch addr.kind {
            case .lan:
                if addr.interfaceName == "en0" { return 0 }
                if addr.interfaceName == "en1" { return 1 }
                if addr.interfaceName.hasPrefix("en") { return 2 }
                return 4
            case .tailscale:
                return 3
            }
        }
        candidates.sort { lhs, rhs in
            let pl = priority(lhs), pr = priority(rhs)
            if pl != pr { return pl < pr }
            if lhs.interfaceName != rhs.interfaceName { return lhs.interfaceName < rhs.interfaceName }
            return lhs.ip < rhs.ip
        }
        var seenIP: Set<String> = []
        var result: [DetectedHostAddress] = []
        for item in candidates where !seenIP.contains(item.ip) {
            seenIP.insert(item.ip)
            result.append(item)
        }
        return result
    }

    /// 基于 POSIX getifaddrs 只读枚举本机活跃 IPv4 接口（仅 IFF_UP && !IFF_LOOPBACK）
    static func detectHostIPv4Addresses() -> [DetectedHostAddress] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { Darwin.freeifaddrs(first) }

        var raw: [(interfaceName: String, ip: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ifaceName = String(cString: current.pointee.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = Darwin.getnameinfo(
                sa,
                socklen_t(sa.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard rc == 0 else { continue }
            let ip = String(cString: hostname)
            raw.append((interfaceName: ifaceName, ip: ip))
        }
        return rankAndDeduplicate(raw)
    }
}

enum WindowSyncTokenStore {
    static let defaultURL = ConfigStore.dir.appendingPathComponent("window-sync-token")

    static func generateHexToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let rc = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if rc != errSecSuccess {
            for i in 0..<byteCount { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func load(from url: URL = defaultURL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count >= 32 ? trimmed : nil
    }

    /// 原子 0600 写入：使用 POSIX open(O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW, 0o600) 创建同目录临时文件后 rename 替换，
    /// 彻底消除先 0644 落盘再 chmod 的竞态暴露窗口。
    @discardableResult
    static func save(_ token: String, to url: URL = defaultURL) -> Bool {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return false
        }
        guard let data = (token + "\n").data(using: .utf8) else { return false }

        let tmpURL = dir.appendingPathComponent(".window-sync-token.\(UUID().uuidString).tmp")
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW
        let fd = Darwin.open(tmpURL.path, flags, mode_t(0o600))
        guard fd >= 0 else { return false }

        // 显式 fchmod 兜底（抵御异常 umask）
        _ = Darwin.fchmod(fd, mode_t(0o600))

        let writeOK = Log.writeAll(fd: fd, data: data)
        if writeOK {
            _ = Darwin.fsync(fd)
        }
        let closeRC = Darwin.close(fd)
        guard writeOK && closeRC == 0 else {
            _ = Darwin.unlink(tmpURL.path)
            return false
        }
        guard Darwin.rename(tmpURL.path, url.path) == 0 else {
            _ = Darwin.unlink(tmpURL.path)
            return false
        }
        return true
    }

    static func loadOrCreate(at url: URL = defaultURL) -> String {
        if let existing = load(from: url) {
            // 收紧可能残留的旧权限为 0600（O_NOFOLLOW 防符号链接跟随）
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
            if fd >= 0 {
                _ = Darwin.fchmod(fd, mode_t(0o600))
                _ = Darwin.close(fd)
            }
            return existing
        }
        let fresh = generateHexToken()
        if !save(fresh, to: url) {
            Log.info("⚠️ 写入窗口同步 Token 文件失败（\(url.path)），当前仅内存临时生效")
        }
        return fresh
    }

    /// 重新生成并原子落盘；写入失败返回 nil（调用方绝不覆盖内存中的旧有效 Token）
    static func reset(at url: URL = defaultURL) -> String? {
        let fresh = generateHexToken()
        guard save(fresh, to: url) else { return nil }
        return fresh
    }
}

struct WindowSyncActiveDisplayInfo: Codable, Equatable {
    var width: Int
    var height: Int
    var logicalWidth: Int
    var logicalHeight: Int
    var hiDPI: Bool
    var label: String
}

struct WindowSyncStatusPayload: Codable, Equatable {
    var version: String
    var hostMode: String
    var hostModeLabel: String
    var connected: Bool
    var controllerName: String?
    var activeDisplay: WindowSyncActiveDisplayInfo?
    var savedSlots: [String: [NamedDisplaySlot]]
}

struct FitWindowRequest: Codable, Equatable {
    var device: String?
    var width: Int
    var height: Int
    var scale: Double?
    var hiDPI: Bool?
    var save: Bool?
    var slotName: String?
    /// 可选逻辑尺寸模式：true 时 width/height 表示期望逻辑显示大小，配合 hiDPI=true 由服务端自动 ×2 转为物理渲染像素并安全夹紧至合法偶数范围；
    /// 省略或 false 时保持原有物理像素语义，完全向后兼容旧客户端。
    var logicalMode: Bool? = nil
}

struct FitWindowResponse: Codable, Equatable {
    var ok: Bool
    var device: String?
    var width: Int
    var height: Int
    var logicalWidth: Int
    var logicalHeight: Int
    var hiDPI: Bool
    var saved: Bool
    var slotName: String?
    var error: String? = nil
    var detail: String? = nil

    var httpStatusCode: Int {
        if ok { return 200 }
        switch error {
        case WindowFitErrorCode.persistFailed.rawValue:
            return 500
        case WindowFitErrorCode.shuttingDown.rawValue, "unavailable":
            return 503
        case WindowFitErrorCode.slotLimitReached.rawValue,
             WindowFitErrorCode.deviceLimitReached.rawValue:
            return 409
        default:
            return 400
        }
    }

    var httpStatusReason: String {
        switch httpStatusCode {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 409: return "Conflict"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Bad Request"
        }
    }
}

struct ParsedHTTPRequest: Equatable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

enum HTTPParseResult: Equatable {
    case incomplete
    case complete(ParsedHTTPRequest)
    case payloadTooLarge
    case badRequest(String)
}

enum WindowSyncHTTP {
    static let maxRequestBytes = 16 * 1024
    static let readTimeoutSeconds: TimeInterval = 3.0
    static let maxConcurrentConnections = 16

    /// 常量时间字符串比对，防时序侧信道泄露 Bearer Token
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard !ab.isEmpty, !bb.isEmpty else { return false }
        let maxLen = max(ab.count, bb.count)
        var diff: UInt8 = (ab.count == bb.count) ? 0 : 1
        for i in 0..<maxLen {
            let ca = i < ab.count ? ab[i] : 0
            let cb = i < bb.count ? bb[i] : 0
            diff |= ca ^ cb
        }
        return diff == 0
    }

    static func verifyBearerToken(headers: [String: String], expectedToken: String) -> Bool {
        guard let auth = headers["authorization"]?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        let prefix = "Bearer "
        guard auth.count > prefix.count,
              auth.prefix(prefix.count).lowercased() == prefix.lowercased() else {
            return false
        }
        let provided = String(auth.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return constantTimeEquals(provided, expectedToken)
    }

    static func parseRequest(from buffer: Data) -> HTTPParseResult {
        if buffer.count > maxRequestBytes {
            return .payloadTooLarge
        }
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])  // \r\n\r\n
        guard let range = buffer.range(of: separator) else {
            return .incomplete
        }
        let headerData = buffer[..<range.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .badRequest("invalid_utf8_headers")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .badRequest("missing_request_line")
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return .badRequest("malformed_request_line")
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""

        var headers: [String: String] = [:]
        var sawContentLength = false
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .badRequest("malformed_header")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                return .badRequest("malformed_header")
            }
            if key == "transfer-encoding" {
                return .badRequest("unsupported_transfer_encoding")
            }
            if key == "content-length" {
                if sawContentLength {
                    return .badRequest("duplicate_content_length")
                }
                sawContentLength = true
            }
            headers[key] = val
        }

        let contentLength: Int
        if let clStr = headers["content-length"] {
            guard !clStr.isEmpty,
                  clStr.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let cl = Int(clStr), cl >= 0 else {
                return .badRequest("invalid_content_length")
            }
            contentLength = cl
        } else {
            contentLength = 0
        }

        let headerLength = buffer.distance(from: buffer.startIndex, to: range.upperBound)
        let (expectedTotal, overflow) = headerLength.addingReportingOverflow(contentLength)
        if overflow || expectedTotal > maxRequestBytes {
            return .payloadTooLarge
        }
        guard buffer.count >= expectedTotal else {
            return .incomplete
        }
        let bodyEnd = buffer.index(range.upperBound, offsetBy: contentLength)
        let body = buffer[range.upperBound..<bodyEnd]
        return .complete(ParsedHTTPRequest(method: method, path: path, headers: headers, body: Data(body)))
    }

    /// 检测已收到的请求头中是否声明 `Expect: 100-continue`（仅在调用方确认处于 `.incomplete` 待收请求体阶段调用，消除 Windows PowerShell 5.1 POST 350–1000ms 停顿）
    static func wants100Continue(in buffer: Data) -> Bool {
        guard buffer.count <= maxRequestBytes else { return false }
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = buffer.range(of: separator) else { return false }
        let headerData = buffer[..<range.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return false }
        for line in headerText.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if key == "expect" {
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
                return val == "100-continue"
            }
        }
        return false
    }

    static func buildResponse(status: Int, reason: String, jsonBody: Data) -> Data {
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(jsonBody.count)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "\r\n"
        var out = Data(header.utf8)
        out.append(jsonBody)
        return out
    }

    static func errorResponse(status: Int, reason: String, code: String, detail: String? = nil) -> Data {
        var obj: [String: String] = ["error": code]
        if let detail { obj["detail"] = detail }
        let body = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{\"error\":\"internal\"}".utf8)
        return buildResponse(status: status, reason: reason, jsonBody: body)
    }

    struct ValidationError: Error, Equatable {
        let code: String
        let detail: String
    }

    /// 校验并规整 FitWindowRequest（支持物理模式与 logicalMode 逻辑 2x 换算夹紧 + 偶数对齐 + HiDPI 推断 + device/slotName 合法性校验，绝不静默截断）
    static func normalizeFitRequest(_ req: FitWindowRequest) -> Result<(width: Int, height: Int, hiDPI: Bool), ValidationError> {
        let hiDPI: Bool
        if let explicit = req.hiDPI {
            hiDPI = explicit
        } else if let scale = req.scale {
            hiDPI = scale >= 1.5
        } else {
            hiDPI = true
        }

        let alignedW: Int
        let alignedH: Int
        let sizeDetail = "width/height must be in \(DeviceConfig.validSize.lowerBound)...\(DeviceConfig.validSize.upperBound)"

        if req.logicalMode == true && hiDPI {
            let minLogical = DeviceConfig.validSize.lowerBound / 2
            let maxLogical = DeviceConfig.validSize.upperBound
            guard req.width >= minLogical, req.width <= maxLogical,
                  req.height >= minLogical, req.height <= maxLogical else {
                return .failure(ValidationError(
                    code: WindowFitErrorCode.invalidSize.rawValue,
                    detail: "logical width/height in HiDPI mode must be in \(minLogical)...\(maxLogical)"
                ))
            }
            let rawPhysW = min(req.width, Int.max / 2) * 2
            let rawPhysH = min(req.height, Int.max / 2) * 2
            alignedW = min(max(rawPhysW, DeviceConfig.validSize.lowerBound), DeviceConfig.validSize.upperBound) & ~1
            alignedH = min(max(rawPhysH, DeviceConfig.validSize.lowerBound), DeviceConfig.validSize.upperBound) & ~1
        } else {
            guard DeviceConfig.validSize.contains(req.width),
                  DeviceConfig.validSize.contains(req.height) else {
                return .failure(ValidationError(code: WindowFitErrorCode.invalidSize.rawValue, detail: sizeDetail))
            }
            alignedW = req.width & ~1
            alignedH = req.height & ~1
        }

        guard DeviceConfig.validSize.contains(alignedW),
              DeviceConfig.validSize.contains(alignedH) else {
            return .failure(ValidationError(code: WindowFitErrorCode.invalidSize.rawValue, detail: sizeDetail))
        }
        if let rawDev = req.device, !rawDev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch AppConfig.validateDeviceName(rawDev) {
            case .success:
                break
            case .failure(.tooLong(let max)):
                return .failure(ValidationError(code: WindowFitErrorCode.deviceNameTooLong.rawValue, detail: "device must be <= \(max) characters"))
            case .failure(.empty):
                return .failure(ValidationError(code: WindowFitErrorCode.invalidDeviceName.rawValue, detail: "device contains only control characters"))
            }
        }
        if let rawSlot = req.slotName, !rawSlot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch AppConfig.validateSlotName(rawSlot) {
            case .success:
                break
            case .failure(.tooLong(let max)):
                return .failure(ValidationError(code: WindowFitErrorCode.slotNameTooLong.rawValue, detail: "slotName must be <= \(max) characters"))
            case .failure(.empty):
                return .failure(ValidationError(code: WindowFitErrorCode.invalidSlotName.rawValue, detail: "slotName contains only control characters"))
            }
        }
        return .success((alignedW, alignedH, hiDPI))
    }
}

final class WindowSyncServer {
    enum ServerStateKind: Equatable {
        case stopped, starting, running, waiting, failed
    }

    enum ServerState: Equatable {
        case stopped(lastError: String?)
        case starting(generation: UInt64, bindAll: Bool)
        case running(generation: UInt64, port: UInt16, bindAll: Bool)
        case waiting(generation: UInt64, bindAll: Bool, error: String)
        case failed(error: String)

        var kind: ServerStateKind {
            switch self {
            case .stopped: return .stopped
            case .starting: return .starting
            case .running: return .running
            case .waiting: return .waiting
            case .failed: return .failed
            }
        }

        static func canTransition(from: ServerStateKind, to: ServerStateKind) -> Bool {
            switch (from, to) {
            case (.stopped, .stopped),
                 (.stopped, .starting),
                 (.stopped, .failed),
                 (.failed, .stopped),
                 (.failed, .starting),
                 (.failed, .failed),
                 (.starting, .running),
                 (.starting, .waiting),
                 (.starting, .failed),
                 (.starting, .stopped),
                 (.waiting, .running),
                 (.waiting, .waiting),
                 (.waiting, .failed),
                 (.waiting, .stopped),
                 (.running, .waiting),
                 (.running, .failed),
                 (.running, .stopped):
                return true
            default:
                return false
            }
        }
    }

    enum ConnectionPhaseKind: Equatable {
        case reading, routing, responding, closed
    }

    enum ConnectionPhase: Equatable {
        case reading(sentContinue: Bool)
        case routing
        case responding
        case closed

        var kind: ConnectionPhaseKind {
            switch self {
            case .reading: return .reading
            case .routing: return .routing
            case .responding: return .responding
            case .closed: return .closed
            }
        }

        static func canTransition(from: ConnectionPhaseKind, to: ConnectionPhaseKind) -> Bool {
            switch (from, to) {
            case (.reading, .reading),
                 (.reading, .routing),
                 (.reading, .responding),
                 (.reading, .closed),
                 (.routing, .responding),
                 (.routing, .closed),
                 (.responding, .closed):
                return true
            default:
                return false
            }
        }
    }

    private final class RequestGate: @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return _cancelled
        }

        func cancel() {
            lock.lock()
            _cancelled = true
            lock.unlock()
        }
    }

    private let queue = DispatchQueue(label: "uudisplay.window-sync-server")
    private let tokenURL: URL
    private let tokenLock = NSLock()
    private var cachedToken: String?
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var _serverGeneration: UInt64 = 0
    private var _state: ServerState = .stopped(lastError: nil)
    private var _lastSyncEvent: WindowSyncLastEvent?
    /// 仅在 self.queue 上读写：限制并发连接数并跟踪在途连接（`activeEntries.count` 为唯一并发数真相源）
    private var activeEntries: [ObjectIdentifier: (connection: NWConnection, timeout: DispatchWorkItem, gate: RequestGate)] = [:]

    let readTimeoutSeconds: TimeInterval
    let maxConcurrentConnections: Int

    var onStateChange: (() -> Void)?
    /// 主线程回调：读取当前运行状态（绝不包含 token）
    var statusProvider: (() -> WindowSyncStatusPayload)?
    /// 主线程回调：应用窗口尺寸并返回生效结果
    var fitWindowHandler: ((FitWindowRequest, Int, Int, Bool) -> FitWindowResponse)?

    init(
        tokenURL: URL = WindowSyncTokenStore.defaultURL,
        readTimeoutSeconds: TimeInterval = WindowSyncHTTP.readTimeoutSeconds,
        maxConcurrentConnections: Int = WindowSyncHTTP.maxConcurrentConnections
    ) {
        self.tokenURL = tokenURL
        self.readTimeoutSeconds = readTimeoutSeconds
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
    }

    deinit {
        stop()
    }

    private func transitionStateLocked(to next: ServerState) {
        precondition(
            ServerState.canTransition(from: _state.kind, to: next.kind),
            "Invalid WindowSyncServer.ServerState transition: \(_state.kind) -> \(next.kind)"
        )
        _state = next
    }

    private var currentServerGeneration: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return _serverGeneration
    }

    var state: ServerState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    var boundPort: UInt16? {
        if case .running(_, let port, _) = state { return port }
        return nil
    }

    var boundAllInterfaces: Bool {
        switch state {
        case .starting(_, let bindAll), .running(_, _, let bindAll), .waiting(_, let bindAll, _):
            return bindAll
        case .stopped, .failed:
            return false
        }
    }

    var lastError: String? {
        switch state {
        case .stopped(let err): return err
        case .waiting(_, _, let err), .failed(let err): return err
        case .starting, .running: return nil
        }
    }

    var lastSyncEvent: WindowSyncLastEvent? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _lastSyncEvent
    }

    private func recordSyncEvent(_ event: WindowSyncLastEvent) {
        stateLock.lock()
        _lastSyncEvent = event
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onStateChange?() }
    }

    /// 懒加载 Token（仅在真正读取或启动服务时才创建/访问磁盘文件，避免离线渲染或未启用服务时提前落盘）
    var token: String {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        if let cachedToken { return cachedToken }
        let loaded = WindowSyncTokenStore.loadOrCreate(at: tokenURL)
        cachedToken = loaded
        return loaded
    }

    /// 重置 Token：仅在磁盘原子 0600 写入成功后才更新内存值；写入失败返回 nil 且保留旧有效 Token
    @discardableResult
    func resetToken() -> String? {
        guard let fresh = WindowSyncTokenStore.reset(at: tokenURL) else {
            Log.info("⚠️ 重置窗口同步服务 Token 落盘失败，保留原 Token 不变")
            return nil
        }
        tokenLock.lock()
        cachedToken = fresh
        tokenLock.unlock()
        Log.info("已重置窗口尺寸同步服务 Bearer Token")
        return fresh
    }

    func start(port: UInt16, bindAll: Bool, onReady: ((UInt16?) -> Void)? = nil) {
        // 确保启动服务前 Token 已就绪
        _ = token
        stop()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwListener: NWListener
            let nwPort: NWEndpoint.Port = (port == 0) ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
            if bindAll {
                nwListener = try NWListener(using: params, on: nwPort)
            } else {
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
                nwListener = try NWListener(using: params)
            }

            stateLock.lock()
            let gen = _serverGeneration
            listener = nwListener
            transitionStateLocked(to: .starting(generation: gen, bindAll: bindAll))
            stateLock.unlock()

            var readyFired = false
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actualPort = nwListener.port?.rawValue ?? port
                    self.stateLock.lock()
                    let isCurrent = (self.listener === nwListener && self._serverGeneration == gen)
                    if isCurrent {
                        self.transitionStateLocked(to: .running(generation: gen, port: actualPort, bindAll: bindAll))
                    }
                    self.stateLock.unlock()
                    guard isCurrent else { return }
                    let hostText = bindAll ? "0.0.0.0" : "127.0.0.1"
                    Log.info("✅ 窗口尺寸同步服务已监听 \(hostText):\(actualPort)")
                    if !readyFired {
                        readyFired = true
                        onReady?(actualPort)
                    }
                    DispatchQueue.main.async { self.onStateChange?() }

                case .waiting(let err):
                    self.stateLock.lock()
                    let isCurrent = (self.listener === nwListener && self._serverGeneration == gen)
                    if isCurrent {
                        self.transitionStateLocked(to: .waiting(generation: gen, bindAll: bindAll, error: err.localizedDescription))
                    }
                    self.stateLock.unlock()
                    guard isCurrent else { return }
                    Log.info("⚠️ 窗口尺寸同步服务监听等待中（可能端口冲突）：\(err.localizedDescription)")
                    if !readyFired {
                        readyFired = true
                        onReady?(nil)
                    }
                    DispatchQueue.main.async { self.onStateChange?() }

                case .failed(let err):
                    nwListener.stateUpdateHandler = nil
                    nwListener.newConnectionHandler = nil
                    nwListener.cancel()
                    self.stateLock.lock()
                    let isCurrent = (self.listener === nwListener && self._serverGeneration == gen)
                    if isCurrent {
                        self.listener = nil
                        self.transitionStateLocked(to: .failed(error: err.localizedDescription))
                    }
                    self.stateLock.unlock()
                    guard isCurrent else { return }
                    Log.info("⚠️ 窗口尺寸同步服务启动失败：\(err.localizedDescription)")
                    if !readyFired {
                        readyFired = true
                        onReady?(nil)
                    }
                    DispatchQueue.main.async { self.onStateChange?() }

                case .cancelled:
                    self.stateLock.lock()
                    let isCurrent = (self.listener === nwListener && self._serverGeneration == gen)
                    if isCurrent {
                        self.listener = nil
                        self.transitionStateLocked(to: .stopped(lastError: nil))
                    }
                    self.stateLock.unlock()
                    if isCurrent && !readyFired {
                        readyFired = true
                        onReady?(nil)
                    }
                    DispatchQueue.main.async { self.onStateChange?() }

                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }

            nwListener.start(queue: queue)
        } catch {
            stateLock.lock()
            listener = nil
            transitionStateLocked(to: .failed(error: error.localizedDescription))
            stateLock.unlock()
            Log.info("⚠️ 创建窗口尺寸同步服务失败：\(error.localizedDescription)")
            onReady?(nil)
            DispatchQueue.main.async { self.onStateChange?() }
        }
    }

    func stop() {
        stateLock.lock()
        _serverGeneration &+= 1
        let old = listener
        listener = nil
        transitionStateLocked(to: .stopped(lastError: nil))
        stateLock.unlock()

        old?.stateUpdateHandler = nil
        old?.newConnectionHandler = nil
        old?.cancel()
        queue.async { [weak self] in
            guard let self else { return }
            let entries = self.activeEntries.values
            self.activeEntries.removeAll()
            for entry in entries {
                entry.gate.cancel()
                entry.timeout.cancel()
                entry.connection.cancel()
            }
        }
        DispatchQueue.main.async { [weak self] in self?.onStateChange?() }
    }

    /// 必须在 self.queue 上调用：发送单次 HTTP 响应并在有界时间内关闭连接，确保不遗留半开 socket 或槽位泄漏
    private func sendAndClose(
        connection: NWConnection,
        data: Data,
        closeAfter: TimeInterval,
        onClosed: @escaping () -> Void
    ) {
        let forceClose = DispatchWorkItem { [weak self, weak connection] in
            connection?.cancel()
            self?.queue.async { onClosed() }
        }
        queue.asyncAfter(deadline: .now() + closeAfter, execute: forceClose)
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            forceClose.cancel()
            connection.cancel()
            self?.queue.async { onClosed() }
        })
    }

    /// 必须在 self.queue 上调用（NWListener.newConnectionHandler 运行在 self.queue）
    private func handleConnection(_ connection: NWConnection) {
        if activeEntries.count >= maxConcurrentConnections {
            connection.start(queue: queue)
            let busyResp = WindowSyncHTTP.errorResponse(status: 503, reason: "Service Unavailable", code: "too_many_connections")
            sendAndClose(connection: connection, data: busyResp, closeAfter: 0.5, onClosed: {})
            return
        }

        let serverGen = currentServerGeneration
        let connID = ObjectIdentifier(connection)
        let gate = RequestGate()
        var buffer = Data()
        // 严格限定在 self.queue 单线程串行访问的显式连接状态机（替代 sentContinue / responded / slotReleased 三枚散落布尔）
        var connPhase: ConnectionPhase = .reading(sentContinue: false)

        func transitionConnection(to next: ConnectionPhase) {
            precondition(
                ConnectionPhase.canTransition(from: connPhase.kind, to: next.kind),
                "Invalid WindowSyncServer.ConnectionPhase transition: \(connPhase.kind) -> \(next.kind)"
            )
            connPhase = next
        }

        func closeSlotOnQueue() {
            guard connPhase != .closed else { return }
            transitionConnection(to: .closed)
            activeEntries.removeValue(forKey: connID)
        }

        let timeoutItem = DispatchWorkItem { [weak self, weak connection] in
            guard let self else { return }
            guard connPhase.kind == .reading || connPhase.kind == .routing else {
                closeSlotOnQueue()
                return
            }
            gate.cancel()
            guard let connection else {
                closeSlotOnQueue()
                return
            }
            transitionConnection(to: .responding)
            let resp = WindowSyncHTTP.errorResponse(status: 408, reason: "Request Timeout", code: "timeout")
            self.sendAndClose(connection: connection, data: resp, closeAfter: 0.5) {
                closeSlotOnQueue()
            }
        }
        activeEntries[connID] = (connection: connection, timeout: timeoutItem, gate: gate)
        queue.asyncAfter(deadline: .now() + readTimeoutSeconds, execute: timeoutItem)

        func finishOnQueue(with data: Data) {
            guard connPhase.kind == .reading || connPhase.kind == .routing else { return }
            transitionConnection(to: .responding)
            gate.cancel()
            timeoutItem.cancel()
            sendAndClose(connection: connection, data: data, closeAfter: 1.0) {
                closeSlotOnQueue()
            }
        }

        /// 线程安全应答闭包：无论调用方位于主线程还是其他线程，一律切回 self.queue 串行校验 connPhase 与发送
        let safeReply: (Data) -> Void = { [weak self] data in
            self?.queue.async {
                finishOnQueue(with: data)
            }
        }

        func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, isComplete, error in
                guard let self else { return }
                guard case .reading(let sentContinue) = connPhase, !gate.isCancelled else {
                    if connPhase != .responding {
                        closeSlotOnQueue()
                    }
                    return
                }
                if let chunk, !chunk.isEmpty {
                    buffer.append(chunk)
                }

                switch WindowSyncHTTP.parseRequest(from: buffer) {
                case .payloadTooLarge:
                    finishOnQueue(with: WindowSyncHTTP.errorResponse(status: 413, reason: "Payload Too Large", code: "payload_too_large"))
                    return
                case .badRequest(let detail):
                    finishOnQueue(with: WindowSyncHTTP.errorResponse(status: 400, reason: "Bad Request", code: "bad_request", detail: detail))
                    return
                case .complete(let req):
                    transitionConnection(to: .routing)
                    self.route(req, serverGeneration: serverGen, gate: gate, reply: safeReply)
                    return
                case .incomplete:
                    if !sentContinue && WindowSyncHTTP.wants100Continue(in: buffer) {
                        transitionConnection(to: .reading(sentContinue: true))
                        connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                    }
                    if isComplete || error != nil {
                        gate.cancel()
                        timeoutItem.cancel()
                        connection.cancel()
                        closeSlotOnQueue()
                    } else {
                        receiveNext()
                    }
                }
            }
        }

        connection.start(queue: queue)
        receiveNext()
    }

    private func route(_ req: ParsedHTTPRequest, serverGeneration: UInt64, gate: RequestGate, reply: @escaping (Data) -> Void) {
        guard !gate.isCancelled, currentServerGeneration == serverGeneration else { return }
        guard WindowSyncHTTP.verifyBearerToken(headers: req.headers, expectedToken: token) else {
            reply(WindowSyncHTTP.errorResponse(status: 401, reason: "Unauthorized", code: "unauthorized"))
            return
        }

        switch (req.method, req.path) {
        case ("GET", "/v1/status"):
            DispatchQueue.main.async { [weak self] in
                guard let self, !gate.isCancelled, self.currentServerGeneration == serverGeneration else { return }
                guard let provider = self.statusProvider else {
                    reply(WindowSyncHTTP.errorResponse(status: 503, reason: "Service Unavailable", code: "unavailable"))
                    return
                }
                let payload = provider()
                let enc = JSONEncoder()
                enc.outputFormatting = [.sortedKeys]
                if let data = try? enc.encode(payload) {
                    reply(WindowSyncHTTP.buildResponse(status: 200, reason: "OK", jsonBody: data))
                } else {
                    reply(WindowSyncHTTP.errorResponse(status: 500, reason: "Internal Server Error", code: "encode_failed"))
                }
            }

        case ("POST", "/v1/fit-window"):
            guard let decoded = try? JSONDecoder().decode(FitWindowRequest.self, from: req.body) else {
                reply(WindowSyncHTTP.errorResponse(status: 400, reason: "Bad Request", code: "invalid_json"))
                return
            }
            switch WindowSyncHTTP.normalizeFitRequest(decoded) {
            case .failure(let err):
                reply(WindowSyncHTTP.errorResponse(
                    status: 400,
                    reason: "Bad Request",
                    code: err.code,
                    detail: err.detail
                ))
            case .success(let norm):
                DispatchQueue.main.async { [weak self] in
                    // 若连接已 408 超时或服务已 stop()，绝不继续执行有副作用的 fitWindowHandler 写盘/改屏
                    guard let self, !gate.isCancelled, self.currentServerGeneration == serverGeneration else { return }
                    guard let handler = self.fitWindowHandler else {
                        reply(WindowSyncHTTP.errorResponse(status: 503, reason: "Service Unavailable", code: "unavailable"))
                        return
                    }
                    let resp = handler(decoded, norm.width, norm.height, norm.hiDPI)
                    if resp.ok {
                        self.recordSyncEvent(WindowSyncLastEvent(
                            timestamp: Date(),
                            deviceName: resp.device ?? decoded.device ?? "未知控制端",
                            width: resp.width,
                            height: resp.height,
                            hiDPI: resp.hiDPI,
                            slotName: resp.slotName
                        ))
                    }
                    let enc = JSONEncoder()
                    enc.outputFormatting = [.sortedKeys]
                    if let data = try? enc.encode(resp) {
                        reply(WindowSyncHTTP.buildResponse(
                            status: resp.httpStatusCode,
                            reason: resp.httpStatusReason,
                            jsonBody: data
                        ))
                    } else {
                        reply(WindowSyncHTTP.errorResponse(status: 500, reason: "Internal Server Error", code: "encode_failed"))
                    }
                }
            }

        default:
            reply(WindowSyncHTTP.errorResponse(status: 404, reason: "Not Found", code: "not_found"))
        }
    }
}
