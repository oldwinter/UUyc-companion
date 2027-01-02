// 内建屏隐私暗屏控制：远程虚拟屏激活期间通过 DisplayServices / CoreDisplay / IOKit 将内建屏背光调至 0，
// 原始亮度持久化到 dimmed-builtin.json；远程结束、手动恢复、退出或看门狗兜底时无损还原，不卸载 Display ID。
// 健壮性保障：
//   - 拒绝在屏幕休眠（CGDisplayIsAsleep != 0）或当前读数 <= 0.02 时将 0 存作原亮度
//   - 仅在记录实际变化时才写盘，合盖离线期间不反复重写 dimmed-builtin.json
import CoreGraphics
import Foundation
import IOKit

struct DimmedBuiltInRecord: Codable, Equatable, Hashable {
    var displayID: CGDirectDisplayID
    var originalBrightness: Float
    var dimmedAt: Date
}

enum BuiltInBrightnessController {
    static let markerURL = ConfigStore.dir.appendingPathComponent("dimmed-builtin.json")
    /// 低于该阈值的亮度读数视为异常或本已暗屏，拒绝记录为「原亮度」以免恢复后仍黑屏
    static let minimumValidOriginalBrightness: Float = 0.02

    struct Backend {
        let canControl: (CGDirectDisplayID) -> Bool
        let isAsleep: (CGDirectDisplayID) -> Bool
        let getBrightness: (CGDirectDisplayID) -> Float?
        let setBrightness: (CGDirectDisplayID, Float) -> Bool

        init(
            canControl: @escaping (CGDirectDisplayID) -> Bool,
            isAsleep: @escaping (CGDirectDisplayID) -> Bool = { _ in false },
            getBrightness: @escaping (CGDirectDisplayID) -> Float?,
            setBrightness: @escaping (CGDirectDisplayID, Float) -> Bool
        ) {
            self.canControl = canControl
            self.isAsleep = isAsleep
            self.getBrightness = getBrightness
            self.setBrightness = setBrightness
        }
    }

    // MARK: - 动态加载系统亮度接口（DisplayServices 优先，失败回退 CoreDisplay / IOKit）

    private typealias DSGetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSSetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias DSCanFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias CDGetFn = @convention(c) (CGDirectDisplayID) -> Double
    private typealias CDSetFn = @convention(c) (CGDirectDisplayID, Double) -> Void

    private static let dsHandle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
        RTLD_LAZY
    )
    private static let cdHandle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay",
        RTLD_LAZY
    )

    private static let dsGet: DSGetFn? = dsHandle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: DSGetFn.self) }
    private static let dsSet: DSSetFn? = dsHandle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: DSSetFn.self) }
    private static let dsCan: DSCanFn? = dsHandle.flatMap { dlsym($0, "DisplayServicesCanChangeBrightness") }.map { unsafeBitCast($0, to: DSCanFn.self) }
    private static let cdGet: CDGetFn? = (dsHandle.flatMap { dlsym($0, "CoreDisplay_Display_GetUserBrightness") }
        ?? cdHandle.flatMap { dlsym($0, "CoreDisplay_Display_GetUserBrightness") }).map { unsafeBitCast($0, to: CDGetFn.self) }
    private static let cdSet: CDSetFn? = (dsHandle.flatMap { dlsym($0, "CoreDisplay_Display_SetUserBrightness") }
        ?? cdHandle.flatMap { dlsym($0, "CoreDisplay_Display_SetUserBrightness") }).map { unsafeBitCast($0, to: CDSetFn.self) }

    static var isSupportedBySystem: Bool {
        (dsGet != nil && dsSet != nil) || (cdGet != nil && cdSet != nil)
    }

    private static func readLiveBrightness(_ id: CGDirectDisplayID) -> Float? {
        if let dsGet {
            var value: Float = 0
            if dsGet(id, &value) == 0 { return clamp(value) }
        }
        if let cdGet {
            let value = Float(cdGet(id))
            if value.isFinite && value >= 0 { return clamp(value) }
        }
        return ioKitGetBrightness()
    }

    static let liveBackend = Backend(
        canControl: { id in
            guard CGDisplayIsBuiltin(id) != 0, CGDisplayIsOnline(id) != 0 else { return false }
            if let dsCan { return dsCan(id) }
            return isSupportedBySystem
        },
        isAsleep: { id in
            CGDisplayIsAsleep(id) != 0
        },
        getBrightness: { id in
            readLiveBrightness(id)
        },
        setBrightness: { id, level in
            let target = clamp(level)
            if let dsSet, dsSet(id, target) == 0 {
                return true
            }
            if let cdSet {
                cdSet(id, Double(target))
                // CoreDisplay_Display_SetUserBrightness 为 void 返回：必须回读确认亮度确已变化，绝不能在面板休眠/无效调用时盲目返回 true 删除恢复标记
                if let actual = readLiveBrightness(id) {
                    if abs(actual - target) <= 0.1 || (target > minimumValidOriginalBrightness && actual > minimumValidOriginalBrightness && abs(actual - target) <= 0.2) {
                        return true
                    }
                }
            }
            return ioKitSetBrightness(target)
        }
    )

    private static func clamp(_ v: Float) -> Float {
        max(0.0, min(1.0, v))
    }

    private static func ioKitGetBrightness() -> Float? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == kIOReturnSuccess else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            var level: Float = 0
            if IODisplayGetFloatParameter(service, 0, kIODisplayBrightnessKey as CFString, &level) == kIOReturnSuccess {
                return clamp(level)
            }
        }
        return nil
    }

    private static func ioKitSetBrightness(_ level: Float) -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == kIOReturnSuccess else {
            return false
        }
        defer { IOObjectRelease(iterator) }
        var ok = false
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            if IODisplaySetFloatParameter(service, 0, kIODisplayBrightnessKey as CFString, clamp(level)) == kIOReturnSuccess {
                ok = true
            }
        }
        return ok
    }

    // MARK: - 持久化读写

    static var hasPending: Bool {
        !(pendingRecords(from: markerURL)?.isEmpty ?? true)
    }

    static var pending: [DimmedBuiltInRecord]? {
        pendingRecords(from: markerURL)
    }

    private enum StrictMarkerLoadResult {
        case missing
        case loaded([DimmedBuiltInRecord])
        case failed(String)
    }

    private static func loadRecordsStrict(from url: URL) -> StrictMarkerLoadResult {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch where PhysicalDisplays.isNoSuchFileError(error) {
            return .missing
        } catch {
            return .failed("读取 \(url.lastPathComponent) 失败：\(error.localizedDescription)")
        }
        if let list = try? JSONDecoder().decode([DimmedBuiltInRecord].self, from: data) {
            return .loaded(list)
        }
        if let single = try? JSONDecoder().decode(DimmedBuiltInRecord.self, from: data) {
            return .loaded([single])
        }
        return .failed("解析 \(url.lastPathComponent) 失败（文件内容异常）")
    }

    /// 磁盘是否存在任何内建屏暗屏标记（或因 EACCES/解析异常无法确认已清空）
    static func hasAnyMarkerOrReadError(at url: URL) -> Bool {
        switch loadRecordsStrict(from: url) {
        case .missing:
            return false
        case .loaded(let list):
            return !list.isEmpty
        case .failed:
            return true
        }
    }

    static func pendingRecords(from url: URL = markerURL) -> [DimmedBuiltInRecord]? {
        guard case .loaded(let list) = loadRecordsStrict(from: url), !list.isEmpty else {
            return nil
        }
        return list
    }

    @discardableResult
    static func clearMarker(at url: URL = markerURL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch where PhysicalDisplays.isNoSuchFileError(error) {
            return true
        } catch {
            Log.info("❌ 清理 \(url.lastPathComponent) 失败：\(error.localizedDescription)")
            return false
        }
    }

    private static func saveRecords(_ records: [DimmedBuiltInRecord], to url: URL) -> Bool {
        if records.isEmpty {
            do {
                try FileManager.default.removeItem(at: url)
                return true
            } catch where PhysicalDisplays.isNoSuchFileError(error) {
                return true
            } catch {
                Log.info("❌ 清理 dimmed-builtin.json 失败：\(error.localizedDescription)")
                return false
            }
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(records)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Log.info("❌ 写入 dimmed-builtin.json 失败：\(error.localizedDescription)")
            return false
        }
    }

    // MARK: - 暗屏与还原状态机

    /// 将指定内建屏背光调至 0（幂等；拒绝休眠态或读数 <= 0.02 落盘；无变化不重复写盘；标记不可读/损坏时 fail-closed 不覆写）。
    @discardableResult
    static func dim(
        displayIDs: [CGDirectDisplayID],
        markerURL: URL = BuiltInBrightnessController.markerURL,
        backend: Backend = liveBackend,
        now: Date = Date()
    ) -> Bool {
        guard !displayIDs.isEmpty else { return true }
        let priorRecords: [DimmedBuiltInRecord]
        switch loadRecordsStrict(from: markerURL) {
        case .missing:
            priorRecords = []
        case .loaded(let loaded):
            priorRecords = loaded
        case .failed(let detail):
            Log.info("❌ 读取已有 dimmed-builtin.json 失败，拒绝覆盖以防丢失原亮度记录：\(detail)")
            return false
        }
        var records = priorRecords
        var existingByID = Dictionary(uniqueKeysWithValues: records.map { ($0.displayID, $0) })
        var anyDimmed = false
        var allOK = true

        for id in displayIDs {
            guard backend.canControl(id) else {
                allOK = false
                continue
            }
            if backend.isAsleep(id) {
                Log.info("⚠️ 内建屏 #\(id) 处于休眠状态，拒绝记录当前亮度并跳过隐私暗屏")
                allOK = false
                continue
            }
            let alreadyRecorded = existingByID[id] != nil
            if !alreadyRecorded {
                guard let current = backend.getBrightness(id) else {
                    Log.info("⚠️ 读取内建屏 #\(id) 当前亮度失败，跳过隐私暗屏")
                    allOK = false
                    continue
                }
                let clamped = clamp(current)
                guard clamped > minimumValidOriginalBrightness else {
                    Log.info("⚠️ 内建屏 #\(id) 当前亮度读数过低（\(String(format: "%.3f", clamped)) <= \(minimumValidOriginalBrightness)），拒绝将其记为原亮度以防误黑屏")
                    allOK = false
                    continue
                }
                let record = DimmedBuiltInRecord(displayID: id, originalBrightness: clamped, dimmedAt: now)
                records.append(record)
                existingByID[id] = record
                guard saveRecords(records, to: markerURL) else {
                    Log.info("❌ 无法写入 dimmed-builtin.json，放弃调暗内建屏 #\(id)")
                    records.removeAll { $0.displayID == id }
                    existingByID.removeValue(forKey: id)
                    allOK = false
                    continue
                }
            }

            if backend.setBrightness(id, 0.0) {
                anyDimmed = true
            } else {
                Log.info("⚠️ 调暗内建屏 #\(id) 亮度失败")
                if !alreadyRecorded {
                    records.removeAll { $0.displayID == id }
                    existingByID.removeValue(forKey: id)
                    if !saveRecords(records, to: markerURL) {
                        Log.info("❌ 回滚 dimmed-builtin.json 失败，磁盘可能仍残留未调暗的内建屏 #\(id) 记录")
                    }
                }
                allOK = false
            }
        }

        if anyDimmed {
            Log.info("🌙 已将内建屏背光调至 0（隐私暗屏，原亮度已安全落盘）")
        }
        return allOK && anyDimmed
    }

    /// 还原落盘的内建屏亮度；仅当记录内容变化时才写盘（避免合盖/离线期间反复重写文件）。
    @discardableResult
    static func restore(
        reason: String,
        onlineDisplayIDs: Set<CGDirectDisplayID>? = nil,
        markerURL: URL = BuiltInBrightnessController.markerURL,
        backend: Backend = liveBackend
    ) -> Bool {
        let records: [DimmedBuiltInRecord]
        switch loadRecordsStrict(from: markerURL) {
        case .missing:
            return true
        case .failed(let detail):
            Log.info("❌ 无法读取内建屏亮度恢复标记（\(reason)）：\(detail)")
            return false
        case .loaded(let loaded):
            if loaded.isEmpty {
                return saveRecords([], to: markerURL)
            }
            records = loaded
        }
        let online = onlineDisplayIDs ?? Set(PhysicalDisplays.onlineDisplays())
        var remaining: [DimmedBuiltInRecord] = []
        var restoredIDs: [CGDirectDisplayID] = []

        for record in records {
            // 仅当内建屏在线、可控且未处于休眠状态时才执行恢复；面板休眠期间保留 dimmed-builtin.json，避免静默丢标记致醒后黑屏
            guard online.contains(record.displayID),
                  backend.canControl(record.displayID),
                  !backend.isAsleep(record.displayID) else {
                remaining.append(record)
                continue
            }
            let target = clamp(record.originalBrightness)
            if target <= minimumValidOriginalBrightness {
                Log.info("⚠️ 内建屏 #\(record.displayID) 落盘原亮度异常偏低（\(String(format: "%.3f", target))），按记录还原并提示检查亮度键")
            }
            if backend.setBrightness(record.displayID, target) {
                restoredIDs.append(record.displayID)
            } else {
                remaining.append(record)
            }
        }

        if remaining != records {
            if !saveRecords(remaining, to: markerURL) {
                Log.info("❌ 亮度已还原但同步更新/清理 dimmed-builtin.json 失败（\(reason)），保留待恢复状态避免误判磁盘已清干净")
                return false
            }
        }
        if remaining.isEmpty {
            Log.info("☀️ 已还原内建屏背光亮度（\(reason)）：\(restoredIDs)")
            return true
        }
        if !restoredIDs.isEmpty {
            Log.info("☀️ 已还原部分内建屏亮度（\(reason)）：\(restoredIDs)，待恢复 \(remaining.map(\.displayID))")
        } else {
            Log.info("⚠️ 内建屏暂未在线或亮度还原失败（\(reason)），保留记录等待唤醒/开盖后再试：\(remaining.map(\.displayID))")
        }
        return false
    }
}
