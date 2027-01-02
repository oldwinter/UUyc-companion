// 局域网 / Tailscale 窗口尺寸同步内置轻量 HTTP 服务（基于 Apple 原生 Network.framework NWListener，零外部依赖）
// 安全边界：
//   - 默认关闭；开启后默认仅监听 127.0.0.1:18421，需显式开启 windowSyncBindAll 才监听 0.0.0.0（仅限可信局域网/Tailscale）
//   - 32 字节高熵随机 Bearer Token 独立保存在 ~/Library/Application Support/UUDisplay/window-sync-token（POSIX O_CREAT|O_EXCL 0600 原子写入，绝不写日志）
//   - 常量时间 Token 校验、请求总大小上限 16KB、单请求端到端超时 3 秒（含读包与主线程处理）、并发连接上限 16、严格尺寸区间校验与偶数对齐
import Darwin
import Foundation
import Network
import Security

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

        var writeOK = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { writeOK = false; return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeOK = false
                    break
                }
            }
        }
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

    /// 校验并规整 FitWindowRequest（320...16384 区间校验 + 偶数对齐 + HiDPI 推断 + device/slotName 合法性校验，绝不静默截断）
    static func normalizeFitRequest(_ req: FitWindowRequest) -> Result<(width: Int, height: Int, hiDPI: Bool), ValidationError> {
        let sizeDetail = "width/height must be in \(DeviceConfig.validSize.lowerBound)...\(DeviceConfig.validSize.upperBound)"
        guard DeviceConfig.validSize.contains(req.width),
              DeviceConfig.validSize.contains(req.height) else {
            return .failure(ValidationError(code: WindowFitErrorCode.invalidSize.rawValue, detail: sizeDetail))
        }
        let alignedW = req.width & ~1
        let alignedH = req.height & ~1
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
        let hiDPI: Bool
        if let explicit = req.hiDPI {
            hiDPI = explicit
        } else if let scale = req.scale {
            hiDPI = scale >= 1.5
        } else {
            hiDPI = true
        }
        return .success((alignedW, alignedH, hiDPI))
    }
}

final class WindowSyncServer {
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
    private var _isRunning = false
    private var _boundPort: UInt16?
    private var _boundAllInterfaces = false
    private var _lastError: String?
    /// 仅在 self.queue 上读写：限制并发连接数并跟踪在途连接，确保 stop() 立即取消并彻底杜绝槽位泄漏
    private var activeConnections = 0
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

    private var currentServerGeneration: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return _serverGeneration
    }

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _isRunning
    }

    var boundPort: UInt16? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _boundPort
    }

    var boundAllInterfaces: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _boundAllInterfaces
    }

    var lastError: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _lastError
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
            _boundAllInterfaces = bindAll
            _lastError = nil
            listener = nwListener
            stateLock.unlock()

            var readyFired = false
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actualPort = nwListener.port?.rawValue
                    self.stateLock.lock()
                    let isCurrent = (self.listener === nwListener)
                    if isCurrent {
                        self._isRunning = true
                        self._boundPort = actualPort
                        self._lastError = nil
                    }
                    self.stateLock.unlock()
                    guard isCurrent else { return }
                    let hostText = bindAll ? "0.0.0.0" : "127.0.0.1"
                    Log.info("✅ 窗口尺寸同步服务已监听 \(hostText):\(actualPort ?? port)")
                    if !readyFired {
                        readyFired = true
                        onReady?(actualPort)
                    }
                    DispatchQueue.main.async { self.onStateChange?() }

                case .waiting(let err):
                    self.stateLock.lock()
                    let isCurrent = (self.listener === nwListener)
                    if isCurrent {
                        self._isRunning = false
                        self._boundPort = nil
                        self._lastError = err.localizedDescription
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
                    let isCurrent = (self.listener === nwListener)
                    if isCurrent {
                        self.listener = nil
                        self._isRunning = false
                        self._boundPort = nil
                        self._lastError = err.localizedDescription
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
                    if self.listener === nwListener {
                        self.listener = nil
                        self._isRunning = false
                        self._boundPort = nil
                    }
                    self.stateLock.unlock()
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
            _isRunning = false
            _boundPort = nil
            _lastError = error.localizedDescription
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
        _isRunning = false
        _boundPort = nil
        stateLock.unlock()

        old?.stateUpdateHandler = nil
        old?.newConnectionHandler = nil
        old?.cancel()
        queue.async { [weak self] in
            guard let self else { return }
            let entries = self.activeEntries.values
            self.activeEntries.removeAll()
            self.activeConnections = 0
            for entry in entries {
                entry.gate.cancel()
                entry.timeout.cancel()
                entry.connection.cancel()
            }
        }
        DispatchQueue.main.async { [weak self] in self?.onStateChange?() }
    }

    /// 必须在 self.queue 上调用（NWListener.newConnectionHandler 运行在 self.queue）
    private func handleConnection(_ connection: NWConnection) {
        if activeConnections >= maxConcurrentConnections {
            connection.start(queue: queue)
            let rejectDeadline = DispatchWorkItem { [weak connection] in
                connection?.cancel()
            }
            queue.asyncAfter(deadline: .now() + 0.5, execute: rejectDeadline)
            let busyResp = WindowSyncHTTP.errorResponse(status: 503, reason: "Service Unavailable", code: "too_many_connections")
            connection.send(content: busyResp, completion: .contentProcessed { _ in
                rejectDeadline.cancel()
                connection.cancel()
            })
            return
        }

        let serverGen = currentServerGeneration
        let connID = ObjectIdentifier(connection)
        let gate = RequestGate()
        activeConnections += 1
        var buffer = Data()
        var sentContinue = false
        // 以下状态全部严格限定在 self.queue 单线程串行访问，彻底消除跨线程数据竞争与双发响应
        var responded = false
        var slotReleased = false

        func releaseSlotOnQueue() {
            if !slotReleased {
                slotReleased = true
                activeEntries.removeValue(forKey: connID)
                activeConnections = max(0, activeConnections - 1)
            }
        }

        let timeoutItem = DispatchWorkItem { [weak self, weak connection] in
            guard let self else { return }
            guard !responded else {
                releaseSlotOnQueue()
                return
            }
            responded = true
            gate.cancel()
            guard let connection else {
                releaseSlotOnQueue()
                return
            }
            let forceClose = DispatchWorkItem { [weak self, weak connection] in
                connection?.cancel()
                self?.queue.async { releaseSlotOnQueue() }
            }
            self.queue.asyncAfter(deadline: .now() + 0.5, execute: forceClose)
            let resp = WindowSyncHTTP.errorResponse(status: 408, reason: "Request Timeout", code: "timeout")
            connection.send(content: resp, completion: .contentProcessed { [weak self] _ in
                forceClose.cancel()
                connection.cancel()
                self?.queue.async { releaseSlotOnQueue() }
            })
        }
        activeEntries[connID] = (connection: connection, timeout: timeoutItem, gate: gate)
        queue.asyncAfter(deadline: .now() + readTimeoutSeconds, execute: timeoutItem)

        func finishOnQueue(with data: Data) {
            guard !responded else { return }
            responded = true
            gate.cancel()
            timeoutItem.cancel()
            let forceClose = DispatchWorkItem { [weak self, weak connection] in
                connection?.cancel()
                self?.queue.async { releaseSlotOnQueue() }
            }
            queue.asyncAfter(deadline: .now() + 1.0, execute: forceClose)
            connection.send(content: data, completion: .contentProcessed { [weak self] _ in
                forceClose.cancel()
                connection.cancel()
                self?.queue.async { releaseSlotOnQueue() }
            })
        }

        /// 线程安全应答闭包：无论调用方位于主线程还是其他线程，一律切回 self.queue 串行校验 responded 与发送
        let safeReply: (Data) -> Void = { [weak self] data in
            self?.queue.async {
                finishOnQueue(with: data)
            }
        }

        func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, isComplete, error in
                guard let self else { return }
                guard !responded, !gate.isCancelled else {
                    releaseSlotOnQueue()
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
                    self.route(req, serverGeneration: serverGen, gate: gate, reply: safeReply)
                    return
                case .incomplete:
                    if !sentContinue && WindowSyncHTTP.wants100Continue(in: buffer) {
                        sentContinue = true
                        connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                    }
                    if isComplete || error != nil {
                        responded = true
                        gate.cancel()
                        timeoutItem.cancel()
                        connection.cancel()
                        releaseSlotOnQueue()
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
