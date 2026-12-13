// 局域网 / Tailscale 窗口尺寸同步内置轻量 HTTP 服务（基于 Apple 原生 Network.framework NWListener，零外部依赖）
// 安全边界：
//   - 默认关闭；开启后默认仅监听 127.0.0.1:18421，需显式开启 windowSyncBindAll 才监听 0.0.0.0
//   - 32 字节高熵随机 Bearer Token 独立保存在 ~/Library/Application Support/UUDisplay/window-sync-token（0600），绝不写日志
//   - 常量时间 Token 校验、请求总大小上限 16KB、连接读超时 3 秒、严格尺寸区间校验与偶数对齐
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

    @discardableResult
    static func save(_ token: String, to url: URL = defaultURL) -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = (token + "\n").data(using: .utf8) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    static func loadOrCreate(at url: URL = defaultURL) -> String {
        if let existing = load(from: url) {
            // 确保权限收紧为 0600
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: url.path)
            return existing
        }
        let fresh = generateHexToken()
        _ = save(fresh, to: url)
        return fresh
    }

    @discardableResult
    static func reset(at url: URL = defaultURL) -> String {
        let fresh = generateHexToken()
        _ = save(fresh, to: url)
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
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let contentLength: Int
        if let clStr = headers["content-length"] {
            guard let cl = Int(clStr), cl >= 0 else {
                return .badRequest("invalid_content_length")
            }
            contentLength = cl
        } else {
            contentLength = 0
        }

        let bodyStart = range.upperBound
        let expectedTotal = bodyStart + contentLength
        if expectedTotal > maxRequestBytes {
            return .payloadTooLarge
        }
        guard buffer.count >= expectedTotal else {
            return .incomplete
        }
        let body = buffer[bodyStart..<expectedTotal]
        return .complete(ParsedHTTPRequest(method: method, path: path, headers: headers, body: Data(body)))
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
    }

    /// 校验并规整 FitWindowRequest（320...16384 区间校验 + 偶数对齐 + HiDPI 推断）
    static func normalizeFitRequest(_ req: FitWindowRequest) -> Result<(width: Int, height: Int, hiDPI: Bool), ValidationError> {
        guard DeviceConfig.validSize.contains(req.width),
              DeviceConfig.validSize.contains(req.height) else {
            return .failure(ValidationError(code: "size_out_of_range"))
        }
        let alignedW = req.width & ~1
        let alignedH = req.height & ~1
        guard DeviceConfig.validSize.contains(alignedW),
              DeviceConfig.validSize.contains(alignedH) else {
            return .failure(ValidationError(code: "size_out_of_range"))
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
    private let queue = DispatchQueue(label: "uudisplay.window-sync-server")
    private let tokenURL: URL
    private let tokenLock = NSLock()
    private var currentToken: String
    private var listener: NWListener?
    private(set) var isRunning = false
    private(set) var boundPort: UInt16?
    private(set) var boundAllInterfaces = false
    private(set) var lastError: String?

    var onStateChange: (() -> Void)?
    /// 主线程回调：读取当前运行状态（绝不包含 token）
    var statusProvider: (() -> WindowSyncStatusPayload)?
    /// 主线程回调：应用窗口尺寸并返回生效结果
    var fitWindowHandler: ((FitWindowRequest, Int, Int, Bool) -> FitWindowResponse)?

    init(tokenURL: URL = WindowSyncTokenStore.defaultURL) {
        self.tokenURL = tokenURL
        self.currentToken = WindowSyncTokenStore.loadOrCreate(at: tokenURL)
    }

    var token: String {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return currentToken
    }

    @discardableResult
    func resetToken() -> String {
        let fresh = WindowSyncTokenStore.reset(at: tokenURL)
        tokenLock.lock()
        currentToken = fresh
        tokenLock.unlock()
        Log.info("已重置窗口尺寸同步服务 Bearer Token")
        return fresh
    }

    func start(port: UInt16, bindAll: Bool, onReady: ((UInt16?) -> Void)? = nil) {
        stop()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwListener: NWListener
            if bindAll {
                let nwPort: NWEndpoint.Port = (port == 0) ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
                nwListener = try NWListener(using: params, on: nwPort)
            } else {
                let nwPort: NWEndpoint.Port = (port == 0) ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
                nwListener = try NWListener(using: params)
            }

            boundAllInterfaces = bindAll
            lastError = nil

            var readyFired = false
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actualPort = nwListener.port?.rawValue
                    self.isRunning = true
                    self.boundPort = actualPort
                    self.lastError = nil
                    let hostText = bindAll ? "0.0.0.0" : "127.0.0.1"
                    Log.info("✅ 窗口尺寸同步服务已监听 \(hostText):\(actualPort ?? port)")
                    if !readyFired {
                        readyFired = true
                        onReady?(actualPort)
                    }
                    DispatchQueue.main.async { self.onStateChange?() }
                case .failed(let err):
                    self.isRunning = false
                    self.boundPort = nil
                    self.lastError = err.localizedDescription
                    Log.info("⚠️ 窗口尺寸同步服务启动失败：\(err.localizedDescription)")
                    if !readyFired {
                        readyFired = true
                        onReady?(nil)
                    }
                    DispatchQueue.main.async { self.onStateChange?() }
                case .cancelled:
                    self.isRunning = false
                    self.boundPort = nil
                    DispatchQueue.main.async { self.onStateChange?() }
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }

            listener = nwListener
            nwListener.start(queue: queue)
        } catch {
            isRunning = false
            boundPort = nil
            lastError = error.localizedDescription
            Log.info("⚠️ 创建窗口尺寸同步服务失败：\(error.localizedDescription)")
            onReady?(nil)
            DispatchQueue.main.async { self.onStateChange?() }
        }
    }

    func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        boundPort = nil
        DispatchQueue.main.async { [weak self] in self?.onStateChange?() }
    }

    private func handleConnection(_ connection: NWConnection) {
        var buffer = Data()
        var responded = false

        let timeoutItem = DispatchWorkItem { [weak connection] in
            guard !responded else { return }
            responded = true
            let resp = WindowSyncHTTP.errorResponse(status: 408, reason: "Request Timeout", code: "timeout")
            connection?.send(content: resp, completion: .contentProcessed { _ in
                connection?.cancel()
            })
        }
        queue.asyncAfter(deadline: .now() + WindowSyncHTTP.readTimeoutSeconds, execute: timeoutItem)

        func finish(with data: Data) {
            guard !responded else { return }
            responded = true
            timeoutItem.cancel()
            connection.send(content: data, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }

        func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, isComplete, error in
                guard let self, !responded else { return }
                if let chunk, !chunk.isEmpty {
                    buffer.append(chunk)
                }

                switch WindowSyncHTTP.parseRequest(from: buffer) {
                case .payloadTooLarge:
                    finish(with: WindowSyncHTTP.errorResponse(status: 413, reason: "Payload Too Large", code: "payload_too_large"))
                    return
                case .badRequest(let detail):
                    finish(with: WindowSyncHTTP.errorResponse(status: 400, reason: "Bad Request", code: "bad_request", detail: detail))
                    return
                case .complete(let req):
                    self.route(req, reply: finish)
                    return
                case .incomplete:
                    if isComplete || error != nil {
                        responded = true
                        timeoutItem.cancel()
                        connection.cancel()
                    } else {
                        receiveNext()
                    }
                }
            }
        }

        connection.start(queue: queue)
        receiveNext()
    }

    private func route(_ req: ParsedHTTPRequest, reply: @escaping (Data) -> Void) {
        guard WindowSyncHTTP.verifyBearerToken(headers: req.headers, expectedToken: token) else {
            reply(WindowSyncHTTP.errorResponse(status: 401, reason: "Unauthorized", code: "unauthorized"))
            return
        }

        switch (req.method, req.path) {
        case ("GET", "/v1/status"):
            DispatchQueue.main.async { [weak self] in
                guard let self, let provider = self.statusProvider else {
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
                    detail: "width/height must be in \(DeviceConfig.validSize.lowerBound)...\(DeviceConfig.validSize.upperBound)"
                ))
            case .success(let norm):
                DispatchQueue.main.async { [weak self] in
                    guard let self, let handler = self.fitWindowHandler else {
                        reply(WindowSyncHTTP.errorResponse(status: 503, reason: "Service Unavailable", code: "unavailable"))
                        return
                    }
                    let resp = handler(decoded, norm.width, norm.height, norm.hiDPI)
                    let enc = JSONEncoder()
                    enc.outputFormatting = [.sortedKeys]
                    if let data = try? enc.encode(resp) {
                        reply(WindowSyncHTTP.buildResponse(status: 200, reason: "OK", jsonBody: data))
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
