// 内建屏隐私暗屏控制：远程虚拟屏激活期间通过 DisplayServices / CoreDisplay / IOKit 将内建屏背光调至 0，
// 原始亮度持久化到 dimmed-builtin.json；远程结束、手动恢复、退出或看门狗兜底时无损还原，不卸载 Display ID。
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

    struct Backend {
        let canControl: (CGDirectDisplayID) -> Bool
        let getBrightness: (CGDirectDisplayID) -> Float?
        let setBrightness: (CGDirectDisplayID, Float) -> Bool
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

    static let liveBackend = Backend(
        canControl: { id in
            guard CGDisplayIsBuiltin(id) != 0, CGDisplayIsOnline(id) != 0 else { return false }
            if let dsCan { return dsCan(id) }
            return isSupportedBySystem
        },
        getBrightness: { id in
            if let dsGet {
                var value: Float = 0
                if dsGet(id, &value) == 0 { return clamp(value) }
            }
            if let cdGet {
                let value = Float(cdGet(id))
                if value.isFinite && value >= 0 { return clamp(value) }
            }
            return ioKitGetBrightness()
        },
        setBrightness: { id, level in
            let target = clamp(level)
            if let dsSet, dsSet(id, target) == 0 {
                return true
            }
            if let cdSet {
                cdSet(id, Double(target))
                return true
            }
            return ioKitSetBrightness(target)
        }
    )

    private static func clamp(_ v: Float) -> Float {
        max(0.0, min(1.0, v))
    }

    /// IOKit 兜底（仅在 DisplayServices 与 CoreDisplay 均不可用时尝试）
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

    static func pendingRecords(from url: URL = markerURL) -> [DimmedBuiltInRecord]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let list = try? JSONDecoder().decode([DimmedBuiltInRecord].self, from: data), !list.isEmpty {
            return list
        }
        if let single = try? JSONDecoder().decode(DimmedBuiltInRecord.self, from: data) {
            return [single]
        }
        return nil
    }

    static func clearMarker(at url: URL = markerURL) {
        try? FileManager.default.removeItem(at: url)
    }

    private static func saveRecords(_ records: [DimmedBuiltInRecord], to url: URL) -> Bool {
        if records.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return true
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(records) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    // MARK: - 暗屏与还原状态机

    /// 将指定内建屏背光调至 0（幂等：若已落盘记录则绝不用 0 覆盖原亮度）。
    @discardableResult
    static func dim(
        displayIDs: [CGDirectDisplayID],
        markerURL: URL = BuiltInBrightnessController.markerURL,
        backend: Backend = liveBackend,
        now: Date = Date()
    ) -> Bool {
        guard !displayIDs.isEmpty else { return true }
        var records = pendingRecords(from: markerURL) ?? []
        var existingByID = Dictionary(uniqueKeysWithValues: records.map { ($0.displayID, $0) })
        var anyDimmed = false
        var allOK = true

        for id in displayIDs {
            guard backend.canControl(id) else { continue }
            let alreadyRecorded = existingByID[id] != nil
            if !alreadyRecorded {
                guard let current = backend.getBrightness(id) else {
                    Log.info("⚠️ 读取内建屏 #\(id) 当前亮度失败，跳过暗屏")
                    allOK = false
                    continue
                }
                let record = DimmedBuiltInRecord(displayID: id, originalBrightness: clamp(current), dimmedAt: now)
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
                    _ = saveRecords(records, to: markerURL)
                }
                allOK = false
            }
        }

        if anyDimmed {
            Log.info("🌙 已将内建屏背光调至 0（隐私暗屏，原亮度已安全落盘）")
        }
        return allOK
    }

    /// 还原落盘的内建屏亮度；全部成功或对应屏幕已不可控制且无需重试后删除 marker。
    @discardableResult
    static func restore(
        reason: String,
        onlineDisplayIDs: Set<CGDirectDisplayID>? = nil,
        markerURL: URL = BuiltInBrightnessController.markerURL,
        backend: Backend = liveBackend
    ) -> Bool {
        guard let records = pendingRecords(from: markerURL), !records.isEmpty else { return true }
        let online = onlineDisplayIDs ?? Set(PhysicalDisplays.onlineDisplays())
        var remaining: [DimmedBuiltInRecord] = []
        var restoredIDs: [CGDirectDisplayID] = []

        for record in records {
            guard online.contains(record.displayID) else {
                // 内建屏当前不在线（例如合盖中），保留记录以便开盖/唤醒后恢复
                remaining.append(record)
                continue
            }
            let target = clamp(record.originalBrightness)
            if backend.setBrightness(record.displayID, target) {
                restoredIDs.append(record.displayID)
            } else {
                remaining.append(record)
            }
        }

        _ = saveRecords(remaining, to: markerURL)
        if remaining.isEmpty {
            Log.info("☀️ 已还原内建屏背光亮度（\(reason)）：\(restoredIDs)")
            return true
        }
        if !restoredIDs.isEmpty {
            Log.info("☀️ 已还原部分内建屏亮度（\(reason)）：\(restoredIDs)，待恢复 \(remaining.map(\.displayID))")
        } else {
            Log.info("⚠️ 内建屏暂未在线或亮度还原失败（\(reason)），保留记录待唤醒后重试：\(remaining.map(\.displayID))")
        }
        return false
    }
}
