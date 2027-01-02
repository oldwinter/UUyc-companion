// 线程安全日志：同时输出到 stdout 和 ~/Library/Logs/UUDisplay.log，支持 1MB 跨进程安全轮转、POSIX O_APPEND 原子追加与连续重复行折叠
import Darwin
import Foundation

enum Log {
    private static let defaultFileURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/UUDisplay.log")
    private static let defaultBackupURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/UUDisplay.log.1")
    private static let defaultMaxBytes: UInt64 = 1_048_576  // 1 MB

    private static let queue = DispatchQueue(label: "uudisplay.log")
    private static var _writeToFile = true
    private static var _writeToStdout = true
    private static var _fileURL: URL = defaultFileURL
    private static var _backupURL: URL = defaultBackupURL
    private static var _maxBytes: UInt64 = defaultMaxBytes

    static var writeToFile: Bool {
        get { queue.sync { _writeToFile } }
        set { queue.sync { _writeToFile = newValue } }
    }

    static var writeToStdout: Bool {
        get { queue.sync { _writeToStdout } }
        set { queue.sync { _writeToStdout = newValue } }
    }

    static var fileURL: URL {
        get { queue.sync { _fileURL } }
        set { queue.sync { _fileURL = newValue } }
    }

    static var backupURL: URL {
        get { queue.sync { _backupURL } }
        set { queue.sync { _backupURL = newValue } }
    }

    static var maxBytes: UInt64 {
        get { queue.sync { _maxBytes } }
        set { queue.sync { _maxBytes = max(64, newValue) } }
    }

    static func resetConfigurationForTesting() {
        queue.sync {
            _writeToFile = true
            _writeToStdout = true
            _fileURL = defaultFileURL
            _backupURL = defaultBackupURL
            _maxBytes = defaultMaxBytes
            lastMessage = nil
            repeatCount = 0
        }
    }

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static var lastMessage: String?
    private static var repeatCount = 0

    static func info(_ msg: String) {
        queue.sync {
            if msg == lastMessage {
                repeatCount += 1
                if repeatCount <= 2 {
                    emit(msg)
                }
                return
            }
            if repeatCount > 2 {
                emit("↳ 上一条日志重复省略 \(repeatCount - 2) 次")
            }
            lastMessage = msg
            repeatCount = 1
            emit(msg)
        }
    }

    static func flushRepeatSummary() {
        queue.sync {
            if repeatCount > 2 {
                emit("↳ 上一条日志重复省略 \(repeatCount - 2) 次")
            }
            lastMessage = nil
            repeatCount = 0
        }
    }

    private static func emit(_ msg: String) {
        let line = "[\(fmt.string(from: Date()))] \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        if _writeToStdout {
            // 使用非抛出 POSIX write 写 stdout，彻底避免关闭管道/无效 fd 时 ObjC FileHandle.write 触发未捕获 NSException
            writeAll(fd: STDOUT_FILENO, data: data)
        }
        guard _writeToFile else { return }
        rotateIfNeeded()
        appendData(data)
    }

    @discardableResult
    static func writeAll(fd: Int32, data: Data) -> Bool {
        var writeOK = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                writeOK = raw.isEmpty
                return
            }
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
        return writeOK
    }

    private static func appendData(_ data: Data) {
        let targetURL = _fileURL
        let flags = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let mode = mode_t(0o644)
        var fd = Darwin.open(targetURL.path, flags, mode)
        if fd < 0 {
            try? FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            fd = Darwin.open(targetURL.path, flags, mode)
        }
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        writeAll(fd: fd, data: data)
    }

    private static func rotateIfNeeded() {
        let targetURL = _fileURL
        let targetBackupURL = _backupURL
        let limit = _maxBytes
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
              let size = attrs[.size] as? UInt64,
              size >= limit else { return }

        // 使用跨进程 O_EXLOCK 排他锁 + 原子 rename 防止主程序与看门狗并发轮转时覆盖掉刚轮转的 .1 日志
        let lockURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".\(targetURL.lastPathComponent).lock")
        let lockFD = Darwin.open(lockURL.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK, mode_t(0o644))
        defer {
            if lockFD >= 0 {
                Darwin.close(lockFD)
            }
        }
        guard let lockedAttrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
              let lockedSize = lockedAttrs[.size] as? UInt64,
              lockedSize >= limit else { return }
        _ = Darwin.rename(targetURL.path, targetBackupURL.path)
    }
}
