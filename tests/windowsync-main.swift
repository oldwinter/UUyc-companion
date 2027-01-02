// WindowSyncServer 真实 localhost 端到端 HTTP 测试 + Token 0600 权限 + 常量时间比对 + WindowSyncClient 纯逻辑测试
import CoreGraphics
import Darwin
import Foundation

private func rawTCPExchange(port: UInt16, requestText: String) -> String {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    precondition(fd >= 0, "创建测试 TCP socket 失败")
    defer { _ = Darwin.close(fd) }

    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let connectRC = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    precondition(connectRC == 0, "连接 127.0.0.1:\(port) 失败，errno=\(errno)")

    let reqData = Data(requestText.utf8)
    reqData.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < raw.count {
            let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
            if n > 0 {
                sent += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    var response = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        if n > 0 {
            response.append(buf, count: n)
        } else if n < 0 && errno == EINTR {
            continue
        } else {
            break
        }
    }
    return String(data: response, encoding: .utf8) ?? ""
}

private func httpRequest(
    port: UInt16,
    method: String,
    path: String,
    token: String? = nil,
    body: Data? = nil
) -> (status: Int, bodyText: String) {
    let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
    var req = URLRequest(url: url, timeoutInterval: 5.0)
    req.httpMethod = method
    if let token {
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    if let body {
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
    }

    let sema = DispatchSemaphore(value: 0)
    var out = (status: 0, bodyText: "")
    let cfg = URLSessionConfiguration.ephemeral
    let session = URLSession(configuration: cfg)
    session.dataTask(with: req) { data, resp, err in
        defer { sema.signal() }
        if let err {
            out = (0, "ERR: \(err.localizedDescription)")
            return
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        out = (code, text)
    }.resume()

    let waitResult = sema.wait(timeout: .now() + 6.0)
    precondition(waitResult == .success, "HTTP 请求超时：\(method) \(path)")
    session.invalidateAndCancel()
    return out
}

@main struct WindowSyncTests {
    static func main() {
        Log.writeToFile = false
        // 1. 常量时间字符串比对与 Token 0600 权限测试
        precondition(WindowSyncHTTP.constantTimeEquals("abcdef123456", "abcdef123456"))
        precondition(!WindowSyncHTTP.constantTimeEquals("abcdef123456", "abcdef123457"))
        precondition(!WindowSyncHTTP.constantTimeEquals("abcdef", "abcdef123"))
        precondition(!WindowSyncHTTP.constantTimeEquals("", ""))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("uuyc-sync-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let tokenURL = tempDir.appendingPathComponent("window-sync-token")

        let server = WindowSyncServer(tokenURL: tokenURL)
        let token = server.token
        precondition(token.count == 64, "随机 Bearer Token 应为 32 字节 64 位 hex，实际 \(token.count)")
        let attrs = try! FileManager.default.attributesOfItem(atPath: tokenURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        precondition(perms == 0o600, "token 文件权限必须为 0600，实际 \(String(perms, radix: 8))")

        // 2. 启动真实 localhost NWListener（port=0 自动分配空闲端口，绝不冲突）
        var fitCallCount = 0
        var lastFitWidth = 0
        var lastFitHeight = 0
        var lastFitHiDPI = false
        var lastFitSlot: String?

        server.statusProvider = {
            WindowSyncStatusPayload(
                version: "1.5.0",
                hostMode: HostDisplayFormFactor.laptopWithBuiltIn.rawValue,
                hostModeLabel: "带内建屏笔记本（MacBook）",
                connected: true,
                controllerName: "Windows PC",
                activeDisplay: WindowSyncActiveDisplayInfo(
                    width: 2560, height: 1440, logicalWidth: 1280, logicalHeight: 720, hiDPI: true, label: "2560×1440 高清"
                ),
                savedSlots: ["Windows PC": [NamedDisplaySlot(name: "半屏", width: 1440, height: 1600, hiDPI: true)]]
            )
        }
        server.fitWindowHandler = { req, w, h, hiDPI in
            precondition(Thread.isMainThread, "fitWindowHandler 必须在主线程执行")
            let normalizedDevice = AppConfig.sanitizeDeviceName(req.device) ?? "Windows PC"
            let effectiveSlot = AppConfig.sanitizeSlotName(req.slotName)
            if effectiveSlot == "触发槽位满" {
                return FitWindowResponse(
                    ok: false,
                    device: normalizedDevice,
                    width: w,
                    height: h,
                    logicalWidth: hiDPI ? w / 2 : w,
                    logicalHeight: hiDPI ? h / 2 : h,
                    hiDPI: hiDPI,
                    saved: false,
                    slotName: effectiveSlot,
                    error: WindowFitErrorCode.slotLimitReached.rawValue,
                    detail: "该设备已达到命名槽位上限（最多 16 个）"
                )
            }
            if normalizedDevice == "TriggerPersistFail" {
                return FitWindowResponse(
                    ok: false,
                    device: normalizedDevice,
                    width: w,
                    height: h,
                    logicalWidth: hiDPI ? w / 2 : w,
                    logicalHeight: hiDPI ? h / 2 : h,
                    hiDPI: hiDPI,
                    saved: false,
                    slotName: effectiveSlot,
                    error: WindowFitErrorCode.persistFailed.rawValue,
                    detail: "保存配置文件失败：只读目录"
                )
            }
            if normalizedDevice == "TriggerShutdown" {
                return FitWindowResponse(
                    ok: false,
                    device: normalizedDevice,
                    width: w,
                    height: h,
                    logicalWidth: hiDPI ? w / 2 : w,
                    logicalHeight: hiDPI ? h / 2 : h,
                    hiDPI: hiDPI,
                    saved: false,
                    slotName: effectiveSlot,
                    error: WindowFitErrorCode.shuttingDown.rawValue,
                    detail: "服务正在退出"
                )
            }
            fitCallCount += 1
            lastFitWidth = w
            lastFitHeight = h
            lastFitHiDPI = hiDPI
            lastFitSlot = effectiveSlot
            return FitWindowResponse(
                ok: true,
                device: normalizedDevice,
                width: w,
                height: h,
                logicalWidth: hiDPI ? w / 2 : w,
                logicalHeight: hiDPI ? h / 2 : h,
                hiDPI: hiDPI,
                saved: req.save ?? false,
                slotName: effectiveSlot
            )
        }

        var boundPort: UInt16 = 0
        let readySema = DispatchSemaphore(value: 0)
        server.start(port: 0, bindAll: false) { port in
            boundPort = port ?? 0
            readySema.signal()
        }
        precondition(readySema.wait(timeout: .now() + 5.0) == .success && boundPort > 0, "WindowSyncServer 应在本地端口就绪")

        // 在后台线程执行 HTTP 请求，让主线程 RunLoop 持续派发 DispatchQueue.main.async 回调
        let doneSema = DispatchSemaphore(value: 0)
        var testFailure: String?
        DispatchQueue.global(qos: .userInitiated).async {
            defer { doneSema.signal() }

            // 2a. 401 无 Token
            let rNoAuth = httpRequest(port: boundPort, method: "GET", path: "/v1/status", token: nil)
            if rNoAuth.status != 401 { testFailure = "无 Token 应返回 401，实际 \(rNoAuth)"; return }

            // 2b. 401 错 Token
            let rBadAuth = httpRequest(port: boundPort, method: "GET", path: "/v1/status", token: String(repeating: "a", count: 64))
            if rBadAuth.status != 401 { testFailure = "错 Token 应返回 401，实际 \(rBadAuth)"; return }

            // 2c. 200 GET /v1/status（校验结构且绝不含 Token）
            let rStatus = httpRequest(port: boundPort, method: "GET", path: "/v1/status", token: token)
            if rStatus.status != 200 { testFailure = "GET /v1/status 应返回 200，实际 \(rStatus)"; return }
            if rStatus.bodyText.contains(token) { testFailure = "GET /v1/status 绝不能返回 Token 明文"; return }
            guard let statusData = rStatus.bodyText.data(using: .utf8),
                  let statusPayload = try? JSONDecoder().decode(WindowSyncStatusPayload.self, from: statusData),
                  statusPayload.version == "1.5.0",
                  statusPayload.controllerName == "Windows PC",
                  statusPayload.savedSlots["Windows PC"]?.count == 1 else {
                testFailure = "GET /v1/status 载荷解析不符：\(rStatus.bodyText)"
                return
            }

            // 2d. 400 越界尺寸（width=100 小于 320）
            let badSizeBody = #"{"width":100,"height":1080}"#.data(using: .utf8)!
            let rBadSize = httpRequest(port: boundPort, method: "POST", path: "/v1/fit-window", token: token, body: badSizeBody)
            if rBadSize.status != 400 { testFailure = "越界尺寸应返回 400，实际 \(rBadSize)"; return }

            let hugeSizeBody = #"{"width":20000,"height":1080}"#.data(using: .utf8)!
            let rHugeSize = httpRequest(port: boundPort, method: "POST", path: "/v1/fit-window", token: token, body: hugeSizeBody)
            if rHugeSize.status != 400 { testFailure = "超大尺寸应返回 400，实际 \(rHugeSize)"; return }

            // 2e. 200 POST /v1/fit-window（奇数像素应自动偶数对齐，并推断 HiDPI；验证 device / slotName 清洗与归一化返回）
            let goodBody = #"{"device":"  Windows PC\r\n  ","width":1921,"height":1081,"scale":2.0,"save":true,"slotName":"  半屏\n "}"#.data(using: .utf8)!
            let rFit = httpRequest(port: boundPort, method: "POST", path: "/v1/fit-window", token: token, body: goodBody)
            if rFit.status != 200 { testFailure = "POST /v1/fit-window 应返回 200，实际 \(rFit)"; return }
            guard let fitData = rFit.bodyText.data(using: .utf8),
                  let fitResp = try? JSONDecoder().decode(FitWindowResponse.self, from: fitData),
                  fitResp.ok, fitResp.device == "Windows PC", fitResp.width == 1920, fitResp.height == 1080,
                  fitResp.logicalWidth == 960, fitResp.logicalHeight == 540,
                  fitResp.hiDPI == true, fitResp.saved == true, fitResp.slotName == "半屏" else {
                testFailure = "POST /v1/fit-window 返回不符：\(rFit.bodyText)"
                return
            }

            // 2e-2. 纯空白/控制字符 slotName 应归一化为 nil
            let blankSlotBody = #"{"device":"测试电脑","width":1920,"height":1080,"scale":1.0,"save":false,"slotName":"  \r\n\t  "}"#.data(using: .utf8)!
            let rBlankSlot = httpRequest(port: boundPort, method: "POST", path: "/v1/fit-window", token: token, body: blankSlotBody)
            if rBlankSlot.status != 200 { testFailure = "空白 slotName 请求应返回 200，实际 \(rBlankSlot)"; return }
            guard let blankData = rBlankSlot.bodyText.data(using: .utf8),
                  let blankResp = try? JSONDecoder().decode(FitWindowResponse.self, from: blankData),
                  blankResp.ok, blankResp.device == "测试电脑", blankResp.slotName == nil else {
                testFailure = "空白 slotName 应归一化为 nil，实际 \(rBlankSlot.bodyText)"
                return
            }

            // 2f. 404 未知路由
            let rNotFound = httpRequest(port: boundPort, method: "GET", path: "/v1/nope", token: token)
            if rNotFound.status != 404 { testFailure = "未知路由应返回 404，实际 \(rNotFound)"; return }

            // 2g. 回归测试：未认证超大 Content-Length: Int.max 绝不触发整数溢出崩溃，返回 HTTP 413 且服务保持存活
            let overflowTCP = rawTCPExchange(
                port: boundPort,
                requestText: "POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 9223372036854775807\r\n\r\n"
            )
            if !overflowTCP.hasPrefix("HTTP/1.1 413 ") || !overflowTCP.contains("payload_too_large") {
                testFailure = "未认证 Content-Length=Int.max 必须返回 HTTP 413 payload_too_large，实际 \(overflowTCP)"
                return
            }

            // 2h. 重复 Content-Length 请求头返回 HTTP 400 duplicate_content_length
            let dupCLTCP = rawTCPExchange(
                port: boundPort,
                requestText: "POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 10\r\nContent-Length: 20\r\n\r\n"
            )
            if !dupCLTCP.hasPrefix("HTTP/1.1 400 ") || !dupCLTCP.contains("duplicate_content_length") {
                testFailure = "重复 Content-Length 请求头必须返回 HTTP 400 duplicate_content_length，实际 \(dupCLTCP)"
                return
            }

            // 2i. 超长 device/slotName 返回 400；ok=false 按语义返回 409 / 500 / 503 且客户端判定失败
            let tooLongDevice = String(repeating: "D", count: AppConfig.maxDeviceNameLength + 1)
            let tooLongDevBody = try! JSONEncoder().encode(FitWindowRequest(device: tooLongDevice, width: 1920, height: 1080, scale: 1.0, hiDPI: false, save: true, slotName: nil))
            let rTooLongDev = httpRequest(port: boundPort, method: "POST", path: "/v1/fit-window", token: token, body: tooLongDevBody)
            if rTooLongDev.status != 400 || !rTooLongDev.bodyText.contains("device_name_too_long") {
                testFailure = "超长 device 必须返回 400 device_name_too_long，实际 \(rTooLongDev)"
                return
            }

            let tooLongSlot = String(repeating: "槽", count: AppConfig.maxSlotNameLength + 1)
            let tooLongSlotBody = try! JSONEncoder().encode(FitWindowRequest(device: "Windows PC", width: 1920, height: 1080, scale: 1.0, hiDPI: false, save: true, slotName: tooLongSlot))
            let rTooLongSlot = httpRequest(port: boundPort, method: "POST", path: "/v1/fit-window", token: token, body: tooLongSlotBody)
            if rTooLongSlot.status != 400 || !rTooLongSlot.bodyText.contains("slot_name_too_long") {
                testFailure = "超长 slotName 必须返回 400 slot_name_too_long，实际 \(rTooLongSlot)"
                return
            }

            let fitURL = URL(string: "http://127.0.0.1:\(boundPort)/v1/fit-window")!
            let slotFullRes = WindowSyncClient.sendFit(
                url: fitURL,
                token: token,
                payload: FitWindowRequest(device: "Windows PC", width: 1920, height: 1080, scale: 1.0, hiDPI: false, save: true, slotName: "触发槽位满")
            )
            if slotFullRes.ok || slotFullRes.statusCode != 409 || !slotFullRes.message.contains("slot_limit_reached") {
                testFailure = "槽位上限拒绝必须返回 HTTP 409 且客户端判定 ok=false，实际 \(slotFullRes)"
                return
            }

            let persistFailRes = WindowSyncClient.sendFit(
                url: fitURL,
                token: token,
                payload: FitWindowRequest(device: "TriggerPersistFail", width: 1920, height: 1080, scale: 1.0, hiDPI: false, save: true, slotName: nil)
            )
            if persistFailRes.ok || persistFailRes.statusCode != 500 || !persistFailRes.message.contains("persist_failed") {
                testFailure = "配置落盘失败必须返回 HTTP 500 且客户端判定 ok=false，实际 \(persistFailRes)"
                return
            }

            let shutdownRes = WindowSyncClient.sendFit(
                url: fitURL,
                token: token,
                payload: FitWindowRequest(device: "TriggerShutdown", width: 1920, height: 1080, scale: 1.0, hiDPI: false, save: false, slotName: nil)
            )
            if shutdownRes.ok || shutdownRes.statusCode != 503 || !shutdownRes.message.contains("shutting_down") {
                testFailure = "shuttingDown 拒绝必须返回 HTTP 503 且客户端判定 ok=false，实际 \(shutdownRes)"
                return
            }

            let rAlive = httpRequest(port: boundPort, method: "GET", path: "/v1/status", token: token)
            if rAlive.status != 200 {
                testFailure = "遭遇异常请求后服务进程必须继续存活并正常返回 200，实际 \(rAlive)"
                return
            }
        }

        let deadline = Date().addingTimeInterval(10.0)
        while doneSema.wait(timeout: .now()) != .success {
            precondition(Date() < deadline, "localhost HTTP 测试超时")
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        server.stop()

        if let testFailure {
            preconditionFailure(testFailure)
        }
        precondition(fitCallCount == 2 && lastFitWidth == 1920 && lastFitHeight == 1080 && !lastFitHiDPI && lastFitSlot == nil)

        // 3. 回归测试：原子 0600 落盘 + 不可写路径 resetToken 失败时不覆盖内存旧 Token
        let blockedDir = tempDir.appendingPathComponent("readonly-parent")
        try! FileManager.default.createDirectory(at: blockedDir, withIntermediateDirectories: true)
        let lockedTokenURL = blockedDir.appendingPathComponent("window-sync-token")
        let lockedServer = WindowSyncServer(tokenURL: lockedTokenURL)
        let origToken = lockedServer.token
        precondition(origToken.count == 64)
        // 把父目录设为 0500 禁止写入临时文件（测完还原权限以便 defer 清理）
        try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: blockedDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: blockedDir.path) }
        let resetResult = lockedServer.resetToken()
        precondition(resetResult == nil, "父目录只读时 resetToken 必须返回 nil")
        precondition(lockedServer.token == origToken, "落盘失败时绝不能覆盖内存中的旧有效 Token")

        // 4. 回归测试：主线程慢处理 + 短超时并发竞态（绝不数据竞争或双发响应，超时后返回 408 且后续请求仍正常）
        let raceTokenURL = tempDir.appendingPathComponent("race-token")
        let slowServer = WindowSyncServer(tokenURL: raceTokenURL, readTimeoutSeconds: 0.25)
        let slowToken = slowServer.token
        var slowMode = true
        slowServer.statusProvider = {
            if slowMode {
                Thread.sleep(forTimeInterval: 0.45)
            }
            return WindowSyncStatusPayload(
                version: "1.5.0",
                hostMode: HostDisplayFormFactor.headless.rawValue,
                hostModeLabel: "无头 Mac",
                connected: false,
                controllerName: nil,
                activeDisplay: nil,
                savedSlots: [:]
            )
        }
        var slowPort: UInt16 = 0
        let slowReady = DispatchSemaphore(value: 0)
        slowServer.start(port: 0, bindAll: false) { p in
            slowPort = p ?? 0
            slowReady.signal()
        }
        precondition(slowReady.wait(timeout: .now() + 5.0) == .success && slowPort > 0)

        let raceDone = DispatchSemaphore(value: 0)
        var raceError: String?
        DispatchQueue.global(qos: .userInitiated).async {
            defer { raceDone.signal() }
            let rTimeout = httpRequest(port: slowPort, method: "GET", path: "/v1/status", token: slowToken)
            if rTimeout.status != 408 {
                raceError = "慢主线程超过读超时应干净返回 408，实际 \(rTimeout)"
                return
            }
            // 等慢主线程闭包真正返回（验证迟到的 reply 不会二次 send 或崩溃）
            Thread.sleep(forTimeInterval: 0.35)
            slowMode = false
            let rHealthy = httpRequest(port: slowPort, method: "GET", path: "/v1/status", token: slowToken)
            if rHealthy.status != 200 {
                raceError = "超时事件后服务应仍可正常处理后续请求，实际 \(rHealthy)"
                return
            }
        }
        let raceDeadline = Date().addingTimeInterval(10.0)
        while raceDone.wait(timeout: .now()) != .success {
            precondition(Date() < raceDeadline, "慢主线程超时测试超时")
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        slowServer.stop()
        if let raceError { preconditionFailure(raceError) }

        // 5. 请求大小超 16KB、Content-Length 整数溢出与重复 Content-Length 请求头拦截测试
        let oversized = Data(repeating: 0x41, count: WindowSyncHTTP.maxRequestBytes + 1)
        precondition(WindowSyncHTTP.parseRequest(from: oversized) == .payloadTooLarge)
        let overflowReq = Data("POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(Int.max)\r\n\r\n".utf8)
        precondition(WindowSyncHTTP.parseRequest(from: overflowReq) == .payloadTooLarge, "Content-Length=Int.max 必须返回 .payloadTooLarge 而非溢出崩溃")
        let nearOverflowReq = Data("POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(Int.max - 10)\r\n\r\n".utf8)
        precondition(WindowSyncHTTP.parseRequest(from: nearOverflowReq) == .payloadTooLarge, "接近 Int.max 的 Content-Length 必须返回 .payloadTooLarge")
        let dupCLDiff = Data("POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 5\r\ncontent-length: 10\r\n\r\n12345".utf8)
        precondition(WindowSyncHTTP.parseRequest(from: dupCLDiff) == .badRequest("duplicate_content_length"), "重复 Content-Length（不同值/大小写混合）必须返回 badRequest")
        let dupCLSame = Data("POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n".utf8)
        precondition(WindowSyncHTTP.parseRequest(from: dupCLSame) == .badRequest("duplicate_content_length"), "重复 Content-Length（相同值）必须返回 badRequest")

        // 6. macOS WindowSyncClient 纯逻辑测试（参数解析、UURemote 窗口筛选、标题栏扣除与全屏豁免）
        let parsedArgs = WindowSyncClient.parseArgs([
            "UUDisplay", "--sync-window-to", "http://127.0.0.1:18421",
            "--token-env", "MY_TOKEN", "--device", "MacBook Pro", "--slot", "半屏",
            "--inset-top", "36", "--save", "--watch"
        ])
        precondition(parsedArgs?.targetURL == "http://127.0.0.1:18421")
        precondition(parsedArgs?.tokenEnv == "MY_TOKEN" && parsedArgs?.device == "MacBook Pro" && parsedArgs?.slotName == "半屏")
        precondition(parsedArgs?.insetTopPx == 36 && parsedArgs?.save == true && parsedArgs?.watch == true)

        let picked = WindowSyncClient.selectUURemoteWindow(from: [
            WindowCandidate(ownerName: "UURemoteServer", title: "", layer: 0, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
            WindowCandidate(ownerName: "UURemote", title: "Small", layer: 0, bounds: CGRect(x: 0, y: 0, width: 400, height: 300)),
            WindowCandidate(ownerName: "UURemote", title: "Main Remote", layer: 0, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)),
        ])
        precondition(picked?.title == "Main Remote", "应忽略 UURemoteServer 并挑选最大 UURemote 窗口")

        // 窗口模式扣除 28pt 标题栏（@2x = 56px）+ insetTop 20px
        let pxWin = WindowSyncClient.computeTargetPixels(
            windowBounds: CGRect(x: 100, y: 100, width: 1000, height: 700),
            screenBounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            scale: 2.0,
            titleBarPoints: 28,
            insetTopPx: 20,
            insetBottomPx: 0
        )
        precondition(pxWin?.width == 2000 && pxWin?.height == (1400 - 56 - 20) && pxWin?.hiDPI == true)

        // 全屏模式不扣除标题栏
        let pxFull = WindowSyncClient.computeTargetPixels(
            windowBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            screenBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scale: 2.0,
            titleBarPoints: 28,
            insetTopPx: 0,
            insetBottomPx: 0
        )
        precondition(pxFull?.width == 2880 && pxFull?.height == 1800 && pxFull?.hiDPI == true)

        // 7. 回归测试：WindowSyncClient.sendFit 超时返回时取消在途 task 并锁保护 result，绝不挂死或数据竞争
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        precondition(listenFD >= 0)
        defer { _ = Darwin.close(listenFD) }
        var reuse: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bindRC == 0 && Darwin.listen(listenFD, 4) == 0)
        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(listenFD, sa, &actualLen)
            }
        }
        precondition(nameRC == 0)
        let silentPort = UInt16(bigEndian: actualAddr.sin_port)

        let peerClosedSema = DispatchSemaphore(value: 0)
        var peerSawClose = false
        DispatchQueue.global(qos: .utility).async {
            defer { peerClosedSema.signal() }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { _ = Darwin.close(clientFD) }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 1024)
            // 先读走请求，再阻塞等待客户端 task.cancel() 关闭连接产生 EOF / RST
            while true {
                let n = Darwin.recv(clientFD, &buf, buf.count, 0)
                if n == 0 {
                    peerSawClose = true
                    break
                } else if n < 0 {
                    if errno == EINTR { continue }
                    if errno == ECONNRESET { peerSawClose = true }
                    break
                }
            }
        }

        let startAt = Date()
        let timeoutRes = WindowSyncClient.sendFit(
            url: URL(string: "http://127.0.0.1:\(silentPort)/v1/fit-window")!,
            token: token,
            payload: FitWindowRequest(device: "TimeoutPC", width: 1920, height: 1080, scale: 1.0, hiDPI: false, save: false, slotName: nil),
            requestTimeout: 5.0,
            waitTimeout: 0.25
        )
        let elapsed = Date().timeIntervalSince(startAt)
        precondition(!timeoutRes.ok && timeoutRes.statusCode == 0, "超时必须返回失败，实际 \(timeoutRes)")
        precondition(elapsed < 1.5, "sendFit 应在 waitTimeout 附近返回而非等待 requestTimeout，实际 \(elapsed)s")
        precondition(peerClosedSema.wait(timeout: .now() + 2.5) == .success && peerSawClose,
                     "sendFit 超时返回时必须调用 task.cancel() 关闭在途连接")

        // 8. 客户端响应体防御测试：HTTP 200 返回精简 {"ok":false,"error":"slot_limit_reached"} 时必须判定失败并透传错误码
        let okFalseFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        precondition(okFalseFD >= 0)
        defer { _ = Darwin.close(okFalseFD) }
        var okFalseReuse: Int32 = 1
        _ = setsockopt(okFalseFD, SOL_SOCKET, SO_REUSEADDR, &okFalseReuse, socklen_t(MemoryLayout<Int32>.size))
        var okFalseAddr = sockaddr_in()
        okFalseAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        okFalseAddr.sin_family = sa_family_t(AF_INET)
        okFalseAddr.sin_port = 0
        okFalseAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let okFalseBindRC = withUnsafePointer(to: &okFalseAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(okFalseFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(okFalseBindRC == 0 && Darwin.listen(okFalseFD, 4) == 0)
        var okFalseBound = sockaddr_in()
        var okFalseLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &okFalseBound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(okFalseFD, sa, &okFalseLen)
            }
        }
        let okFalsePort = UInt16(bigEndian: okFalseBound.sin_port)
        DispatchQueue.global(qos: .utility).async {
            let cfd = Darwin.accept(okFalseFD, nil, nil)
            guard cfd >= 0 else { return }
            defer { _ = Darwin.close(cfd) }
            var buf = [UInt8](repeating: 0, count: 2048)
            _ = Darwin.recv(cfd, &buf, buf.count, 0)
            let json = #"{"ok":false,"error":"slot_limit_reached"}"#
            let raw = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
            let data = Data(raw.utf8)
            data.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    _ = Darwin.send(cfd, base, data.count, 0)
                }
            }
        }
        let okFalseRes = WindowSyncClient.sendFit(
            url: URL(string: "http://127.0.0.1:\(okFalsePort)/v1/fit-window")!,
            token: token,
            payload: FitWindowRequest(device: "LegacyPC", width: 1920, height: 1080, scale: 1.0, hiDPI: false, save: true, slotName: "半屏")
        )
        precondition(!okFalseRes.ok && okFalseRes.statusCode == 200 && okFalseRes.message.contains("slot_limit_reached"),
                     "HTTP 200 返回精简 ok=false 载荷时 WindowSyncClient 必须判定失败并透传 error，实际 \(okFalseRes)")

        // 9. HTTP 解析加固回归：query-only target (?/v1/status)、Transfer-Encoding 拒绝、+10/无冒号头拒绝、非零 startIndex Data 切片、Expect 100-continue
        let queryOnlyRaw = Data("GET ?/v1/status HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
        if case .complete(let parsedQ) = WindowSyncHTTP.parseRequest(from: queryOnlyRaw) {
            precondition(parsedQ.path.isEmpty, "GET ?/v1/status 的 path 必须为空串而绝不能绕过路由到 /v1/status，实际 \(parsedQ.path)")
        } else {
            preconditionFailure("query-only target 应解析为空 path 后由路由返回 404")
        }
        let teRaw = Data("POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8)
        precondition(WindowSyncHTTP.parseRequest(from: teRaw) == .badRequest("unsupported_transfer_encoding"),
                     "Transfer-Encoding 请求必须明确拒绝返回 400")
        let plusCLRaw = Data("POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: +2\r\n\r\n{}".utf8)
        precondition(WindowSyncHTTP.parseRequest(from: plusCLRaw) == .badRequest("invalid_content_length"),
                     "带正号的 Content-Length (+2) 必须被严格数字校验拒绝")
        let badHeaderRaw = Data("GET /v1/status HTTP/1.1\r\nBrokenHeaderWithoutColon\r\n\r\n".utf8)
        precondition(WindowSyncHTTP.parseRequest(from: badHeaderRaw) == .badRequest("malformed_header"),
                     "缺少冒号的非法请求头必须返回 400")
        // 非零 startIndex 切片回归测试
        let padded = Data("PREFIX__POST /v1/fit-window HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}".utf8)
        let nonZeroSlice = padded.dropFirst(8)
        precondition(nonZeroSlice.startIndex == 8)
        if case .complete(let slicedReq) = WindowSyncHTTP.parseRequest(from: nonZeroSlice) {
            precondition(slicedReq.path == "/v1/fit-window" && String(data: slicedReq.body, encoding: .utf8) == "{}")
        } else {
            preconditionFailure("非零 startIndex 的 Data 切片应正确解析")
        }

        // 10. 真实 localhost 端到端测试：Expect: 100-continue、maxConcurrentConnections 503 与 408 超时不执行 fitWindowHandler 副作用
        let edgeTokenURL = tempDir.appendingPathComponent("edge-token")
        let edgeServer = WindowSyncServer(tokenURL: edgeTokenURL, readTimeoutSeconds: 0.20, maxConcurrentConnections: 1)
        let edgeToken = edgeServer.token
        var timedOutFitExecuted = false
        edgeServer.fitWindowHandler = { req, w, h, hiDPI in
            if req.device == "MustNotExecuteAfter408" {
                timedOutFitExecuted = true
            }
            return FitWindowResponse(ok: true, device: req.device, width: w, height: h, logicalWidth: hiDPI ? w / 2 : w, logicalHeight: hiDPI ? h / 2 : h, hiDPI: hiDPI, saved: false, slotName: nil)
        }
        var edgePort: UInt16?
        let edgeReady = DispatchSemaphore(value: 0)
        edgeServer.start(port: 0, bindAll: false) { p in
            edgePort = p
            edgeReady.signal()
        }
        precondition(edgeReady.wait(timeout: .now() + 5.0) == .success && edgePort != nil)
        defer { edgeServer.stop() }
        let ePort = edgePort!

        // 10a. Expect: 100-continue：先仅发头，收到 100 Continue 后再发体，完整返回 200 OK（客户端放后台线程避免阻塞主线程 handler）
        do {
            let done100 = DispatchSemaphore(value: 0)
            var firstReply = ""
            var finalReply = ""
            DispatchQueue.global(qos: .userInitiated).async {
                defer { done100.signal() }
                let sfd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                precondition(sfd >= 0)
                defer { _ = Darwin.close(sfd) }
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = ePort.bigEndian
                addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
                let connRC = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(sfd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                precondition(connRC == 0)
                let body = #"{"device":"Win11","width":1920,"height":1080,"hiDPI":false}"#
                let hdr = "POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1:\(ePort)\r\nAuthorization: Bearer \(edgeToken)\r\nExpect: 100-continue\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
                Data(hdr.utf8).withUnsafeBytes { _ = Darwin.send(sfd, $0.baseAddress!, $0.count, 0) }
                var buf = [UInt8](repeating: 0, count: 1024)
                let n1 = Darwin.recv(sfd, &buf, buf.count, 0)
                firstReply = n1 > 0 ? String(decoding: buf[0..<n1], as: UTF8.self) : ""
                Data(body.utf8).withUnsafeBytes { _ = Darwin.send(sfd, $0.baseAddress!, $0.count, 0) }
                var finalData = Data()
                while true {
                    let n2 = Darwin.recv(sfd, &buf, buf.count, 0)
                    if n2 > 0 { finalData.append(buf, count: n2) }
                    else if n2 < 0 && errno == EINTR { continue }
                    else { break }
                }
                finalReply = String(data: finalData, encoding: .utf8) ?? ""
            }
            let d100 = Date().addingTimeInterval(3.0)
            while done100.wait(timeout: .now()) != .success && Date() < d100 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(firstReply.contains("100 Continue"), "Expect: 100-continue 应立即收到 100 Continue，实际 \(firstReply)")
            precondition(finalReply.contains("200 OK") && finalReply.contains("\"ok\":true"),
                         "100 Continue 后发送请求体应返回 200 OK，实际 \(finalReply)")
        }

        // 10b. maxConcurrentConnections=1 时第 2 个并发连接返回 503 too_many_connections，释放后第 3 个连接恢复正常
        do {
            let holdFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            precondition(holdFD >= 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = ePort.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let rc1 = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(holdFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            precondition(rc1 == 0)
            // 发半截请求占住唯一连接槽
            Data("GET /v1/st".utf8).withUnsafeBytes { _ = Darwin.send(holdFD, $0.baseAddress!, $0.count, 0) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            var resp503 = ""
            let done503 = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                resp503 = rawTCPExchange(port: ePort, requestText: "GET /v1/status HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(edgeToken)\r\n\r\n")
                done503.signal()
            }
            let d503 = Date().addingTimeInterval(2.0)
            while done503.wait(timeout: .now()) != .success && Date() < d503 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(resp503.contains("HTTP/1.1 503") && resp503.contains("too_many_connections"),
                         "超并发上限应返回 503 too_many_connections，实际 \(resp503)")
            _ = Darwin.close(holdFD)
            RunLoop.main.run(until: Date().addingTimeInterval(0.28))

            // 槽位释放后应恢复正常服务
            var respAfter = ""
            let doneAfter = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                respAfter = rawTCPExchange(port: ePort, requestText: "GET ?/v1/status HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(edgeToken)\r\n\r\n")
                doneAfter.signal()
            }
            let dAfter = Date().addingTimeInterval(2.0)
            while doneAfter.wait(timeout: .now()) != .success && Date() < dAfter {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(respAfter.contains("HTTP/1.1 404"), "槽位释放后应恢复响应，且 GET ?/v1/status 返回 404，实际 \(respAfter)")
        }

        // 10c. 主线程短暂阻塞超过 readTimeoutSeconds 触发 408 后，排队的 fitWindowHandler 绝不执行副作用！
        do {
            let body = #"{"device":"MustNotExecuteAfter408","width":1920,"height":1080,"hiDPI":false}"#
            let rawReq = "POST /v1/fit-window HTTP/1.1\r\nHost: 127.0.0.1:\(ePort)\r\nAuthorization: Bearer \(edgeToken)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            var gotResp = ""
            let done408 = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                gotResp = rawTCPExchange(port: ePort, requestText: rawReq)
                done408.signal()
            }
            // 在主线程模拟短暂模态阻塞（0.32s > 0.20s 超时），触发服务端发送 408 并取消 RequestGate
            Thread.sleep(forTimeInterval: 0.32)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            precondition(done408.wait(timeout: .now() + 2.0) == .success)
            precondition(gotResp.contains("HTTP/1.1 408"), "超时应返回 408，实际 \(gotResp)")
            precondition(!timedOutFitExecuted, "已返回 408 超时的 /v1/fit-window 绝不能继续在主线程执行写盘/改屏副作用")
        }

        // 11. WindowSyncClient 边界加固：--titlebar-pt inf 不崩溃、endpointURL 规范化尾部多斜杠与非法协议拒绝
        let infOpts = WindowSyncClient.parseArgs(["UUDisplay", "--sync-window-to", "http://127.0.0.1:18421", "--titlebar-pt", "inf"])
        precondition(infOpts != nil && infOpts!.titleBarPoints.isFinite && infOpts!.titleBarPoints == 28,
                     "--titlebar-pt inf 不得被接受为无穷大导致后续 Int() 崩溃")
        precondition(WindowSyncClient.computeTargetPixels(windowBounds: CGRect(x: 0, y: 0, width: 1200, height: 800), screenBounds: nil, scale: .infinity, titleBarPoints: 28, insetTopPx: 0, insetBottomPx: 0) == nil)
        precondition(WindowSyncClient.endpointURL(base: "http://100.64.0.1:18421/v1/fit-window///")?.absoluteString == "http://100.64.0.1:18421/v1/fit-window")
        precondition(WindowSyncClient.endpointURL(base: "ftp://100.64.0.1:18421") == nil)

        // 12. 显式状态机转换表校验（WindowSyncServer.ServerState / ConnectionPhase & WindowSyncClient.SendFitState）
        precondition(WindowSyncServer.ServerState.canTransition(from: .stopped, to: .starting))
        precondition(!WindowSyncServer.ServerState.canTransition(from: .stopped, to: .running))
        precondition(!WindowSyncServer.ServerState.canTransition(from: .stopped, to: .waiting))
        precondition(!WindowSyncServer.ServerState.canTransition(from: .failed, to: .running))
        precondition(WindowSyncServer.ServerState.canTransition(from: .starting, to: .running))
        precondition(WindowSyncServer.ServerState.canTransition(from: .waiting, to: .running))
        precondition(WindowSyncServer.ServerState.canTransition(from: .running, to: .stopped))

        precondition(WindowSyncServer.ConnectionPhase.canTransition(from: .reading, to: .routing))
        precondition(WindowSyncServer.ConnectionPhase.canTransition(from: .routing, to: .responding))
        precondition(WindowSyncServer.ConnectionPhase.canTransition(from: .responding, to: .closed))
        precondition(!WindowSyncServer.ConnectionPhase.canTransition(from: .closed, to: .reading))
        precondition(!WindowSyncServer.ConnectionPhase.canTransition(from: .responding, to: .routing))

        precondition(WindowSyncClient.SendFitState.canTransition(from: .pending, to: .completed))
        precondition(WindowSyncClient.SendFitState.canTransition(from: .pending, to: .timedOut))
        precondition(!WindowSyncClient.SendFitState.canTransition(from: .completed, to: .timedOut))
        precondition(!WindowSyncClient.SendFitState.canTransition(from: .timedOut, to: .completed))
        let fitState = WindowSyncClient.SendFitState()
        fitState.complete(with: (true, 200, "ok"))
        let raced = fitState.markTimedOut()
        precondition(fitState.phaseKind == .completed && raced.ok && raced.statusCode == 200,
                     "已 completed 的 SendFitState 遇并发超时必须保持 first-wins 终态")
        let timedOutState = WindowSyncClient.SendFitState()
        let firstTimeout = timedOutState.markTimedOut()
        timedOutState.complete(with: (true, 200, "late"))
        precondition(timedOutState.phaseKind == .timedOut && !firstTimeout.ok && !timedOutState.readResult().ok,
                     "已 timedOut 的 SendFitState 绝不能被迟到 complete 覆写")

        // 13. P0-5 回归：/v1/fit-window logicalMode 逻辑 2x 换算、夹紧与旧物理模式向后兼容
        do {
            // 13a. 纯函数 normalizeFitRequest：1080p@100% 逻辑 1920×1080 + hiDPI=true → 物理 3840×2160
            let req1080 = FitWindowRequest(device: "home win11", width: 1920, height: 1080, scale: 1.0, hiDPI: true, save: true, slotName: nil, logicalMode: true)
            if case .success(let norm) = WindowSyncHTTP.normalizeFitRequest(req1080) {
                precondition(norm.width == 3840 && norm.height == 2160 && norm.hiDPI == true, "logicalMode 1920×1080 2x 应转为 3840×2160，实际 \(norm)")
            } else {
                preconditionFailure("1080p logicalMode 2x 必须校验通过")
            }

            // 13b. 1080p@150% Windows DPI（逻辑 1280×720）+ hiDPI=true → 物理 2560×1440（绝非错误 960×540）
            let req150 = FitWindowRequest(device: "home win11", width: 1280, height: 720, scale: 1.5, hiDPI: true, save: false, slotName: nil, logicalMode: true)
            if case .success(let norm) = WindowSyncHTTP.normalizeFitRequest(req150) {
                precondition(norm.width == 2560 && norm.height == 1440 && norm.hiDPI == true, "150% DPI 逻辑 1280×720 应转为 2560×1440，实际 \(norm)")
            } else {
                preconditionFailure("1280×720 logicalMode 2x 必须校验通过")
            }

            // 13c. 逻辑模式超大值安全夹紧至 16384 偶数上限
            let reqClamp = FitWindowRequest(device: "home win11", width: 9000, height: 5000, scale: 1.0, hiDPI: true, save: false, slotName: nil, logicalMode: true)
            if case .success(let norm) = WindowSyncHTTP.normalizeFitRequest(reqClamp) {
                precondition(norm.width == 16384 && norm.height == 10000 && norm.hiDPI == true, "logicalMode 超上限必须安全夹紧至 16384×10000，实际 \(norm)")
            } else {
                preconditionFailure("9000×5000 logicalMode 应安全夹紧而非失败")
            }

            // 13d. 逻辑模式非法下界 (<160) 拒绝；logicalMode=true & hiDPI=false 保持 1x
            let reqTooSmall = FitWindowRequest(device: "home win11", width: 150, height: 100, scale: 1.0, hiDPI: true, save: false, slotName: nil, logicalMode: true)
            if case .failure(let err) = WindowSyncHTTP.normalizeFitRequest(reqTooSmall) {
                precondition(err.code == WindowFitErrorCode.invalidSize.rawValue)
            } else {
                preconditionFailure("logicalMode < 160 必须被拒绝")
            }

            let req1x = FitWindowRequest(device: "home win11", width: 1920, height: 1080, scale: 1.0, hiDPI: false, save: false, slotName: nil, logicalMode: true)
            if case .success(let norm) = WindowSyncHTTP.normalizeFitRequest(req1x) {
                precondition(norm.width == 1920 && norm.height == 1080 && norm.hiDPI == false)
            } else {
                preconditionFailure("logicalMode 1x 必须校验通过")
            }

            // 13e. 旧客户端不传 logicalMode（nil）完全保留原有物理语义：1920×1080 hiDPI=true → 1920×1080
            let reqLegacy = FitWindowRequest(device: "OldClient", width: 1920, height: 1080, scale: 2.0, hiDPI: true, save: false, slotName: nil)
            if case .success(let norm) = WindowSyncHTTP.normalizeFitRequest(reqLegacy) {
                precondition(norm.width == 1920 && norm.height == 1080 && norm.hiDPI == true)
            } else {
                preconditionFailure("旧物理模式请求必须向后兼容")
            }

            // 13f. 真实 localhost HTTP POST /v1/fit-window 端到端验证 logicalMode=true
            let logicBody = Data(#"{"device":"home win11","width":1920,"height":1080,"scale":1.0,"hiDPI":true,"logicalMode":true,"save":true}"#.utf8)
            var logicResp = (status: 0, bodyText: "")
            let logicDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                logicResp = httpRequest(port: ePort, method: "POST", path: "/v1/fit-window", token: edgeToken, body: logicBody)
                logicDone.signal()
            }
            let dLogic = Date().addingTimeInterval(3.0)
            while logicDone.wait(timeout: .now()) != .success && Date() < dLogic {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(logicResp.status == 200, "logicalMode HTTP 请求应返回 200，实际 \(logicResp)")
            let parsedLogic = try! JSONDecoder().decode(FitWindowResponse.self, from: Data(logicResp.bodyText.utf8))
            precondition(parsedLogic.ok && parsedLogic.width == 3840 && parsedLogic.height == 2160 && parsedLogic.logicalWidth == 1920 && parsedLogic.logicalHeight == 1080 && parsedLogic.hiDPI == true,
                         "HTTP /v1/fit-window logicalMode=true 返回不符：\(parsedLogic)")
            // P1-7 顺带校验成功处理 /v1/fit-window 后，edgeServer 已记录最近同步事件
            precondition(edgeServer.lastSyncEvent?.deviceName == "home win11" && edgeServer.lastSyncEvent?.width == 3840 && edgeServer.lastSyncEvent?.height == 2160 && edgeServer.lastSyncEvent?.hiDPI == true,
                         "WindowSyncServer 成功处理 /v1/fit-window 后应记录 lastSyncEvent，实际 \(String(describing: edgeServer.lastSyncEvent))")
        }

        // 14. P1-7 回归：局域网 / Tailscale IPv4 分类、优先级排序与只读 getifaddrs 探测
        do {
            precondition(NetworkAddressDetector.classifyIPv4("127.0.0.1") == nil)
            precondition(NetworkAddressDetector.classifyIPv4("169.254.10.20") == nil)
            precondition(NetworkAddressDetector.classifyIPv4("0.0.0.0") == nil)
            precondition(NetworkAddressDetector.classifyIPv4("224.0.0.251") == nil)
            precondition(NetworkAddressDetector.classifyIPv4("255.255.255.255") == nil)
            precondition(NetworkAddressDetector.classifyIPv4("not-an-ip") == nil)
            precondition(NetworkAddressDetector.classifyIPv4("192.168.1.300") == nil)

            precondition(NetworkAddressDetector.classifyIPv4("100.64.0.1") == .tailscale)
            precondition(NetworkAddressDetector.classifyIPv4("100.100.50.8") == .tailscale)
            precondition(NetworkAddressDetector.classifyIPv4("100.127.255.254") == .tailscale)
            precondition(NetworkAddressDetector.classifyIPv4("100.63.255.254") == .lan)
            precondition(NetworkAddressDetector.classifyIPv4("100.128.0.1") == .lan)
            precondition(NetworkAddressDetector.classifyIPv4("192.168.1.88") == .lan)
            precondition(NetworkAddressDetector.classifyIPv4("10.0.0.12") == .lan)
            precondition(NetworkAddressDetector.classifyIPv4("172.16.8.9") == .lan)

            let ranked = NetworkAddressDetector.rankAndDeduplicate([
                ("bridge0", "192.168.64.1"),
                ("utun4", "100.88.12.34"),
                ("en1", "192.168.1.99"),
                ("en0", "192.168.1.88"),
                ("en0", "192.168.1.88"), // 重复 IP 去重
                ("lo0", "127.0.0.1"),
                ("en2", "169.254.9.9"),
            ])
            precondition(ranked.map(\.ip) == ["192.168.1.88", "192.168.1.99", "100.88.12.34", "192.168.64.1"],
                         "IPv4 排序必须优先 en0 → en1 → Tailscale → 其他接口并去重过滤，实际 \(ranked)")
            precondition(ranked[0].kind == .lan && ranked[2].kind == .tailscale)
            precondition(ranked[2].displayLabel == "Tailscale · 100.88.12.34 (utun4)")

            // 只读探测本机真实活跃 IPv4 接口不崩溃且不含回环/链路本地地址
            let liveIPs = NetworkAddressDetector.detectHostIPv4Addresses()
            for addr in liveIPs {
                precondition(NetworkAddressDetector.classifyIPv4(addr.ip) != nil, "探测结果不应包含回环或链路本地地址：\(addr)")
            }
        }

        print("PASS: WindowSyncServer real localhost HTTP (401/400/200/404/408-no-side-effect/409/413-overflow/500/503-limit/100-continue/dup-CL/TE, atomic 0600 token, 16KB limit, input normalization, P0 logicalMode 2x scaling/clamping, P1 IPv4 LAN/Tailscale detector & lastSyncEvent) & WindowSyncClient timeout-cancel/minimal-ok-false/URL/inf guards & explicit state transition tables")
    }
}
