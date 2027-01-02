// 远程期间禁用物理屏（CGSConfigureDisplayEnabled 私有 API）、主机显示形态识别与兜底恢复
// 实测（macOS 27）：
//   - 禁用不受 .forAppOnly 约束，进程退出后不会自动恢复，必须由别的进程重新启用
//   - 被禁用的屏会从 CGGetOnlineDisplayList 中消失，所以禁用前必须先把结构化记录写盘
//   - 无头 Mac（无真实物理显示器）系统生成的 1920x1080 占位屏为 vendor='unkn' (0x756E6B6E) / model='virt' (0x76697274)，
//     决不能当成物理屏禁用（否则虚拟屏上线后占位屏会被销毁，恢复时持续报 CGError=1001 死锁）
//   - Apple Silicon（尤其基础款 M3 MacBook）软关闭内建屏后可能出现 CGError=1001 无法软恢复，
//     因此默认仅软关闭外接物理屏并跳过内建屏；若历史上内建屏遇到 1001，绝不静默清理，而进入明确的用户恢复告警态。
import CoreGraphics
import Foundation
import IOKit

/// 同步执行一次显示器配置事务。GUI 进程中不可在主线程调用（会与自身重配置通知死锁）
@discardableResult
func applyDisplayConfig(_ body: (CGDisplayConfigRef?) -> Void) -> CGError {
    applyCheckedDisplayConfig { cfg in
        body(cfg)
        return .success
    }
}

/// 同步执行显示器配置事务并校验内部每一步的 CGError（任一步返回错误即取消事务并返回该错误码，绝不静默丢弃 1001）
@discardableResult
func applyCheckedDisplayConfig(_ body: (CGDisplayConfigRef?) -> CGError) -> CGError {
    PhysicalDisplays.onApplyDisplayConfig?(Thread.isMainThread)
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success else { return .failure }
    let bodyErr = body(cfg)
    if bodyErr != .success {
        CGCancelDisplayConfiguration(cfg)
        return bodyErr
    }
    let err = CGCompleteDisplayConfiguration(cfg, .forSession)
    if err != .success { CGCancelDisplayConfiguration(cfg) }
    return err
}

struct DisplayDescriptor: Equatable, Hashable {
    let id: CGDirectDisplayID
    let isVirtual: Bool
    let isHeadlessPlaceholder: Bool
    let isBuiltIn: Bool
    let vendor: UInt32
    let model: UInt32
}

/// 实时显示器模式快照（纯只读查询；基于 CGDisplayCopyDisplayMode，准确区分物理渲染像素与逻辑显示大小）
struct LiveDisplaySnapshot: Equatable, Hashable {
    let displayID: CGDirectDisplayID
    let pixelWidth: Int
    let pixelHeight: Int
    let logicalWidth: Int
    let logicalHeight: Int
    let refreshRate: Double
    let isMain: Bool
    let isActive: Bool
    let isAsleep: Bool
    let isVirtual: Bool
    let isBuiltIn: Bool
    let isHeadlessPlaceholder: Bool
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    /// 可选枚举到的该显示器可用 HiDPI 模式数（仅按需采集）
    let availableHiDPIModeCount: Int?

    var scaleFactor: Double {
        guard logicalWidth > 0 else { return 1.0 }
        return Double(pixelWidth) / Double(logicalWidth)
    }

    var isHiDPI: Bool {
        pixelWidth > logicalWidth || pixelHeight > logicalHeight
    }

    var scaleBadge: String {
        if isHiDPI {
            let rounded = (scaleFactor * 10).rounded() / 10
            if abs(rounded - 2.0) < 0.05 {
                return "2x 高清"
            }
            return String(format: "%.1fx 高清", rounded)
        }
        return "1x 标准"
    }

    /// 统一可读摘要：
    /// - 2x 高清：`显示 1920×1080 · 2x 高清 (3840×2160)`
    /// - 1x 标准：`显示 1920×1080 · 1x 标准`
    var displaySummary: String {
        if isHiDPI {
            return "显示 \(logicalWidth)×\(logicalHeight) · \(scaleBadge) (\(pixelWidth)×\(pixelHeight))"
        }
        return "显示 \(logicalWidth)×\(logicalHeight) · 1x 标准"
    }

    /// 菜单栏极简紧凑规格标签（如 `1080p 2x`、`2K 2x`、`1440×900 1x`）
    var compactMenuBarLabel: String {
        DeviceConfig.compactLabel(logicalWidth: logicalWidth, logicalHeight: logicalHeight, hiDPI: isHiDPI)
    }

    var refreshRateText: String? {
        guard refreshRate > 0 else { return nil }
        let rounded = refreshRate.rounded()
        if abs(refreshRate - rounded) < 0.05 {
            return "\(Int(rounded))Hz"
        }
        return String(format: "%.2fHz", refreshRate)
    }

    /// 用于诊断报告的单行真实渲染/逻辑/倍率描述
    var diagnosticSummary: String {
        let hz = refreshRateText.map { " @ \($0)" } ?? ""
        if isHiDPI {
            return "渲染 \(pixelWidth)×\(pixelHeight)px · 逻辑 \(logicalWidth)×\(logicalHeight) (\(scaleBadge)\(hz))"
        }
        return "渲染 \(pixelWidth)×\(pixelHeight)px · 逻辑 \(logicalWidth)×\(logicalHeight) (1x\(hz))"
    }

    /// 当前 1x 逻辑显示大小是否可在合法像素范围内安全升级为 2x HiDPI
    var canUpgradeTo2xHiDPI: Bool {
        guard !isHiDPI, logicalWidth > 0, logicalHeight > 0 else { return false }
        let targetW = logicalWidth * 2
        let targetH = logicalHeight * 2
        return DeviceConfig.validSize.contains(targetW) && DeviceConfig.validSize.contains(targetH)
    }

    /// 当前 1x 逻辑显示大小升级为 2x HiDPI 后的目标物理像素
    var upgraded2xPixels: (width: Int, height: Int)? {
        guard canUpgradeTo2xHiDPI else { return nil }
        return ((logicalWidth * 2) & ~1, (logicalHeight * 2) & ~1)
    }

    var displayKindTag: String {
        if isVirtual { return "虚拟屏" }
        if isHeadlessPlaceholder { return "macOS 无头占位屏（不纳入禁用）" }
        if isBuiltIn { return "MacBook 内建屏" }
        return "外接物理屏"
    }
}

enum HostDisplayFormFactor: String, Codable, Equatable {
    case laptopWithBuiltIn
    case externalPhysicalHost
    case headless

    var label: String {
        switch self {
        case .laptopWithBuiltIn: return "带内建屏笔记本"
        case .externalPhysicalHost: return "外接物理屏主机"
        case .headless: return "无头 Mac（仅占位屏）"
        }
    }
}

struct HostDisplayProfile: Equatable {
    let formFactor: HostDisplayFormFactor
    let builtInIDs: [CGDirectDisplayID]
    let externalPhysicalIDs: [CGDirectDisplayID]
    let headlessPlaceholderIDs: [CGDirectDisplayID]
    let virtualIDs: [CGDirectDisplayID]
    let hasLaptopHardware: Bool

    var hasAnyRealPhysical: Bool { !builtInIDs.isEmpty || !externalPhysicalIDs.isEmpty }
    var hasBuiltInOnline: Bool { !builtInIDs.isEmpty }
    /// 笔记本（无论当前是否合盖）均支持内建屏相关选项；台式机 / 无头 Mac mini 自动隐藏
    var supportsBuiltInControls: Bool { !builtInIDs.isEmpty || hasLaptopHardware }

    var summaryLabel: String {
        switch formFactor {
        case .laptopWithBuiltIn:
            if externalPhysicalIDs.isEmpty {
                return "带内建屏笔记本（MacBook）"
            }
            return "带内建屏笔记本 + \(externalPhysicalIDs.count) 台外接物理屏"
        case .externalPhysicalHost:
            if hasLaptopHardware {
                return "外接物理屏主机（笔记本合盖 / 内建屏未在线，\(externalPhysicalIDs.count) 台外接屏）"
            }
            return "外接物理屏主机（\(externalPhysicalIDs.count) 台物理屏）"
        case .headless:
            if hasLaptopHardware {
                return "仅占位屏无头模式（笔记本合盖或内建屏未在线）"
            }
            return "无头 Mac（仅 unkn/virt 占位屏）"
        }
    }
}

/// 严格标记文件读写结果：区分缺失（ENOENT）、成功解码与 I/O/解析失败（EACCES/损坏）
enum MarkerLoadResult<Value> {
    case missing
    case loaded(Value)
    case failed(String)
}

/// 统一的恢复标记文件原子持久化与严格读写辅助（供 disabled-displays.json / dimmed-builtin.json / session.json 共用）
enum MarkerIO {
    static func isNoSuchFileError(_ error: Error) -> Bool {
        ConfigStore.isNoSuchFileError(error)
    }

    static func loadStrict<Value>(
        from url: URL,
        decode: (Data) -> Value?
    ) -> MarkerLoadResult<Value> {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch where isNoSuchFileError(error) {
            return .missing
        } catch {
            return .failed("读取 \(url.lastPathComponent) 失败：\(error.localizedDescription)")
        }
        guard let value = decode(data) else {
            return .failed("解析 \(url.lastPathComponent) 失败（文件内容异常）")
        }
        return .loaded(value)
    }

    @discardableResult
    static func removeStrict(at url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch where isNoSuchFileError(error) {
            return true
        } catch {
            Log.info("❌ 清理 \(url.lastPathComponent) 失败：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    static func writeJSONAtomic<Value: Encodable>(_ value: Value, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(value)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Log.info("❌ 写入 \(url.lastPathComponent) 失败：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    static func saveRecordsOrRemove<Record: Encodable>(_ records: [Record], to url: URL) -> Bool {
        if records.isEmpty {
            return removeStrict(at: url)
        }
        return writeJSONAtomic(records, to: url)
    }
}

/// 持久化到 disabled-displays.json 的结构化记录（完全向后兼容旧版 [UInt32] 解码）
struct DisabledDisplayRecord: Codable, Equatable, Hashable {
    var id: CGDirectDisplayID
    var isBuiltIn: Bool
    var vendor: UInt32
    var model: UInt32
    /// true 表示内建屏或身份不明的离线旧标记在恢复时遇到 CGError=1001 无法软恢复，已停止重试并等待用户合盖重开或重启
    var recoveryRequired: Bool?
    /// 旧版 [UInt32] 标记迁移时目标屏已离线，无法可靠通过 CGDisplayIsBuiltin 判定身份，保守按疑似内建屏防护
    var identityUnknown: Bool?

    var isRecoveryRequired: Bool { recoveryRequired ?? false }
    var isIdentityUnknown: Bool { identityUnknown ?? false }
    var requiresBuiltInGuard: Bool { isBuiltIn || isIdentityUnknown }
}

enum PhysicalDisplays {
    /// GUI 主线程死锁守卫钩子：由 main.swift 注入，监控 applyDisplayConfig / applyCheckedDisplayConfig 调用所在线程
    static var onApplyDisplayConfig: ((Bool) -> Void)?
    static let virtualVendorID: UInt32 = 0x5555
    static let headlessVendorID: UInt32 = 0x756E_6B6E  // 'unkn'
    static let headlessModelID: UInt32 = 0x7669_7274   // 'virt'

    private typealias EnableFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private static let setEnabled: EnableFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSConfigureDisplayEnabled")
        .map { unsafeBitCast($0, to: EnableFn.self) }

    static var available: Bool { setEnabled != nil }

    static func isVirtual(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == virtualVendorID
    }

    static func isHeadlessPlaceholder(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == headlessVendorID || CGDisplayModelNumber(id) == headlessModelID
    }

    static func isBuiltIn(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayIsBuiltin(id) != 0
    }

    static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func describeOnlineDisplays(_ online: [CGDirectDisplayID] = onlineDisplays()) -> [DisplayDescriptor] {
        online.map { id in
            DisplayDescriptor(
                id: id,
                isVirtual: isVirtual(id),
                isHeadlessPlaceholder: isHeadlessPlaceholder(id),
                isBuiltIn: isBuiltIn(id),
                vendor: CGDisplayVendorNumber(id),
                model: CGDisplayModelNumber(id)
            )
        }
    }

    /// 通过 IOKit IOPMrootDomain 的 AppleClamshellState 判断硬件是否为自带合盖传感器的 MacBook
    static func detectLaptopHardware() -> Bool {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != 0 else { return false }
        defer { IOObjectRelease(rootDomain) }
        guard let prop = IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0) else {
            return false
        }
        _ = prop.takeRetainedValue()
        return true
    }

    /// 可测试的纯主机形态分类函数
    static func classifyHost(displays: [DisplayDescriptor], hasLaptopHardware: Bool) -> HostDisplayProfile {
        let builtIn = displays.filter { !$0.isVirtual && !$0.isHeadlessPlaceholder && $0.isBuiltIn }.map(\.id)
        let external = displays.filter { !$0.isVirtual && !$0.isHeadlessPlaceholder && !$0.isBuiltIn }.map(\.id)
        let headless = displays.filter { !$0.isVirtual && $0.isHeadlessPlaceholder }.map(\.id)
        let virtual = displays.filter { $0.isVirtual }.map(\.id)

        let formFactor: HostDisplayFormFactor
        if !builtIn.isEmpty {
            formFactor = .laptopWithBuiltIn
        } else if !external.isEmpty {
            formFactor = .externalPhysicalHost
        } else {
            formFactor = .headless
        }
        return HostDisplayProfile(
            formFactor: formFactor,
            builtInIDs: builtIn,
            externalPhysicalIDs: external,
            headlessPlaceholderIDs: headless,
            virtualIDs: virtual,
            hasLaptopHardware: hasLaptopHardware
        )
    }

    static func currentHostProfile() -> HostDisplayProfile {
        classifyHost(displays: describeOnlineDisplays(), hasLaptopHardware: detectLaptopHardware())
    }

    /// 可测试的软关闭目标过滤：自动过滤虚拟屏与无头占位屏；allowBuiltIn=false（默认）时跳过内建屏保护 Apple Silicon 面板
    static func disableTargets(from displays: [DisplayDescriptor], allowBuiltIn: Bool) -> [DisplayDescriptor] {
        displays.filter { d in
            guard !d.isVirtual && !d.isHeadlessPlaceholder else { return false }
            if d.isBuiltIn && !allowBuiltIn { return false }
            return true
        }
    }

    static func realPhysicalDisplays(in online: [CGDirectDisplayID], includeBuiltIn: Bool = true) -> [CGDirectDisplayID] {
        online.filter { id in
            guard !isVirtual(id) && !isHeadlessPlaceholder(id) else { return false }
            return includeBuiltIn || !isBuiltIn(id)
        }
    }

    static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// 纯只读采集单块显示器的真实渲染像素、逻辑显示大小、HiDPI 状态与刷新率（基于 CGDisplayCopyDisplayMode，绝不误用 CGDisplayPixelsWide）
    static func liveDisplaySnapshot(for id: CGDirectDisplayID, includeAvailableModes: Bool = false) -> LiveDisplaySnapshot? {
        let bounds = CGDisplayBounds(id)
        let mode = CGDisplayCopyDisplayMode(id)
        let logicalW = mode?.width ?? Int(bounds.width.rounded())
        let logicalH = mode?.height ?? Int(bounds.height.rounded())
        let pixelW = mode?.pixelWidth ?? logicalW
        let pixelH = mode?.pixelHeight ?? logicalH
        guard logicalW > 0, logicalH > 0, pixelW > 0, pixelH > 0 else { return nil }

        let hiDPICount: Int?
        if includeAvailableModes {
            let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] {
                var distinctHiDPI = Set<String>()
                for m in modes where m.isUsableForDesktopGUI() && (m.pixelWidth > m.width || m.pixelHeight > m.height) {
                    distinctHiDPI.insert("\(m.width)x\(m.height)@\(m.pixelWidth)x\(m.pixelHeight)")
                }
                hiDPICount = distinctHiDPI.count
            } else {
                hiDPICount = 0
            }
        } else {
            hiDPICount = nil
        }

        return LiveDisplaySnapshot(
            displayID: id,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            refreshRate: mode?.refreshRate ?? 0,
            isMain: CGDisplayIsMain(id) != 0,
            isActive: CGDisplayIsActive(id) != 0,
            isAsleep: CGDisplayIsAsleep(id) != 0,
            isVirtual: isVirtual(id),
            isBuiltIn: isBuiltIn(id),
            isHeadlessPlaceholder: isHeadlessPlaceholder(id),
            vendor: CGDisplayVendorNumber(id),
            model: CGDisplayModelNumber(id),
            serial: CGDisplaySerialNumber(id),
            availableHiDPIModeCount: hiDPICount
        )
    }

    static func liveDisplaySnapshots(includeAvailableModes: Bool = false) -> [LiveDisplaySnapshot] {
        onlineDisplays().compactMap { liveDisplaySnapshot(for: $0, includeAvailableModes: includeAvailableModes) }
    }

    /// 获取当前主活跃显示器快照（若传入 preferredID 且在线则优先读取该屏，否则取主屏或首个在线屏）
    static func activePrimaryDisplaySnapshot(
        preferredID: CGDirectDisplayID? = nil,
        includeAvailableModes: Bool = false
    ) -> LiveDisplaySnapshot? {
        let online = onlineDisplays()
        if let preferredID, online.contains(preferredID),
           let snap = liveDisplaySnapshot(for: preferredID, includeAvailableModes: includeAvailableModes) {
            return snap
        }
        let mainID = CGMainDisplayID()
        if online.contains(mainID),
           let snap = liveDisplaySnapshot(for: mainID, includeAvailableModes: includeAvailableModes) {
            return snap
        }
        for id in online {
            if let snap = liveDisplaySnapshot(for: id, includeAvailableModes: includeAvailableModes) {
                return snap
            }
        }
        return nil
    }

    /// 可注入物理屏控制后端（生产走 CoreGraphics + CGSConfigureDisplayEnabled，单测全隔离零副作用）
    struct Backend {
        let isAvailable: () -> Bool
        let describeOnline: ([CGDirectDisplayID]) -> [DisplayDescriptor]
        let onlineDisplays: () -> [CGDirectDisplayID]
        let activeDisplays: () -> [CGDirectDisplayID]
        let disableBatch: ([CGDirectDisplayID]) -> CGError
        let enableBatch: ([CGDirectDisplayID]) -> CGError
        let enableSingle: (CGDirectDisplayID) -> CGError

        static let live = Backend(
            isAvailable: { PhysicalDisplays.available },
            describeOnline: { PhysicalDisplays.describeOnlineDisplays($0) },
            onlineDisplays: { PhysicalDisplays.onlineDisplays() },
            activeDisplays: { PhysicalDisplays.activeDisplays() },
            disableBatch: { targetIDs in
                guard let setEnabled = PhysicalDisplays.setEnabled else { return .failure }
                return applyCheckedDisplayConfig { cfg in
                    for id in targetIDs {
                        let e = setEnabled(cfg, id, false)
                        if e != .success { return e }
                    }
                    return .success
                }
            },
            enableBatch: { batch in
                guard let setEnabled = PhysicalDisplays.setEnabled else { return .failure }
                return applyCheckedDisplayConfig { cfg in
                    for id in batch {
                        let e = setEnabled(cfg, id, true)
                        if e != .success { return e }
                    }
                    return .success
                }
            },
            enableSingle: { id in
                guard let setEnabled = PhysicalDisplays.setEnabled else { return .failure }
                return applyCheckedDisplayConfig { cfg in
                    setEnabled(cfg, id, true)
                }
            }
        )
    }

    /// 已被禁用、待恢复的物理屏记录
    static let markerURL = ConfigStore.dir.appendingPathComponent("disabled-displays.json")

    static var pendingRecords: [DisabledDisplayRecord]? { pendingRecords(from: markerURL) }

    /// 是否存在尚待自动重试恢复的物理屏（不含已进入不可软恢复告警态的内建屏，避免死循环）
    static var hasRetryablePending: Bool { hasRetryablePending(from: markerURL) }

    /// 是否存在因 CGError=1001 无法软恢复的内建屏告警记录
    static var builtInRecoveryAlerts: [DisabledDisplayRecord] { builtInRecoveryAlerts(from: markerURL) }
    static var hasBuiltInRecoveryAlert: Bool { !builtInRecoveryAlerts.isEmpty }

    private static func loadRecordsStrict(
        from url: URL,
        isOnlineLookup: (CGDirectDisplayID) -> Bool = { CGDisplayIsOnline($0) != 0 },
        isBuiltInLookup: (CGDirectDisplayID) -> Bool = { isBuiltIn($0) },
        vendorLookup: (CGDirectDisplayID) -> UInt32 = { CGDisplayVendorNumber($0) },
        modelLookup: (CGDirectDisplayID) -> UInt32 = { CGDisplayModelNumber($0) }
    ) -> MarkerLoadResult<[DisabledDisplayRecord]> {
        MarkerIO.loadStrict(from: url) { data in
            if let records = try? JSONDecoder().decode([DisabledDisplayRecord].self, from: data) {
                return records
            }
            // 向后兼容旧版 [UInt32] 数组格式：
            // 若目标 ID 已离线，CGDisplayIsBuiltin(离线ID) 会返回 false，绝不能误信任其为非内建屏，保守标记 identityUnknown=true
            if let legacyIDs = try? JSONDecoder().decode([CGDirectDisplayID].self, from: data) {
                return legacyIDs.map { id in
                    let online = isOnlineLookup(id)
                    let builtIn = isBuiltInLookup(id)
                    let unknown = !online && !builtIn
                    return DisabledDisplayRecord(
                        id: id,
                        isBuiltIn: builtIn,
                        vendor: vendorLookup(id),
                        model: modelLookup(id),
                        recoveryRequired: nil,
                        identityUnknown: unknown ? true : nil
                    )
                }
            }
            return nil
        }
    }

    static func pendingRecords(
        from url: URL,
        isOnlineLookup: (CGDirectDisplayID) -> Bool = { CGDisplayIsOnline($0) != 0 },
        isBuiltInLookup: (CGDirectDisplayID) -> Bool = { isBuiltIn($0) },
        vendorLookup: (CGDirectDisplayID) -> UInt32 = { CGDisplayVendorNumber($0) },
        modelLookup: (CGDirectDisplayID) -> UInt32 = { CGDisplayModelNumber($0) }
    ) -> [DisabledDisplayRecord]? {
        guard case .loaded(let records) = loadRecordsStrict(
            from: url,
            isOnlineLookup: isOnlineLookup,
            isBuiltInLookup: isBuiltInLookup,
            vendorLookup: vendorLookup,
            modelLookup: modelLookup
        ), !records.isEmpty else {
            return nil
        }
        return records
    }

    /// 磁盘是否存在任何物理屏恢复标记（或因 EACCES/解析异常无法确认已清空）
    static func hasAnyMarkerOrReadError(at url: URL) -> Bool {
        switch loadRecordsStrict(from: url) {
        case .missing:
            return false
        case .loaded(let records):
            return !records.isEmpty
        case .failed:
            return true
        }
    }

    static func hasRetryablePending(from url: URL) -> Bool {
        guard let records = pendingRecords(from: url) else { return false }
        return records.contains { !$0.isRecoveryRequired }
    }

    static func builtInRecoveryAlerts(from url: URL) -> [DisabledDisplayRecord] {
        (pendingRecords(from: url) ?? []).filter { $0.requiresBuiltInGuard && $0.isRecoveryRequired }
    }

    @discardableResult
    static func clearMarker(at url: URL = markerURL) -> Bool {
        MarkerIO.removeStrict(at: url)
    }

    private enum AlertFilePayload {
        case structured([DisabledDisplayRecord])
        case legacyIDs
    }

    /// 仅清理已确认恢复的内建屏/未知离线屏告警（保留仍待恢复的普通物理屏记录）。
    /// 直接尝试读取而非先用 fileExists 探测，严格区分 ENOENT（确已缺失）与 EACCES/其他读取失败，
    /// 读取或解析标记文件失败时绝不删文件，避免丢失可能共存的其他物理屏待恢复记录。
    @discardableResult
    static func clearBuiltInRecoveryAlerts(at url: URL = markerURL) -> Bool {
        let loaded: MarkerLoadResult<AlertFilePayload> = MarkerIO.loadStrict(from: url) { data in
            if let records = try? JSONDecoder().decode([DisabledDisplayRecord].self, from: data) {
                return .structured(records)
            }
            // 旧版 [UInt32] 数组格式不含内建屏告警标记，保留原文件供物理屏恢复流程处理
            if (try? JSONDecoder().decode([CGDirectDisplayID].self, from: data)) != nil {
                return .legacyIDs
            }
            return nil
        }
        switch loaded {
        case .missing:
            return true
        case .failed(let detail):
            Log.info("⚠️ \(detail)，拒绝删除以防丢失其他待恢复记录")
            return false
        case .loaded(.legacyIDs):
            return true
        case .loaded(.structured(let records)):
            if records.isEmpty {
                return saveRecords([], to: url)
            }
            let kept = records.filter { !($0.requiresBuiltInGuard && $0.isRecoveryRequired) }
            if kept == records {
                return true
            }
            return saveRecords(kept, to: url)
        }
    }

    @discardableResult
    private static func saveRecords(_ records: [DisabledDisplayRecord], to url: URL) -> Bool {
        MarkerIO.saveRecordsOrRemove(records, to: url)
    }

    /// 先记账再禁用。自动过滤虚拟屏与无头占位屏；allowBuiltIn=false 时默认跳过内建屏；标记不可读/损坏时 fail-closed 不覆写；
    /// CG 事务失败时无条件回滚至 priorRecords（无论原先是否为空），绝不残留未禁用的污染记录或抹除告警标志。须在后台队列调用
    static func disable(
        _ ids: [CGDirectDisplayID],
        allowBuiltIn: Bool = false,
        markerURL: URL = PhysicalDisplays.markerURL,
        backend: Backend = .live
    ) -> CGError {
        let descriptors = backend.describeOnline(ids)
        let targets = disableTargets(from: descriptors, allowBuiltIn: allowBuiltIn)
        guard !targets.isEmpty else { return .success }
        guard backend.isAvailable() else { return .failure }

        let priorRecords: [DisabledDisplayRecord]
        switch loadRecordsStrict(from: markerURL) {
        case .missing:
            priorRecords = []
        case .loaded(let loaded):
            priorRecords = loaded
        case .failed(let detail):
            Log.info("❌ 读取已有物理屏标记失败，拒绝覆盖以防丢失恢复记录：\(detail)")
            return .failure
        }
        var mergedByID = Dictionary(uniqueKeysWithValues: priorRecords.map { ($0.id, $0) })
        var effectiveTargets: [DisplayDescriptor] = []
        for t in targets {
            // 保留已进入 1001 告警态的记录不被覆盖为普通记录
            if let existing = mergedByID[t.id], existing.isRecoveryRequired {
                continue
            }
            effectiveTargets.append(t)
            mergedByID[t.id] = DisabledDisplayRecord(
                id: t.id,
                isBuiltIn: t.isBuiltIn,
                vendor: t.vendor,
                model: t.model,
                recoveryRequired: nil
            )
        }
        guard !effectiveTargets.isEmpty else { return .success }
        let merged = mergedByID.values.sorted { $0.id < $1.id }
        guard saveRecords(merged, to: markerURL) else {
            Log.info("❌ 无法写入物理屏记录，放弃禁用")
            return .failure
        }
        let targetIDs = effectiveTargets.map(\.id)
        let err = backend.disableBatch(targetIDs)
        if err != .success {
            if !saveRecords(priorRecords, to: markerURL) {
                Log.info("❌ 禁用物理屏失败后回滚 disabled-displays.json 失败，磁盘可能残留未禁用记录")
            }
        }
        return err
    }

    struct RecordRestoreResult: Equatable {
        /// 遇到暂态错误、仍可继续自动重试的记录
        var remaining: [DisabledDisplayRecord]
        /// 曾记录为内建屏且遇到 CGError=1001 无法软恢复的告警记录（停止死循环重试、绝不静默清除）
        var builtInRecoveryRequired: [DisabledDisplayRecord]
        var alreadyActive: [DisabledDisplayRecord]
        var restored: [DisabledDisplayRecord]
        var invalidated: [DisabledDisplayRecord]
        var lastError: CGError
    }

    /// 可测试的结构化恢复状态机：
    /// 1. 已处于 active 的记录视为已恢复（含之前处于 builtInRecoveryRequired 但在合盖/重启后重新亮起的内建屏）；
    /// 2. 已标记 recoveryRequired 的内建屏/未知离线旧标记停止重复尝试，保留在 builtInRecoveryRequired 等待人工或唤醒核验；
    /// 3. 其余待恢复记录先批量启用；若批量失败，或批量成功但二次在线核验发现部分 ID 仍未上线/活跃，则对未确认的 ID 逐个启用：
    ///    - `.illegalArgument` (1001)：确认非内建屏（占位屏/已拔出外接屏）归入 invalidated 清理；
    ///      内建屏或身份未知旧标记 (`isBuiltIn || identityUnknown`) 绝不静默清理，置 `recoveryRequired = true` 归入 `builtInRecoveryRequired`！
    ///    - 其他错误保留在 `remaining` 继续重试。
    static func restoreRecords(
        _ records: [DisabledDisplayRecord],
        activeIds: Set<CGDirectDisplayID>,
        enableBatch: ([CGDirectDisplayID]) -> CGError,
        enableSingle: (CGDirectDisplayID) -> CGError,
        verifyOnlineAfterBatch: (() -> Set<CGDirectDisplayID>)? = nil,
        verifyOnlineAfterSingle: (() -> Set<CGDirectDisplayID>)? = nil
    ) -> RecordRestoreResult {
        var alreadyActive: [DisabledDisplayRecord] = []
        var alertedKept: [DisabledDisplayRecord] = []
        var needEnable: [DisabledDisplayRecord] = []

        for record in records {
            if activeIds.contains(record.id) {
                alreadyActive.append(record)
            } else if record.requiresBuiltInGuard && record.isRecoveryRequired {
                alertedKept.append(record)
            } else {
                needEnable.append(record)
            }
        }

        if needEnable.isEmpty {
            return RecordRestoreResult(
                remaining: [],
                builtInRecoveryRequired: alertedKept,
                alreadyActive: alreadyActive,
                restored: [],
                invalidated: [],
                lastError: alertedKept.isEmpty ? .success : .illegalArgument
            )
        }

        var restored: [DisabledDisplayRecord] = []
        var toVerifyIndividually = needEnable
        var lastErr: CGError = .success

        let batchErr = enableBatch(needEnable.map(\.id))
        if batchErr == .success {
            if let verifyOnlineAfterBatch {
                let postOnline = verifyOnlineAfterBatch()
                var stillMissing: [DisabledDisplayRecord] = []
                for var rec in needEnable {
                    if postOnline.contains(rec.id) {
                        rec.recoveryRequired = nil
                        restored.append(rec)
                    } else {
                        stillMissing.append(rec)
                    }
                }
                toVerifyIndividually = stillMissing
                if toVerifyIndividually.isEmpty {
                    return RecordRestoreResult(
                        remaining: [],
                        builtInRecoveryRequired: alertedKept,
                        alreadyActive: alreadyActive,
                        restored: restored,
                        invalidated: [],
                        lastError: .success
                    )
                }
            } else {
                return RecordRestoreResult(
                    remaining: [],
                    builtInRecoveryRequired: alertedKept,
                    alreadyActive: alreadyActive,
                    restored: needEnable,
                    invalidated: [],
                    lastError: .success
                )
            }
        } else {
            lastErr = batchErr
        }

        var invalidated: [DisabledDisplayRecord] = []
        var remaining: [DisabledDisplayRecord] = []
        var builtInAlert = alertedKept

        for var record in toVerifyIndividually {
            let err = enableSingle(record.id)
            if err == .success {
                if let verifyOnlineAfterSingle, !verifyOnlineAfterSingle().contains(record.id) {
                    remaining.append(record)
                    if lastErr == .success { lastErr = .failure }
                } else {
                    record.recoveryRequired = nil
                    restored.append(record)
                }
            } else if err == .illegalArgument {
                if record.requiresBuiltInGuard {
                    record.recoveryRequired = true
                    builtInAlert.append(record)
                    lastErr = .illegalArgument
                } else {
                    invalidated.append(record)
                }
            } else {
                remaining.append(record)
                lastErr = err
            }
        }

        return RecordRestoreResult(
            remaining: remaining,
            builtInRecoveryRequired: builtInAlert,
            alreadyActive: alreadyActive,
            restored: restored,
            invalidated: invalidated,
            lastError: lastErr
        )
    }

    /// 按记录重新启用物理屏；全部解决后删除记录。若内建屏或旧版未知离线标记遇到 1001，保留告警记录并停止死循环重试。须在后台队列或 CLI 进程调用
    @discardableResult
    static func restore(
        reason: String,
        markerURL: URL = PhysicalDisplays.markerURL,
        backend: Backend = .live
    ) -> Bool {
        let records: [DisabledDisplayRecord]
        switch loadRecordsStrict(from: markerURL) {
        case .missing:
            return true
        case .failed(let detail):
            Log.info("❌ 无法读取物理屏恢复标记（\(reason)）：\(detail)")
            return false
        case .loaded(let loaded):
            if loaded.isEmpty {
                return saveRecords([], to: markerURL)
            }
            records = loaded
        }
        guard backend.isAvailable() else { return false }

        let result = restoreRecords(
            records,
            activeIds: Set(backend.activeDisplays()),
            enableBatch: backend.enableBatch,
            enableSingle: backend.enableSingle,
            verifyOnlineAfterBatch: {
                Set(backend.onlineDisplays()).union(backend.activeDisplays())
            },
            verifyOnlineAfterSingle: {
                Set(backend.onlineDisplays()).union(backend.activeDisplays())
            }
        )

        let toPersist = (result.remaining + result.builtInRecoveryRequired).sorted { $0.id < $1.id }
        if toPersist.isEmpty {
            guard saveRecords([], to: markerURL) else {
                Log.info("❌ 物理屏已处理完成但清理 disabled-displays.json 失败（\(reason)），保留待恢复状态避免无限清零重试")
                return false
            }
            var parts: [String] = []
            if !result.restored.isEmpty { parts.append("已恢复 \(result.restored.map(\.id))") }
            if !result.alreadyActive.isEmpty { parts.append("已在线 \(result.alreadyActive.map(\.id))") }
            if !result.invalidated.isEmpty { parts.append("已清理失效 ID \(result.invalidated.map(\.id))") }
            let summary = parts.isEmpty ? "已清理记录" : parts.joined(separator: "，")
            Log.info("✅ 物理屏处理完成（\(reason)）：\(summary)")
            return true
        }

        if toPersist != records {
            guard saveRecords(toPersist, to: markerURL) else {
                Log.info("❌ 更新 disabled-displays.json 失败（\(reason)），避免误报持久化成功")
                return false
            }
        }

        if !result.builtInRecoveryRequired.isEmpty {
            let ids = result.builtInRecoveryRequired.map(\.id)
            Log.info("⛔️ 内建屏 \(ids) 软恢复返回 CGError=1001（\(reason)），已停止重试并保留告警：请合盖等待 2–3 秒再开盖，或重启 Mac；恢复后可点击清理告警")
        }
        if !result.remaining.isEmpty {
            Log.info("⚠️ 恢复物理屏失败 CGError=\(result.lastError.rawValue)（\(reason)），待重试 \(result.remaining.map(\.id))（已清理失效 \(result.invalidated.map(\.id))）")
            return false
        }
        // 只剩下 builtInRecoveryRequired 时返回 true，通知调度器不要再死循环重试（告警仍保留在 UI/诊断中）
        return true
    }
}
