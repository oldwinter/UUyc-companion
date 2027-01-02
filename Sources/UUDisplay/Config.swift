// 设备类型、常见分辨率预设、按设备记忆、多槽位、便携导入导出与配置持久化
import Foundation

enum SettingsPane: String {
    case controller, controlled, fallback
}

enum DeviceKind: String, Codable {
    case computer, tablet, phone
    var label: String {
        switch self {
        case .computer: return "电脑"
        case .tablet: return "平板"
        case .phone: return "手机"
        }
    }
}

struct ResolutionPreset: Identifiable, Hashable {
    let category: String
    let title: String
    let width: Int
    let height: Int
    let hiDPI: Bool

    var id: String { "\(category)|\(title)|\(width)x\(height)|\(hiDPI)" }

    var effectivePixels: (width: Int, height: Int) {
        hiDPI ? (width & ~1, height & ~1) : (width, height)
    }

    var logicalSize: (width: Int, height: Int) {
        let ep = effectivePixels
        return hiDPI ? (ep.width / 2, ep.height / 2) : ep
    }

    var sizeText: String {
        let ep = effectivePixels
        let ls = logicalSize
        if hiDPI {
            return "显示 \(ls.width)×\(ls.height) · 2x 高清 (\(ep.width)×\(ep.height))"
        }
        return "显示 \(ep.width)×\(ep.height) · 1x 标准"
    }
}

enum Presets {
    /// 首次配置时的类型预填：UU「电脑」组 → 电脑；名称含 Pad/平板 → 平板；其余 → 手机
    static func guessKind(name: String, isComputerGroup: Bool) -> DeviceKind {
        if isComputerGroup { return .computer }
        let lower = name.lowercased()
        return (lower.contains("pad") || lower.contains("平板")) ? .tablet : .phone
    }

    static let categories = ["桌面", "折叠屏", "平板", "手机"]

    static let all: [ResolutionPreset] = [
        // 桌面（以逻辑显示大小 + 2x HiDPI 高清作为首选）
        ResolutionPreset(category: "桌面", title: "1080p 高清 · 2x HiDPI", width: 3840, height: 2160, hiDPI: true),
        ResolutionPreset(category: "桌面", title: "1080p 标准 · 1x", width: 1920, height: 1080, hiDPI: false),
        ResolutionPreset(category: "桌面", title: "2K 高清 · 2x HiDPI", width: 5120, height: 2880, hiDPI: true),
        ResolutionPreset(category: "桌面", title: "2K 标准 · 1x", width: 2560, height: 1440, hiDPI: false),
        ResolutionPreset(category: "桌面", title: "1600×900 高清 · 2x HiDPI", width: 3200, height: 1800, hiDPI: true),
        ResolutionPreset(category: "桌面", title: "MacBook Air 13\" (显示 1280×832)", width: 2560, height: 1664, hiDPI: true),
        ResolutionPreset(category: "桌面", title: "MacBook Pro 14\" (显示 1512×982)", width: 3024, height: 1964, hiDPI: true),
        ResolutionPreset(category: "桌面", title: "MacBook Pro 16\" (显示 1728×1117)", width: 3456, height: 2234, hiDPI: true),
        ResolutionPreset(category: "桌面", title: "带鱼屏 21:9 高清 · 2x HiDPI", width: 5120, height: 2160, hiDPI: true),
        ResolutionPreset(category: "桌面", title: "带鱼屏 21:9 标准 · 1x", width: 3440, height: 1440, hiDPI: false),
        // 折叠屏
        ResolutionPreset(category: "折叠屏", title: "vivo X Fold6 内屏（竖）", width: 2312, height: 2504, hiDPI: true),
        ResolutionPreset(category: "折叠屏", title: "vivo X Fold6 内屏（横）", width: 2504, height: 2312, hiDPI: true),
        ResolutionPreset(category: "折叠屏", title: "vivo X Fold6 外屏（横）", width: 2520, height: 1080, hiDPI: true),
        ResolutionPreset(category: "折叠屏", title: "vivo X Fold6 外屏（竖）", width: 1080, height: 2520, hiDPI: true),
        ResolutionPreset(category: "折叠屏", title: "OPPO Find N5 / N3 内屏（横）", width: 2480, height: 2248, hiDPI: true),
        ResolutionPreset(category: "折叠屏", title: "华为 Mate X5 / X6 内屏（横）", width: 2496, height: 2224, hiDPI: true),
        ResolutionPreset(category: "折叠屏", title: "华为 Pura X 内屏（横）", width: 2120, height: 1320, hiDPI: true),
        ResolutionPreset(category: "折叠屏", title: "荣耀 Magic V3 内屏（横）", width: 2344, height: 2156, hiDPI: true),
        // 平板
        ResolutionPreset(category: "平板", title: "iPad Air 11\" / Pro 11\"", width: 2360, height: 1640, hiDPI: true),
        ResolutionPreset(category: "平板", title: "iPad Pro 11\" (M4)", width: 2420, height: 1668, hiDPI: true),
        ResolutionPreset(category: "平板", title: "iPad Air 13\"", width: 2732, height: 2048, hiDPI: true),
        ResolutionPreset(category: "平板", title: "iPad Pro 13\" (M4)", width: 2752, height: 2064, hiDPI: true),
        ResolutionPreset(category: "平板", title: "iPad mini", width: 2266, height: 1488, hiDPI: true),
        ResolutionPreset(category: "平板", title: "OPPO Pad 3 Pro", width: 3000, height: 2120, hiDPI: true),
        ResolutionPreset(category: "平板", title: "小米平板 / Android 平板 3:2", width: 3200, height: 2136, hiDPI: true),
        // 手机
        ResolutionPreset(category: "手机", title: "iPhone 17 / 16 Pro（横）", width: 2622, height: 1206, hiDPI: true),
        ResolutionPreset(category: "手机", title: "iPhone 17 / 16 Pro Max（横）", width: 2868, height: 1320, hiDPI: true),
        ResolutionPreset(category: "手机", title: "通用手机 20:9（横）", width: 2400, height: 1080, hiDPI: true),
    ]

    static func suggestedPreset(for name: String) -> ResolutionPreset? {
        let lower = name.lowercased()
        if lower.contains("fold6") || lower.contains("x fold") {
            return all.first { $0.title.contains("vivo X Fold6 内屏（竖）") }
        }
        if lower.contains("find n") { return all.first { $0.title.contains("Find N5") } }
        if lower.contains("mate x") { return all.first { $0.title.contains("Mate X5") } }
        if lower.contains("pura x") { return all.first { $0.title.contains("Pura X") } }
        if lower.contains("magic v") { return all.first { $0.title.contains("Magic V3") } }
        if lower.contains("oppo pad") { return all.first { $0.title.contains("OPPO Pad 3 Pro") } }
        if lower.contains("xiaomi pad") || lower.contains("mipad") || lower.contains("小米平板") {
            return all.first { $0.title.contains("小米平板") }
        }
        if lower.contains("ipad mini") { return all.first { $0.title.contains("iPad mini") } }
        if lower.contains("ipad air 13") { return all.first { $0.title.contains("iPad Air 13") } }
        if lower.contains("ipad pro 13") { return all.first { $0.title.contains("iPad Pro 13") } }
        if lower.contains("ipad pro") { return all.first { $0.title.contains("iPad Pro 11\" (M4)") } }
        if lower.contains("ipad") { return all.first { $0.title.contains("iPad Air 11") } }
        if lower.contains("pro max") { return all.first { $0.title.contains("Pro Max") } }
        if lower.contains("iphone") { return all.first { $0.title.contains("16 Pro（横）") } }
        if lower.contains("macbook pro 16") || lower.contains("mbp 16") || lower.contains("mbp16") {
            return all.first { $0.title.contains("MacBook Pro 16\"") }
        }
        if lower.contains("macbook pro") || lower.contains("mbp") {
            return all.first { $0.title.contains("MacBook Pro 14\"") }
        }
        if lower.contains("macbook air") || lower.contains("macbook") || lower.contains("mba") {
            return all.first { $0.title.contains("MacBook Air 13\"") }
        }
        if lower.contains("win") || lower.contains("pc") || lower.contains("台式") || lower.contains("desktop") {
            return all.first { $0.title.contains("1080p 高清") }
        }
        return nil
    }

    /// 为多形态设备（主要是折叠屏）返回同一机型家族的所有可用预设（含自动补充的竖屏变体）
    static func variants(for deviceName: String) -> [ResolutionPreset] {
        let lower = deviceName.lowercased()
        let baseMatches: [ResolutionPreset]
        if lower.contains("fold6") || lower.contains("x fold") {
            baseMatches = all.filter { $0.title.contains("vivo X Fold6") }
            return baseMatches
        } else if lower.contains("find n") {
            baseMatches = all.filter { $0.title.contains("Find N") }
        } else if lower.contains("mate x") {
            baseMatches = all.filter { $0.title.contains("Mate X") }
        } else if lower.contains("pura x") {
            baseMatches = all.filter { $0.title.contains("Pura X") }
        } else if lower.contains("magic v") {
            baseMatches = all.filter { $0.title.contains("Magic V") }
        } else {
            return []
        }

        var expanded: [ResolutionPreset] = []
        for preset in baseMatches {
            expanded.append(preset)
            if preset.width != preset.height {
                let flippedTitle: String
                if preset.title.contains("（横）") {
                    flippedTitle = preset.title.replacingOccurrences(of: "（横）", with: "（竖）")
                } else if preset.title.contains("（竖）") {
                    flippedTitle = preset.title.replacingOccurrences(of: "（竖）", with: "（横）")
                } else {
                    flippedTitle = "\(preset.title)（竖）"
                }
                let flipped = ResolutionPreset(
                    category: preset.category,
                    title: flippedTitle,
                    width: preset.height,
                    height: preset.width,
                    hiDPI: preset.hiDPI
                )
                if !expanded.contains(where: { $0.width == flipped.width && $0.height == flipped.height && $0.hiDPI == flipped.hiDPI }) {
                    expanded.append(flipped)
                }
            }
        }
        return expanded
    }

    static func typoSuggestion(width: Int, height: Int) -> (width: Int, height: Int)? {
        switch (width, height) {
        case (1980, 1080): return (1920, 1080)
        case (1080, 1980): return (1080, 1920)
        case (1920, 1280): return (1920, 1200)
        case (2560, 1400): return (2560, 1440)
        case (2560, 1660): return (2560, 1664)
        case (3840, 2100): return (3840, 2160)
        case (2360, 1600): return (2360, 1640)
        default: return nil
        }
    }
}

struct DeviceConfig: Codable, Identifiable, Hashable {
    var name: String
    var kind: DeviceKind
    /// 横屏或定制原生像素，由用户填写；0 表示还没填
    var width: Int
    var height: Int
    var hiDPI: Bool = true
    /// 从 UU「全部设备」导入时记下的分组与系统类型（用于按 UU 的样子分组、显示图标）
    var uuComputer: Bool?
    var platform: String?
    /// 显式控制是否启用自定义虚拟屏：nil 时电脑填了有效分辨率或移动设备默认启用；false 表示显式「不指定」（保留旧宽高以便随时切回）
    var customEnabled: Bool?
    /// 可选设备别名列表（如将 UU 展示名 `vivo X Fold6` 映射到主设备 `vivoV2545A`），向后兼容旧配置
    var aliases: [String]? = nil

    var id: String { name }
    var inComputerGroup: Bool { uuComputer ?? (kind == .computer) }

    /// 规范化去重后的别名列表（排除空白及与主设备名相同的项）
    var normalizedAliases: [String] {
        guard let aliases, !aliases.isEmpty else { return [] }
        let selfKey = AppConfig.aliasCanonicalKey(name)
        var seen: Set<String> = selfKey.isEmpty ? [] : [selfKey]
        var result: [String] = []
        for raw in aliases {
            let cleaned = AppConfig.normalizeKey(raw)
            let key = AppConfig.aliasCanonicalKey(cleaned)
            guard !cleaned.isEmpty, !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(cleaned)
        }
        return result
    }

    func matchesAlias(_ rawName: String) -> Bool {
        let targetKey = AppConfig.aliasCanonicalKey(rawName)
        guard !targetKey.isEmpty, let aliases, !aliases.isEmpty else { return false }
        return aliases.contains { AppConfig.aliasCanonicalKey($0) == targetKey }
    }

    /// 填了合理的分辨率才建虚拟屏
    var hasSize: Bool { DeviceConfig.validSize.contains(width) && DeviceConfig.validSize.contains(height) }
    static let validSize = 320...16384

    /// UI 中是否处于「自定义分辨率」档位（解除 kind == .computer 的硬拦截：电脑填了分辨率同样可启用）
    var isCustomModeSelected: Bool {
        if let customEnabled { return customEnabled }
        if kind == .computer {
            // 兼容 v1.4 将手机/平板切到「不指定」时把 kind 改为 .computer 且 uuComputer == false 的旧记录
            if uuComputer == false { return false }
            return hasSize
        }
        return true
    }

    /// 静态配置是否应当生效（电脑默认 0×0 不调整；填了分辨率且未显式禁用即生效）
    var shouldApplyStaticResolution: Bool {
        isCustomModeSelected && hasSize
    }

    /// HiDPI 模式下将宽高对齐为偶数，确保逻辑像素 = 物理像素 / 2 无半像素缩放失真
    var effectivePixels: (width: Int, height: Int) {
        guard hiDPI else { return (width, height) }
        return (width & ~1, height & ~1)
    }

    var needsEvenAlignment: Bool {
        hiDPI && hasSize && (width % 2 != 0 || height % 2 != 0)
    }

    var isRowValidForSave: Bool {
        // 仅当显式切到「不指定」（customEnabled == false）时放行；
        // 其余（customEnabled == true 或旧记录 customEnabled == nil）仅允许全 0（未指定）或合法像素范围，
        // 避免旧电脑行（customEnabled == nil）将宽改为 150 / 0 / 20000 时因 isCustomModeSelected 翻转为 false 而绕过校验落盘
        if customEnabled == false { return true }
        return hasSize || (width == 0 && height == 0)
    }

    var sizeLabel: String {
        let ep = effectivePixels
        return "\(ep.width)×\(ep.height)\(hiDPI ? " 高清" : "")"
    }

    var scaleBadgeLabel: String {
        hiDPI ? "2x 高清" : "1x 标准"
    }

    /// 菜单栏极简紧凑规格标签（如 `1080p 2x`、`2K 2x`、`1440×900 1x`）
    var compactMenuBarLabel: String {
        let ls = logicalSize
        return DeviceConfig.compactLabel(logicalWidth: ls.width, logicalHeight: ls.height, hiDPI: hiDPI)
    }

    static func compactLabel(logicalWidth: Int, logicalHeight: Int, hiDPI: Bool) -> String {
        let scale = hiDPI ? "2x" : "1x"
        switch (logicalWidth, logicalHeight) {
        case (1920, 1080): return "1080p \(scale)"
        case (2560, 1440): return "2K \(scale)"
        case (3840, 2160): return "4K \(scale)"
        default: return "\(logicalWidth)×\(logicalHeight) \(scale)"
        }
    }

    /// 逻辑显示大小（HiDPI 为对齐后物理像素的一半）
    var logicalSize: (width: Int, height: Int) {
        let ep = effectivePixels
        guard hiDPI else { return ep }
        return (ep.width / 2, ep.height / 2)
    }

    /// 统一人类可读规格摘要（用于菜单栏、设置顶栏、列表提示）：
    /// - 2x 高清：`显示 1920×1080 · 2x 高清 (3840×2160)`
    /// - 1x 标准：`显示 1920×1080 · 1x 标准`
    var displaySummary: String {
        let ep = effectivePixels
        let ls = logicalSize
        if hiDPI {
            return "显示 \(ls.width)×\(ls.height) · 2x 高清 (\(ep.width)×\(ep.height))"
        }
        return "显示 \(ep.width)×\(ep.height) · 1x 标准"
    }

    var orientationLabel: String {
        let ep = effectivePixels
        if ep.width == ep.height { return "方屏" }
        return ep.width > ep.height ? "横屏" : "竖屏"
    }

    /// 紧贴逻辑显示大小输入框的实时渲染像素旁注（淘汰开发术语 pt）
    var renderSummary: String {
        let ep = effectivePixels
        if hiDPI {
            return "渲染 \(ep.width)×\(ep.height) · \(orientationLabel)"
        }
        return "渲染 \(ep.width)×\(ep.height) (1x) · \(orientationLabel)"
    }

    var detailSummary: String {
        renderSummary
    }

    /// 逻辑单边 → 底层物理像素单边（保留未完成输入 0 与越界值供校验拦截，防止静默截断）
    static func physicalDimension(fromLogical logical: Int, hiDPI: Bool) -> Int {
        guard logical > 0 else { return 0 }
        guard hiDPI else { return logical }
        let safeLogical = min(logical, Int.max / 2)
        return safeLogical * 2
    }

    /// 底层物理像素单边 → 逻辑显示单边
    static func logicalDimension(fromPhysical physical: Int, hiDPI: Bool) -> Int {
        guard physical > 0 else { return 0 }
        guard hiDPI else { return physical }
        return (physical & ~1) / 2
    }

    /// 逻辑宽高 → 物理像素宽高（带边界合法校验与 2x 偶数对齐）
    static func physicalPixels(fromLogicalWidth lw: Int, logicalHeight lh: Int, hiDPI: Bool) -> (width: Int, height: Int)? {
        let pw = physicalDimension(fromLogical: lw, hiDPI: hiDPI)
        let ph = physicalDimension(fromLogical: lh, hiDPI: hiDPI)
        let alignedW = hiDPI ? (pw & ~1) : pw
        let alignedH = hiDPI ? (ph & ~1) : ph
        guard validSize.contains(alignedW), validSize.contains(alignedH) else { return nil }
        return (alignedW, alignedH)
    }

    /// 锁定逻辑显示大小不变，在 1x 与 2x HiDPI 之间切换物理像素：
    /// - 1x → 2x：物理宽高 ×2，并夹紧对齐到合法偶数上限（320...16384）
    /// - 2x → 1x：物理宽高 ÷2，并夹紧对齐到合法偶数区间（320...16384）
    static func pixelsTogglingHiDPI(
        physicalWidth: Int,
        physicalHeight: Int,
        from oldHiDPI: Bool,
        to newHiDPI: Bool
    ) -> (width: Int, height: Int, clamped: Bool) {
        func clampEven(_ value: Int) -> (val: Int, clamped: Bool) {
            let clampedVal = min(max(value, validSize.lowerBound), validSize.upperBound)
            let aligned = clampedVal & ~1
            let didClamp = (clampedVal != value)
            return (aligned, didClamp)
        }

        if oldHiDPI == newHiDPI {
            let w = oldHiDPI ? (physicalWidth & ~1) : physicalWidth
            let h = oldHiDPI ? (physicalHeight & ~1) : physicalHeight
            return (w, h, false)
        }
        if physicalWidth <= 0 && physicalHeight <= 0 {
            return (0, 0, false)
        }

        var anyClamped = false
        func convertDim(_ dim: Int) -> Int {
            guard dim > 0 else { return 0 }
            let raw: Int
            if newHiDPI {
                // 1x → 2x：逻辑即原物理，物理像素 ×2
                raw = min(dim, Int.max / 2) * 2
            } else {
                // 2x → 1x：先取偶数逻辑值（物理 ÷2）再偶数对齐
                raw = (dim & ~1) / 2
            }
            let res = clampEven(raw)
            if res.clamped { anyClamped = true }
            return res.val
        }

        return (convertDim(physicalWidth), convertDim(physicalHeight), anyClamped)
    }

    /// 锁定逻辑显示大小原地切换 HiDPI；返回是否因触及边界而发生夹紧
    @discardableResult
    mutating func setHiDPILockingLogical(_ newHiDPI: Bool) -> Bool {
        let converted = DeviceConfig.pixelsTogglingHiDPI(
            physicalWidth: width,
            physicalHeight: height,
            from: hiDPI,
            to: newHiDPI
        )
        hiDPI = newHiDPI
        width = converted.width
        height = converted.height
        return converted.clamped
    }

    /// 返回锁定逻辑显示大小切换 HiDPI 后的副本
    func togglingHiDPILockingLogical(_ newHiDPI: Bool) -> DeviceConfig {
        var copy = self
        copy.setHiDPILockingLogical(newHiDPI)
        return copy
    }

    /// 物理像素误填护栏：在 2x 高清模式下，如果用户输入了明显属于物理 4K/超宽的数值（逻辑边 ≥ 3840 导致渲染 ≥ 8K，
    /// 或 ×2 后超过合法上限 16384），且输入值本身作为物理像素合法，则返回建议的逻辑/物理修正值。
    var suspectedPhysicalInputAsLogical: (logicalWidth: Int, logicalHeight: Int, physicalWidth: Int, physicalHeight: Int)? {
        guard hiDPI, width > 0, height > 0 else { return nil }
        let lw = (width & ~1) / 2
        let lh = (height & ~1) / 2
        let exceedsUpper = width > DeviceConfig.validSize.upperBound || height > DeviceConfig.validSize.upperBound
        let looksLikePhysical4KPlus = max(lw, lh) >= 3840
        guard exceedsUpper || looksLikePhysical4KPlus else { return nil }
        let candidatePhysW = lw & ~1
        let candidatePhysH = lh & ~1
        guard DeviceConfig.validSize.contains(candidatePhysW),
              DeviceConfig.validSize.contains(candidatePhysH) else { return nil }
        return (candidatePhysW / 2, candidatePhysH / 2, candidatePhysW, candidatePhysH)
    }

    static func make(name: String, kind: DeviceKind) -> DeviceConfig {
        DeviceConfig(name: name, kind: kind, width: 0, height: 0)
    }

    /// 确定性 FNV-1a 32 位序列号：同一设备名 + 像素规格 + HiDPI 始终映射同一显示器身份，避免 ColorSync ICC 无限堆积
    static func stableSerial(name: String, pixelWidth: Int, pixelHeight: Int, hiDPI: Bool, salt: UInt32 = 0) -> UInt32 {
        let input = "\(name)|\(pixelWidth)x\(pixelHeight)|\(hiDPI ? 1 : 0)"
        var hash: UInt32 = 2_166_136_261
        for byte in input.utf8 {
            hash ^= UInt32(byte)
            hash &*= 16_777_619
        }
        if salt != 0 {
            hash ^= salt &* 0x9E37_79B9
        }
        if hash == 0 || hash == UInt32.max { hash = 1 }
        return hash
    }
}

// MARK: - 按控制端记忆、多槽位、自定义快捷规格与便携配置

enum RememberedDisplayMode: String, Codable, Equatable, Hashable {
    case custom
    case noAdjust
}

struct RememberedDisplayChoice: Codable, Equatable, Hashable {
    var mode: RememberedDisplayMode
    var width: Int
    var height: Int
    var hiDPI: Bool
    var label: String
    var slotName: String?
    var updatedAt: Date

    var hasValidSize: Bool {
        mode == .custom && DeviceConfig.validSize.contains(width) && DeviceConfig.validSize.contains(height)
    }

    var effectivePixels: (width: Int, height: Int) {
        hiDPI ? (width & ~1, height & ~1) : (width, height)
    }

    var logicalSize: (width: Int, height: Int) {
        let ep = effectivePixels
        return hiDPI ? (ep.width / 2, ep.height / 2) : ep
    }

    var sizeLabel: String {
        guard mode == .custom else { return "本机屏幕（不调整）" }
        let ep = effectivePixels
        return "\(ep.width)×\(ep.height)\(hiDPI ? " 高清" : "")"
    }

    var displaySummary: String {
        guard mode == .custom else { return "本机屏幕（不调整）" }
        let ep = effectivePixels
        let ls = logicalSize
        if hiDPI {
            return "显示 \(ls.width)×\(ls.height) · 2x 高清 (\(ep.width)×\(ep.height))"
        }
        return "显示 \(ep.width)×\(ep.height) · 1x 标准"
    }

    /// 判断当前记忆与静态默认配置是否不一致（不一致时记忆会优先覆盖静态配置）
    func conflictsWithStatic(_ device: DeviceConfig) -> Bool {
        switch mode {
        case .noAdjust:
            return device.shouldApplyStaticResolution
        case .custom:
            guard hasValidSize else { return false }
            if !device.shouldApplyStaticResolution { return true }
            let devEP = device.effectivePixels
            let memEP = effectivePixels
            return devEP.width != memEP.width || devEP.height != memEP.height || device.hiDPI != hiDPI
        }
    }

    func toDeviceConfig(deviceName: String, kind: DeviceKind = .tablet) -> DeviceConfig? {
        guard hasValidSize else { return nil }
        return DeviceConfig(name: deviceName, kind: kind, width: width, height: height, hiDPI: hiDPI, customEnabled: true)
    }

    static func custom(
        width: Int,
        height: Int,
        hiDPI: Bool,
        label: String,
        slotName: String? = nil,
        updatedAt: Date = Date()
    ) -> RememberedDisplayChoice {
        let ep = hiDPI ? (width & ~1, height & ~1) : (width, height)
        return RememberedDisplayChoice(
            mode: .custom,
            width: ep.0,
            height: ep.1,
            hiDPI: hiDPI,
            label: label,
            slotName: slotName,
            updatedAt: updatedAt
        )
    }

    static func noAdjust(updatedAt: Date = Date()) -> RememberedDisplayChoice {
        RememberedDisplayChoice(
            mode: .noAdjust,
            width: 0,
            height: 0,
            hiDPI: true,
            label: "本机屏幕（不调整）",
            slotName: nil,
            updatedAt: updatedAt
        )
    }
}

struct NamedDisplaySlot: Codable, Equatable, Hashable, Identifiable {
    var name: String
    var width: Int
    var height: Int
    var hiDPI: Bool

    var id: String { name }

    var effectivePixels: (width: Int, height: Int) {
        hiDPI ? (width & ~1, height & ~1) : (width, height)
    }

    var logicalSize: (width: Int, height: Int) {
        let ep = effectivePixels
        return hiDPI ? (ep.width / 2, ep.height / 2) : ep
    }

    var sizeLabel: String {
        let ep = effectivePixels
        return "\(ep.width)×\(ep.height)\(hiDPI ? " 高清" : "")"
    }

    var displaySummary: String {
        let ep = effectivePixels
        let ls = logicalSize
        if hiDPI {
            return "显示 \(ls.width)×\(ls.height) · 2x 高清 (\(ep.width)×\(ep.height))"
        }
        return "显示 \(ep.width)×\(ep.height) · 1x 标准"
    }

    func toDeviceConfig(deviceName: String) -> DeviceConfig {
        let ep = effectivePixels
        return DeviceConfig(name: deviceName, kind: .tablet, width: ep.width, height: ep.height, hiDPI: hiDPI, customEnabled: true)
    }
}

struct CustomQuickSpec: Codable, Equatable, Hashable, Identifiable {
    var title: String
    var width: Int
    var height: Int
    var hiDPI: Bool

    var id: String { "\(title)|\(width)x\(height)|\(hiDPI)" }

    var effectivePixels: (width: Int, height: Int) {
        hiDPI ? (width & ~1, height & ~1) : (width, height)
    }

    var logicalSize: (width: Int, height: Int) {
        let ep = effectivePixels
        return hiDPI ? (ep.width / 2, ep.height / 2) : ep
    }

    var sizeLabel: String {
        let ep = effectivePixels
        return "\(ep.width)×\(ep.height)\(hiDPI ? " 高清" : "")"
    }

    var displaySummary: String {
        let ep = effectivePixels
        let ls = logicalSize
        if hiDPI {
            return "显示 \(ls.width)×\(ls.height) · 2x 高清 (\(ep.width)×\(ep.height))"
        }
        return "显示 \(ep.width)×\(ep.height) · 1x 标准"
    }

    func toDeviceConfig() -> DeviceConfig {
        DeviceConfig(name: title, kind: .tablet, width: width, height: height, hiDPI: hiDPI, customEnabled: true)
    }

    static let defaults: [CustomQuickSpec] = [
        CustomQuickSpec(title: "1080p 高清 (2x)", width: 3840, height: 2160, hiDPI: true),
        CustomQuickSpec(title: "2K 高清 (2x)", width: 5120, height: 2880, hiDPI: true),
        CustomQuickSpec(title: "1080p 标准 (1x)", width: 1920, height: 1080, hiDPI: false),
        CustomQuickSpec(title: "iPad Air 11\" (2x)", width: 2360, height: 1640, hiDPI: true),
    ]
}

/// 独立可序列化的虚拟屏规格（用于无头 Mac 待机常驻保活、未知控制端安全桌面兜底等场景，与既有字段 100% 向后兼容）
struct VirtualDisplaySpec: Codable, Equatable, Hashable, Identifiable {
    var title: String
    var width: Int
    var height: Int
    var hiDPI: Bool

    var id: String { "\(title)|\(width)x\(height)|\(hiDPI)" }

    var hasValidSize: Bool {
        DeviceConfig.validSize.contains(width) && DeviceConfig.validSize.contains(height)
    }

    var effectivePixels: (width: Int, height: Int) {
        hiDPI ? (width & ~1, height & ~1) : (width, height)
    }

    var logicalSize: (width: Int, height: Int) {
        let ep = effectivePixels
        return hiDPI ? (ep.width / 2, ep.height / 2) : ep
    }

    var displaySummary: String {
        let ep = effectivePixels
        let ls = logicalSize
        if hiDPI {
            return "显示 \(ls.width)×\(ls.height) · 2x 高清 (\(ep.width)×\(ep.height))"
        }
        return "显示 \(ep.width)×\(ep.height) · 1x 标准"
    }

    func toDeviceConfig(defaultName: String? = nil) -> DeviceConfig {
        let ep = effectivePixels
        let name = (defaultName?.isEmpty == false) ? defaultName! : title
        return DeviceConfig(name: name, kind: .computer, width: ep.width, height: ep.height, hiDPI: hiDPI, customEnabled: true)
    }

    static let recommended1080p2x = VirtualDisplaySpec(
        title: "1080p 高清 · 2x HiDPI",
        width: 3840,
        height: 2160,
        hiDPI: true
    )

    static let builtInDesktopSpecs: [VirtualDisplaySpec] = [
        recommended1080p2x,
        VirtualDisplaySpec(title: "2K 高清 · 2x HiDPI", width: 5120, height: 2880, hiDPI: true),
        VirtualDisplaySpec(title: "1600×900 高清 · 2x HiDPI", width: 3200, height: 1800, hiDPI: true),
        VirtualDisplaySpec(title: "1080p 标准 · 1x", width: 1920, height: 1080, hiDPI: false),
    ]
}

enum PortableProfileError: Error, LocalizedError, Equatable {
    case unsupportedSchemaVersion(Int)
    case invalidDeviceName(String, reason: InputLabelValidationError)
    case invalidSlotName(device: String, slot: String, reason: InputLabelValidationError)
    case duplicateNormalizedKey(section: String, key: String)
    case slotLimitExceeded(device: String, count: Int, max: Int)
    case deviceLimitExceeded(section: String, count: Int, max: Int)

    var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let v):
            return "不支持的便携配置版本（schemaVersion=\(v)），当前仅支持版本 1。"
        case .invalidDeviceName(let name, let reason):
            switch reason {
            case .empty:
                return "便携配置包含空或仅含控制字符的设备名称，已拒绝导入以防覆盖现有配置。"
            case .tooLong(let max):
                return "便携配置设备名「\(name.prefix(24))…」超过 \(max) 字符上限，已拒绝导入以防数据丢失或覆盖。"
            }
        case .invalidSlotName(let device, let slot, let reason):
            switch reason {
            case .empty:
                return "便携配置设备「\(device)」包含无效或纯控制字符的槽位名称，已拒绝导入。"
            case .tooLong(let max):
                return "便携配置设备「\(device)」的槽位名「\(slot.prefix(24))…」超过 \(max) 字符上限，已拒绝导入。"
            }
        case .duplicateNormalizedKey(let section, let key):
            return "便携配置 \(section) 中存在规范化后冲突的键「\(key)」，已拒绝导入以防覆盖数据。"
        case .slotLimitExceeded(let device, let count, let max):
            return "便携配置设备「\(device)」包含 \(count) 个槽位，超过上限 \(max) 个，已拒绝导入以防静默丢槽。"
        case .deviceLimitExceeded(let section, let count, let max):
            return "便携配置 \(section) 包含 \(count) 台设备，超过上限 \(max) 台，已拒绝导入以防静默丢数据。"
        }
    }
}

enum ConfigStoreError: Error, LocalizedError, Equatable {
    case persistFailed(String)

    var errorDescription: String? {
        switch self {
        case .persistFailed(let detail):
            return "保存配置文件失败：\(detail)"
        }
    }
}

/// 多机共享便携配置：仅包含设备列表、按设备记忆、命名槽位与常用快捷规格，严格排除单机硬件策略与同步服务配置
struct PortableProfile: Codable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = 1
    var exportedAt: Date = Date()
    var devices: [DeviceConfig]
    var lastUsedByDevice: [String: RememberedDisplayChoice]
    var savedSlotsByDevice: [String: [NamedDisplaySlot]]
    var customQuickSpecs: [CustomQuickSpec]

    /// 先严格校验再规整（Validate-before-Commit）：
    /// - 拒绝不支持的 schemaVersion、空/超长设备名或槽位名、以及不同原始键在规范化后发生碰撞的数据（绝不静默丢弃或静默覆盖现有配置）；
    /// - 保留完全同名重复项去重与越界尺寸清洗，确保向后兼容合法旧便携文件。
    func sanitized() throws -> PortableProfile {
        guard schemaVersion == PortableProfile.currentSchemaVersion else {
            throw PortableProfileError.unsupportedSchemaVersion(schemaVersion)
        }

        // 1. 设备列表校验：拒绝空/超长名以及不同原始名规范化后碰撞；允许完全同名重复项保留后者
        var dedupedDevices: [DeviceConfig] = []
        var indexByName: [String: Int] = [:]
        var rawDeviceByNormalized: [String: String] = [:]
        for var dev in devices {
            let rawName = dev.name
            let cleanName: String
            switch AppConfig.validateDeviceName(rawName) {
            case .success(let valid):
                cleanName = valid
            case .failure(let reason):
                throw PortableProfileError.invalidDeviceName(rawName, reason: reason)
            }
            if let prevRaw = rawDeviceByNormalized[cleanName], prevRaw != rawName {
                throw PortableProfileError.duplicateNormalizedKey(section: "devices", key: cleanName)
            }
            rawDeviceByNormalized[cleanName] = rawName
            dev.name = cleanName
            if dev.aliases != nil {
                let cleanedAliases = dev.normalizedAliases.filter {
                    if case .success = AppConfig.validateDeviceName($0) { return true }
                    return false
                }
                dev.aliases = cleanedAliases.isEmpty ? nil : cleanedAliases
            }
            if !(dev.width == 0 && dev.height == 0) && !dev.hasSize {
                dev.width = 0
                dev.height = 0
            }
            if let existingIdx = indexByName[cleanName] {
                dedupedDevices[existingIdx] = dev
            } else {
                indexByName[cleanName] = dedupedDevices.count
                dedupedDevices.append(dev)
            }
        }
        if dedupedDevices.count > AppConfig.maxTrackedDevices {
            throw PortableProfileError.deviceLimitExceeded(
                section: "devices",
                count: dedupedDevices.count,
                max: AppConfig.maxTrackedDevices
            )
        }

        // 2. 按设备记忆校验：先对全部原始条目做完整前置校验（device、slotName 合法性/长度/纯控制符、键碰撞、设备上限），
        //    绝不因尺寸无效而跳过 slotName 校验！
        var cleanRemembered: [String: RememberedDisplayChoice] = [:]
        var rawRememberedByNormalized: [String: String] = [:]
        for (rawKey, choice) in lastUsedByDevice {
            let key: String
            switch AppConfig.validateDeviceName(rawKey) {
            case .success(let valid):
                key = valid
            case .failure(let reason):
                throw PortableProfileError.invalidDeviceName(rawKey, reason: reason)
            }
            if let prevRaw = rawRememberedByNormalized[key], prevRaw != rawKey {
                throw PortableProfileError.duplicateNormalizedKey(section: "lastUsedByDevice", key: key)
            }
            rawRememberedByNormalized[key] = rawKey

            let validatedSlot: String?
            if let rawSlot = choice.slotName {
                let hasControlOrNewline = rawSlot.unicodeScalars.contains {
                    CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                }
                if rawSlot.isEmpty {
                    validatedSlot = nil
                } else if hasControlOrNewline && AppConfig.normalizeKey(rawSlot).isEmpty {
                    throw PortableProfileError.invalidSlotName(device: key, slot: rawSlot, reason: .empty)
                } else if rawSlot.trimmingCharacters(in: .whitespaces).isEmpty {
                    validatedSlot = nil
                } else {
                    switch AppConfig.validateSlotName(rawSlot) {
                    case .success(let validSlot):
                        validatedSlot = validSlot
                    case .failure(let reason):
                        throw PortableProfileError.invalidSlotName(device: key, slot: rawSlot, reason: reason)
                    }
                }
            } else {
                validatedSlot = nil
            }

            if choice.mode == .noAdjust {
                var cleanChoice = choice
                cleanChoice.width = 0
                cleanChoice.height = 0
                cleanChoice.slotName = nil
                cleanChoice.label = AppConfig.cleanDisplayLabel(choice.label, fallback: "本机屏幕（不调整）")
                cleanRemembered[key] = cleanChoice
            } else if choice.hasValidSize {
                var cleanChoice = choice
                if cleanChoice.hiDPI {
                    cleanChoice.width = cleanChoice.width & ~1
                    cleanChoice.height = cleanChoice.height & ~1
                }
                cleanChoice.slotName = validatedSlot
                cleanChoice.label = AppConfig.cleanDisplayLabel(choice.label, fallback: "窗口适配")
                cleanRemembered[key] = cleanChoice
            }
        }
        if rawRememberedByNormalized.count > AppConfig.maxTrackedDevices {
            throw PortableProfileError.deviceLimitExceeded(
                section: "lastUsedByDevice",
                count: rawRememberedByNormalized.count,
                max: AppConfig.maxTrackedDevices
            )
        }

        // 3. 命名槽位校验：先对全部原始槽位名、键碰撞、每设备 <= 16 槽上限与总设备 <= 64 上限做完整前置校验，绝不静默丢槽
        var cleanSlots: [String: [NamedDisplaySlot]] = [:]
        var rawSlotDeviceByNormalized: [String: String] = [:]
        for (rawKey, list) in savedSlotsByDevice {
            let key: String
            switch AppConfig.validateDeviceName(rawKey) {
            case .success(let valid):
                key = valid
            case .failure(let reason):
                throw PortableProfileError.invalidDeviceName(rawKey, reason: reason)
            }
            if let prevRaw = rawSlotDeviceByNormalized[key], prevRaw != rawKey {
                throw PortableProfileError.duplicateNormalizedKey(section: "savedSlotsByDevice", key: key)
            }
            rawSlotDeviceByNormalized[key] = rawKey

            var deduped: [NamedDisplaySlot] = []
            var slotIndex: [String: Int] = [:]
            var rawSlotByNormalized: [String: String] = [:]
            for slot in list {
                let sName: String
                switch AppConfig.validateSlotName(slot.name) {
                case .success(let valid):
                    sName = valid
                case .failure(let reason):
                    throw PortableProfileError.invalidSlotName(device: key, slot: slot.name, reason: reason)
                }
                if let prevRawSlot = rawSlotByNormalized[sName], prevRawSlot != slot.name {
                    throw PortableProfileError.duplicateNormalizedKey(section: "savedSlotsByDevice[\(key)]", key: sName)
                }
                rawSlotByNormalized[sName] = slot.name
                if rawSlotByNormalized.count > AppConfig.maxSlotsPerDevice {
                    throw PortableProfileError.slotLimitExceeded(
                        device: key,
                        count: rawSlotByNormalized.count,
                        max: AppConfig.maxSlotsPerDevice
                    )
                }
                guard DeviceConfig.validSize.contains(slot.width),
                      DeviceConfig.validSize.contains(slot.height) else { continue }
                let ep = slot.effectivePixels
                let normalized = NamedDisplaySlot(name: sName, width: ep.width, height: ep.height, hiDPI: slot.hiDPI)
                if let idx = slotIndex[sName] {
                    deduped[idx] = normalized
                } else {
                    slotIndex[sName] = deduped.count
                    deduped.append(normalized)
                }
            }
            if !deduped.isEmpty {
                cleanSlots[key] = deduped
            }
        }
        if rawSlotDeviceByNormalized.count > AppConfig.maxTrackedDevices {
            throw PortableProfileError.deviceLimitExceeded(
                section: "savedSlotsByDevice",
                count: rawSlotDeviceByNormalized.count,
                max: AppConfig.maxTrackedDevices
            )
        }

        // 4. 快捷规格按清洗后标题去重、校验合法尺寸并对齐 HiDPI 偶数像素
        var cleanQuickSpecs: [CustomQuickSpec] = []
        var quickIndex: [String: Int] = [:]
        for spec in customQuickSpecs {
            let title = AppConfig.normalizeKey(spec.title)
            guard !title.isEmpty,
                  DeviceConfig.validSize.contains(spec.width),
                  DeviceConfig.validSize.contains(spec.height) else { continue }
            let ep = spec.effectivePixels
            let normalized = CustomQuickSpec(title: title, width: ep.width, height: ep.height, hiDPI: spec.hiDPI)
            if let idx = quickIndex[title] {
                cleanQuickSpecs[idx] = normalized
            } else if cleanQuickSpecs.count < AppConfig.maxTrackedDevices {
                quickIndex[title] = cleanQuickSpecs.count
                cleanQuickSpecs.append(normalized)
            }
        }

        return PortableProfile(
            schemaVersion: PortableProfile.currentSchemaVersion,
            exportedAt: exportedAt,
            devices: dedupedDevices,
            lastUsedByDevice: cleanRemembered,
            savedSlotsByDevice: cleanSlots,
            customQuickSpecs: cleanQuickSpecs
        )
    }
}

enum InputLabelValidationError: Error, Equatable {
    case empty
    case tooLong(maxLength: Int)
}

enum SlotSaveError: Error, Equatable {
    case invalidDeviceName(InputLabelValidationError)
    case invalidSlotName(InputLabelValidationError)
    case invalidSize
    case deviceLimitReached(max: Int)
    case slotLimitReached(max: Int)
}

enum WindowFitErrorCode: String, Codable, Equatable {
    case shuttingDown = "shutting_down"
    case invalidSize = "size_out_of_range"
    case invalidDeviceName = "invalid_device_name"
    case deviceNameTooLong = "device_name_too_long"
    case invalidSlotName = "invalid_slot_name"
    case slotNameTooLong = "slot_name_too_long"
    case slotLimitReached = "slot_limit_reached"
    case deviceLimitReached = "device_limit_reached"
    case deviceRequiredForSave = "device_required_for_save"
    case persistFailed = "persist_failed"
}

struct WindowFitSaveOutcome: Equatable {
    var ok: Bool
    var saved: Bool
    var remembered: Bool = false
    var device: String?
    var slotName: String?
    var errorCode: WindowFitErrorCode?
    var errorMessage: String?
}

struct AppConfig: Codable, Equatable {
    var devices: [DeviceConfig] = []
    var paused = false
    /// 远程时关闭物理屏（缺省关闭；默认跳过 MacBook 内建屏以防 M3 1001 不可恢复黑屏）
    var disablePhysical: Bool?
    var shouldDisablePhysical: Bool { disablePhysical ?? false }
    /// 高阶开关：允许软关闭内建屏（默认 false；Apple Silicon 尤其基础款 M3 存在不可软恢复风险）
    var allowDisableBuiltIn: Bool?
    var shouldAllowDisableBuiltIn: Bool { allowDisableBuiltIn ?? false }
    /// MacBook 隐私暗屏：远程虚拟屏激活期间将内建屏背光调至 0，结束/恢复/看门狗自动无损还原
    var dimBuiltInDisplay: Bool?
    var shouldDimBuiltInDisplay: Bool { dimBuiltInDisplay ?? false }
    /// 看门狗（兜底恢复物理屏与内建屏亮度）缺省关闭，只有用户在设置里开启才安装
    var watchdogEnabled: Bool?
    var shouldRunWatchdog: Bool { watchdogEnabled ?? false }
    /// 是否已看过首次启动功能导览
    var tourShown: Bool?
    /// 可选：空闲时保持指定设备的虚拟屏就绪（主要面向无头 Mac mini；带屏 Mac 待机时不抢主屏）
    var keepWarmDevice: String?
    /// 可选：空闲时直接保持指定内置/自定义高清规格的虚拟屏就绪（无头 Mac mini 无需先配设备即可零秒高清就绪）
    var keepWarmSpec: VirtualDisplaySpec? = nil
    /// 自动记住每个控制端设备上次使用的分辨率/不调整选择（默认 true）
    var rememberLastResolution: Bool?
    var shouldRememberLastResolution: Bool { rememberLastResolution ?? true }
    /// 按控制端设备名记录的上次分辨率选择（不要求设备已在静态列表中）
    var lastUsedByDevice: [String: RememberedDisplayChoice]?
    /// 按控制端设备名保存的命名窗口槽位（如「半屏」「全屏」）
    var savedSlotsByDevice: [String: [NamedDisplaySlot]]?
    /// 菜单栏「临时常用分辨率」自定义快捷规格（为空时使用内置 4 项）
    var customQuickSpecs: [CustomQuickSpec]?
    var effectiveQuickSpecs: [CustomQuickSpec] {
        guard let list = customQuickSpecs, !list.isEmpty else { return CustomQuickSpec.defaults }
        return list
    }
    /// 断线虚拟屏复用宽限期（秒；默认 8，可选 0 / 5 / 8 / 15）
    var disconnectGraceSeconds: Int?
    var effectiveDisconnectGraceSeconds: Int { max(0, disconnectGraceSeconds ?? 8) }
    /// 持续未读到控制端名时，回退使用指定安全桌面规格或最近一次用过的虚拟屏规格（默认 false）
    var fallbackToLastOnUnknown: Bool?
    var shouldFallbackToLastOnUnknown: Bool { fallbackToLastOnUnknown ?? false }
    /// 可选：未识别到控制端设备名时优先使用的独立安全桌面规格（避免误复用上次的竖屏手机规格）
    var unknownDeviceFallbackSpec: VirtualDisplaySpec? = nil
    var effectiveUnknownFallbackSpec: VirtualDisplaySpec? {
        guard let spec = unknownDeviceFallbackSpec, spec.hasValidSize else { return nil }
        return spec
    }
    /// 可选：在菜单栏图标旁显示紧凑当前规格（如 `1080p 2x`），默认关闭保持极简
    var showCompactSpecInMenuBar: Bool? = nil
    var shouldShowCompactSpecInMenuBar: Bool { showCompactSpecInMenuBar ?? false }
    /// 内置窗口尺寸同步 HTTP 服务（默认关闭、默认仅监听 127.0.0.1:18421）
    var windowSyncEnabled: Bool?
    var isWindowSyncEnabled: Bool { windowSyncEnabled ?? false }
    var windowSyncBindAll: Bool?
    var shouldWindowSyncBindAll: Bool { windowSyncBindAll ?? false }
    var windowSyncPort: Int?
    var effectiveWindowSyncPort: Int {
        let p = windowSyncPort ?? 18421
        return (1024...65535).contains(p) ? p : 18421
    }

    /// 统一规范化键名（移除控制符与换行、裁剪首尾空白；不施加长度截断，供兼容历史长键与读写查删统一匹配）
    static func normalizeKey(_ raw: String) -> String {
        stripControlsAndTrim(raw)
    }

    /// 别名规范化比对键：去除控制符与首尾空白、折叠连续空白并忽略大小写（如 `vivo  X Fold6` 与 `vivo x fold6` 等价）
    static func aliasCanonicalKey(_ raw: String) -> String {
        let trimmed = stripControlsAndTrim(raw)
        guard !trimmed.isEmpty else { return "" }
        let collapsed = trimmed.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return collapsed.lowercased()
    }

    /// 解析当前有效的待机常驻虚拟屏配置：优先已绑定的有效设备，其次独立内置/自定义高清规格
    func resolvedKeepWarmConfig() -> DeviceConfig? {
        if let targetName = keepWarmDevice, !targetName.isEmpty,
           let dev = deviceConfig(named: targetName),
           dev.shouldApplyStaticResolution {
            return dev
        }
        if let spec = keepWarmSpec, spec.hasValidSize {
            return spec.toDeviceConfig(defaultName: spec.title)
        }
        return nil
    }

    /// 待机常驻状态可读摘要（未启用返回 nil）
    var keepWarmSummary: String? {
        if let targetName = keepWarmDevice, !targetName.isEmpty,
           let dev = deviceConfig(named: targetName),
           dev.shouldApplyStaticResolution {
            return "\(dev.name) · \(dev.displaySummary)"
        }
        if let spec = keepWarmSpec, spec.hasValidSize {
            return "\(spec.title) · \(spec.displaySummary)"
        }
        return nil
    }

    /// 磁盘既有 v1 配置加载时的无损键平滑迁移：
    /// 1. 绝不因长度限制静默丢弃磁盘上既有的长设备名/记忆/槽位；
    /// 2. 对未规范化键（如 `" PC "` 与 `"PC"`、`" 半屏 "` 与 `"半屏"`）做无损合并规范化，消除读写删分裂。
    func migratedLegacyKeys() -> AppConfig {
        var copy = self

        // 1. devices：先两遍统计每个规范化名对应的不同原始名集合；仅当无其他不同原始名映射到同一规范名时才改写，
        //    确保 `" PC "` 与 `"PC"` 同时存在时绝不会改写重名导致后续保存丢行，且完整保留历史长名设备
        var rawDeviceNamesByNorm: [String: Set<String>] = [:]
        for dev in copy.devices {
            let norm = AppConfig.normalizeKey(dev.name)
            if !norm.isEmpty {
                rawDeviceNamesByNorm[norm, default: []].insert(dev.name)
            }
        }
        copy.devices = copy.devices.map { dev in
            var updated = dev
            let norm = AppConfig.normalizeKey(dev.name)
            if !norm.isEmpty, (rawDeviceNamesByNorm[norm]?.count ?? 0) == 1 {
                updated.name = norm
            }
            if updated.aliases != nil {
                let clean = updated.normalizedAliases
                updated.aliases = clean.isEmpty ? nil : clean
            }
            return updated
        }
        // 同步规范化 keepWarmDevice（仅当唯一映射到已规范化设备名时改写，避免迁移后失配导致被清零）
        if let warm = copy.keepWarmDevice {
            let warmNorm = AppConfig.normalizeKey(warm)
            if !warmNorm.isEmpty,
               (rawDeviceNamesByNorm[warmNorm]?.count ?? 0) == 1,
               rawDeviceNamesByNorm[warmNorm]?.contains(warm) == true {
                copy.keepWarmDevice = warmNorm
            }
        }

        // 2. lastUsedByDevice：合并规范化后相同的旧键（保留较新的 updatedAt），完整保留所有历史长名键
        if let rawMem = copy.lastUsedByDevice {
            var migratedMem: [String: RememberedDisplayChoice] = [:]
            for (rawKey, rawChoice) in rawMem.sorted(by: { $0.key < $1.key }) {
                let norm = AppConfig.normalizeKey(rawKey)
                let targetKey = norm.isEmpty ? rawKey : norm
                var choice = rawChoice
                if let rawSlot = choice.slotName {
                    let normSlot = AppConfig.normalizeKey(rawSlot)
                    choice.slotName = normSlot.isEmpty ? nil : normSlot
                }
                if let existing = migratedMem[targetKey] {
                    // 优先保留规范键本身或更新的记录
                    if rawKey == targetKey && choice.updatedAt >= existing.updatedAt {
                        migratedMem[targetKey] = choice
                    } else if choice.updatedAt > existing.updatedAt {
                        migratedMem[targetKey] = choice
                    }
                } else {
                    migratedMem[targetKey] = choice
                }
            }
            copy.lastUsedByDevice = migratedMem
        }

        // 3. savedSlotsByDevice：合并规范化后相同的设备键与槽位名，绝不因长度丢弃历史槽位
        if let rawSlots = copy.savedSlotsByDevice {
            var migratedSlots: [String: [NamedDisplaySlot]] = [:]
            // 先处理已规范化的键，再合并遗留未规范化键，避免覆盖规范项
            let orderedKeys = rawSlots.keys.sorted { a, b in
                let aClean = (AppConfig.normalizeKey(a) == a)
                let bClean = (AppConfig.normalizeKey(b) == b)
                if aClean != bClean { return aClean }
                return a < b
            }
            for rawKey in orderedKeys {
                guard let list = rawSlots[rawKey] else { continue }
                let normKey = AppConfig.normalizeKey(rawKey)
                let targetKey = normKey.isEmpty ? rawKey : normKey
                var merged = migratedSlots[targetKey] ?? []
                for var slot in list {
                    let normSlot = AppConfig.normalizeKey(slot.name)
                    if !normSlot.isEmpty {
                        slot.name = normSlot
                    }
                    if !merged.contains(where: { $0.name == slot.name || AppConfig.normalizeKey($0.name) == slot.name }) {
                        merged.append(slot)
                    }
                }
                if !merged.isEmpty {
                    migratedSlots[targetKey] = merged
                }
            }
            copy.savedSlotsByDevice = migratedSlots
        }

        return copy
    }

    /// 查找静态设备配置：按「精确名称 → 规范化名称 → aliases 别名匹配」解析到规范主设备
    func deviceConfig(named deviceName: String) -> DeviceConfig? {
        if let exact = devices.first(where: { $0.name == deviceName }) {
            return exact
        }
        let norm = AppConfig.normalizeKey(deviceName)
        guard !norm.isEmpty else { return nil }
        if let normalized = devices.first(where: { $0.name == norm }) {
            return normalized
        }
        if let normMatched = devices.first(where: { AppConfig.normalizeKey($0.name) == norm }) {
            return normMatched
        }
        return devices.first(where: { $0.matchesAlias(deviceName) })
    }

    /// 若 `deviceName` 通过别名（或规范化）命中静态主设备，返回主设备名称；否则返回规范化名称
    func canonicalDeviceName(for deviceName: String) -> String {
        if let matched = deviceConfig(named: deviceName) {
            return matched.name
        }
        let norm = AppConfig.normalizeKey(deviceName)
        return norm.isEmpty ? deviceName : norm
    }

    private func allLookupKeys(for deviceName: String) -> [String] {
        var keys: [String] = [deviceName]
        let norm = AppConfig.normalizeKey(deviceName)
        if !norm.isEmpty && !keys.contains(norm) {
            keys.append(norm)
        }
        if let primary = deviceConfig(named: deviceName) {
            if !keys.contains(primary.name) { keys.append(primary.name) }
            for alias in primary.normalizedAliases where !keys.contains(alias) {
                keys.append(alias)
            }
        }
        return keys
    }

    func rememberedChoice(for deviceName: String) -> RememberedDisplayChoice? {
        guard let map = lastUsedByDevice else { return nil }
        // 若直接命中精确键，且无别名主设备或直接键不早于主设备，则优先返回；若命中别名则协同读取主设备记忆
        let primary = deviceConfig(named: deviceName)
        if let exact = map[deviceName] {
            if let primary, primary.name != deviceName, let primaryChoice = map[primary.name], primaryChoice.updatedAt > exact.updatedAt {
                return primaryChoice
            }
            return exact
        }
        let norm = AppConfig.normalizeKey(deviceName)
        guard !norm.isEmpty else { return nil }
        if let normalized = map[norm] {
            if let primary, primary.name != norm, let primaryChoice = map[primary.name], primaryChoice.updatedAt > normalized.updatedAt {
                return primaryChoice
            }
            return normalized
        }
        if let primary {
            if let primaryExact = map[primary.name] { return primaryExact }
            let primaryNorm = AppConfig.normalizeKey(primary.name)
            if let primaryNormChoice = map[primaryNorm] { return primaryNormChoice }
        }
        let aliasKeys = Set(allLookupKeys(for: deviceName).map { AppConfig.aliasCanonicalKey($0) })
        return map
            .filter {
                let kNorm = AppConfig.normalizeKey($0.key)
                if kNorm == norm { return true }
                let kAlias = AppConfig.aliasCanonicalKey($0.key)
                return !kAlias.isEmpty && aliasKeys.contains(kAlias)
            }
            .max { $0.value.updatedAt < $1.value.updatedAt }?
            .value
    }

    func savedSlots(for deviceName: String) -> [NamedDisplaySlot] {
        guard let map = savedSlotsByDevice else { return [] }
        let norm = AppConfig.normalizeKey(deviceName)
        guard !norm.isEmpty else { return map[deviceName] ?? [] }
        let primaryName = deviceConfig(named: deviceName)?.name
        let primaryNorm = primaryName.map { AppConfig.normalizeKey($0) }
        let aliasKeys = Set(allLookupKeys(for: deviceName).map { AppConfig.aliasCanonicalKey($0) })
        // 优先匹配精确原始键，再按主设备名、规范化键与别名依次补齐并按规范化槽位名去重
        var merged: [NamedDisplaySlot] = []
        let matchedKeys = map.keys
            .filter { key in
                if key == deviceName || key == norm || AppConfig.normalizeKey(key) == norm { return true }
                if let primaryName, key == primaryName { return true }
                if let primaryNorm, !primaryNorm.isEmpty, AppConfig.normalizeKey(key) == primaryNorm { return true }
                let kAlias = AppConfig.aliasCanonicalKey(key)
                return !kAlias.isEmpty && aliasKeys.contains(kAlias)
            }
            .sorted { a, b in
                let aExact = (a == deviceName)
                let bExact = (b == deviceName)
                if aExact != bExact { return aExact }
                let aPrimary = (primaryName != nil && a == primaryName)
                let bPrimary = (primaryName != nil && b == primaryName)
                if aPrimary != bPrimary { return aPrimary }
                let aClean = (a == norm)
                let bClean = (b == norm)
                if aClean != bClean { return aClean }
                return a < b
            }
        for key in matchedKeys {
            for slot in map[key] ?? [] {
                let sNorm = AppConfig.normalizeKey(slot.name)
                if !merged.contains(where: { $0.name == slot.name || (!sNorm.isEmpty && AppConfig.normalizeKey($0.name) == sNorm) }) {
                    merged.append(slot)
                }
            }
        }
        return merged
    }

    /// 查找最近一次被使用过的有效自定义规格（用于未知控制端容错回退）
    func mostRecentCustomChoice() -> (deviceName: String, choice: RememberedDisplayChoice)? {
        guard let map = lastUsedByDevice else { return nil }
        return map
            .filter { $0.value.hasValidSize }
            .max { $0.value.updatedAt < $1.value.updatedAt }
            .map { ($0.key, $0.value) }
    }

    static let maxDeviceNameLength = 64
    static let maxSlotNameLength = 32
    static let maxSlotsPerDevice = 16
    static let maxTrackedDevices = 64

    /// 剥离控制字符与换行符并裁剪首尾空白（供统一校验与纯展示标签清洗复用）
    private static func stripControlsAndTrim(_ raw: String) -> String {
        let strippedScalars = raw.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && !CharacterSet.newlines.contains(scalar)
        }
        return String(String.UnicodeScalarView(strippedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 清洗并严格校验外部输入的设备名/槽位名：
    /// 剥离控制字符与换行符并裁剪首尾空白；为空返回 `.empty`，超过 `maxLength` 显式拒绝 `.tooLong`（绝不静默截断覆写同前缀键）。
    static func validateLabel(_ raw: String?, maxLength: Int) -> Result<String, InputLabelValidationError> {
        guard let raw, maxLength > 0 else { return .failure(.empty) }
        let cleaned = stripControlsAndTrim(raw)
        guard !cleaned.isEmpty else { return .failure(.empty) }
        guard cleaned.count <= maxLength else {
            return .failure(.tooLong(maxLength: maxLength))
        }
        return .success(cleaned)
    }

    static func validateDeviceName(_ raw: String?) -> Result<String, InputLabelValidationError> {
        validateLabel(raw, maxLength: maxDeviceNameLength)
    }

    static func validateSlotName(_ raw: String?) -> Result<String, InputLabelValidationError> {
        validateLabel(raw, maxLength: maxSlotNameLength)
    }

    static func sanitizeDeviceName(_ raw: String?) -> String? {
        if case .success(let clean) = validateDeviceName(raw) { return clean }
        return nil
    }

    static func sanitizeSlotName(_ raw: String?) -> String? {
        if case .success(let clean) = validateSlotName(raw) { return clean }
        return nil
    }

    static func cleanDisplayLabel(_ raw: String, fallback: String) -> String {
        let cleaned = stripControlsAndTrim(raw)
        return cleaned.isEmpty ? fallback : cleaned
    }

    @discardableResult
    mutating func recordChoice(_ choice: RememberedDisplayChoice, for deviceName: String) -> Bool {
        guard let rawClean = AppConfig.sanitizeDeviceName(deviceName) else { return false }
        // 若传入的是已绑定别名，归并写入到主设备名，防止同一台物理设备因别名分裂为两条记忆
        let resolvedName: String
        if let primary = deviceConfig(named: rawClean), primary.matchesAlias(rawClean) {
            resolvedName = AppConfig.sanitizeDeviceName(primary.name) ?? rawClean
        } else {
            resolvedName = rawClean
        }
        let cleanDevice = resolvedName
        var cleanChoice = choice
        if let rawSlot = choice.slotName {
            switch AppConfig.validateSlotName(rawSlot) {
            case .success(let cleanSlot):
                cleanChoice.slotName = cleanSlot
            case .failure(.empty):
                cleanChoice.slotName = nil
            case .failure(.tooLong):
                return false
            }
        }
        cleanChoice.label = AppConfig.cleanDisplayLabel(choice.label, fallback: choice.mode == .noAdjust ? "本机屏幕（不调整）" : "窗口适配")
        var map = lastUsedByDevice ?? [:]
        // 清理与 cleanDevice 规范化等价的遗留键（以及指向该主设备的别名键），杜绝分裂
        let aliasKeys = Set(allLookupKeys(for: cleanDevice).map { AppConfig.aliasCanonicalKey($0) })
        for legacyKey in map.keys where legacyKey != cleanDevice {
            let normMatch = AppConfig.normalizeKey(legacyKey) == cleanDevice
            let aliasMatch = (cleanDevice != rawClean) && aliasKeys.contains(AppConfig.aliasCanonicalKey(legacyKey))
            if normMatch || aliasMatch {
                map.removeValue(forKey: legacyKey)
            }
        }
        if map[cleanDevice] == nil && map.count >= AppConfig.maxTrackedDevices {
            while map.count >= AppConfig.maxTrackedDevices {
                guard let oldestKey = map.min(by: {
                    if $0.value.updatedAt != $1.value.updatedAt {
                        return $0.value.updatedAt < $1.value.updatedAt
                    }
                    return $0.key < $1.key
                })?.key else { break }
                map.removeValue(forKey: oldestKey)
            }
        }
        map[cleanDevice] = cleanChoice
        lastUsedByDevice = map
        return true
    }

    @discardableResult
    mutating func forgetRememberedChoice(for deviceName: String) -> Bool {
        guard var map = lastUsedByDevice else { return false }
        let norm = AppConfig.normalizeKey(deviceName)
        let primary = deviceConfig(named: deviceName)
        let aliasKeys = Set(allLookupKeys(for: deviceName).map { AppConfig.aliasCanonicalKey($0) })
        let matchingKeys = map.keys.filter { key in
            if key == deviceName || (!norm.isEmpty && (key == norm || AppConfig.normalizeKey(key) == norm)) {
                return true
            }
            if let primary, key == primary.name {
                return true
            }
            let kAlias = AppConfig.aliasCanonicalKey(key)
            return primary != nil && !kAlias.isEmpty && aliasKeys.contains(kAlias)
        }
        guard !matchingKeys.isEmpty else { return false }
        for k in matchingKeys {
            map.removeValue(forKey: k)
        }
        lastUsedByDevice = map
        return true
    }

    mutating func upsertSlotWithResult(_ slot: NamedDisplaySlot, for deviceName: String) -> Result<NamedDisplaySlot, SlotSaveError> {
        let rawCleanDevice: String
        switch AppConfig.validateDeviceName(deviceName) {
        case .success(let d): rawCleanDevice = d
        case .failure(let err): return .failure(.invalidDeviceName(err))
        }
        let cleanDevice: String
        if let primary = deviceConfig(named: rawCleanDevice), primary.matchesAlias(rawCleanDevice) {
            cleanDevice = AppConfig.sanitizeDeviceName(primary.name) ?? rawCleanDevice
        } else {
            cleanDevice = rawCleanDevice
        }
        let cleanSlot: String
        switch AppConfig.validateSlotName(slot.name) {
        case .success(let s): cleanSlot = s
        case .failure(let err): return .failure(.invalidSlotName(err))
        }
        guard DeviceConfig.validSize.contains(slot.width),
              DeviceConfig.validSize.contains(slot.height) else {
            return .failure(.invalidSize)
        }
        let normalized = NamedDisplaySlot(
            name: cleanSlot,
            width: slot.effectivePixels.width,
            height: slot.effectivePixels.height,
            hiDPI: slot.hiDPI
        )
        var map = savedSlotsByDevice ?? [:]

        // 合并与 cleanDevice 规范化等价的遗留键（如 `" PC "` 与 `"PC"`），并按规范化槽位名去重
        let legacyKeys = map.keys
            .filter { $0 != cleanDevice && AppConfig.normalizeKey($0) == cleanDevice }
            .sorted()
        var list = map[cleanDevice] ?? []
        for legacyKey in legacyKeys {
            for item in map.removeValue(forKey: legacyKey) ?? [] {
                let itemNorm = AppConfig.normalizeKey(item.name)
                if !list.contains(where: { $0.name == item.name || (!itemNorm.isEmpty && AppConfig.normalizeKey($0.name) == itemNorm) }) {
                    list.append(item)
                }
            }
        }

        if map[cleanDevice] == nil && list.isEmpty && map.count >= AppConfig.maxTrackedDevices {
            return .failure(.deviceLimitReached(max: AppConfig.maxTrackedDevices))
        }

        // 按规范化槽位名匹配已有项（优先精确键）：满 16 槽更新既有遗留未规范化槽位（如 `" 槽位1 "` -> `"槽位1"`）原地覆盖，绝不误判为第 17 槽
        if let idx = list.firstIndex(where: { $0.name == cleanSlot })
            ?? list.firstIndex(where: { AppConfig.normalizeKey($0.name) == cleanSlot }) {
            list[idx] = normalized
        } else {
            guard list.count < AppConfig.maxSlotsPerDevice else {
                return .failure(.slotLimitReached(max: AppConfig.maxSlotsPerDevice))
            }
            list.append(normalized)
        }
        map[cleanDevice] = list
        savedSlotsByDevice = map
        return .success(normalized)
    }

    @discardableResult
    mutating func upsertSlot(_ slot: NamedDisplaySlot, for deviceName: String) -> Bool {
        if case .success = upsertSlotWithResult(slot, for: deviceName) {
            return true
        }
        return false
    }

    @discardableResult
    mutating func removeSlot(named slotName: String, for deviceName: String) -> Bool {
        guard var map = savedSlotsByDevice else { return false }
        let normDev = AppConfig.normalizeKey(deviceName)
        let normSlot = AppConfig.normalizeKey(slotName)
        let primary = deviceConfig(named: deviceName)
        let aliasKeys = Set(allLookupKeys(for: deviceName).map { AppConfig.aliasCanonicalKey($0) })
        let matchingDeviceKeys = map.keys.filter { key in
            if key == deviceName || (!normDev.isEmpty && (key == normDev || AppConfig.normalizeKey(key) == normDev)) {
                return true
            }
            if let primary, key == primary.name { return true }
            let kAlias = AppConfig.aliasCanonicalKey(key)
            return primary != nil && !kAlias.isEmpty && aliasKeys.contains(kAlias)
        }
        var removedAny = false
        for key in matchingDeviceKeys {
            guard var list = map[key] else { continue }
            let before = list.count
            list.removeAll { item in
                item.name == slotName || (!normSlot.isEmpty && (item.name == normSlot || AppConfig.normalizeKey(item.name) == normSlot))
            }
            if list.count != before {
                removedAny = true
                if list.isEmpty {
                    map.removeValue(forKey: key)
                } else {
                    map[key] = list
                }
            }
        }
        if removedAny {
            savedSlotsByDevice = map
        }
        return removedAny
    }

    /// 统一校验并执行窗口适配持久化：
    /// 1. 显式提供的超长/非法 `device` 或 `slotName` 直接拒绝（绝不静默截断覆写）；
    /// 2. 明确区分「命名槽位保存」与「记住最近分辨率」：请求保存命名槽位时若因 16 槽位上限/设备上限/非法名被拒绝，
    ///    返回 `ok: false, saved: false` 且不写入部分状态，避免校准器或客户端误报成功。
    mutating func applyWindowFitPersistence(
        device: String?,
        fallbackController: String?,
        width: Int,
        height: Int,
        hiDPI: Bool,
        save: Bool,
        slotName: String?
    ) -> WindowFitSaveOutcome {
        let alignedW = width & ~1
        let alignedH = height & ~1

        let targetDevice: String?
        if let rawDev = device, !rawDev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch AppConfig.validateDeviceName(rawDev) {
            case .success(let clean):
                targetDevice = clean
            case .failure(.tooLong(let max)):
                return WindowFitSaveOutcome(
                    ok: false, saved: false, device: nil, slotName: nil,
                    errorCode: .deviceNameTooLong,
                    errorMessage: "设备名称不能超过 \(max) 个字符"
                )
            case .failure(.empty):
                return WindowFitSaveOutcome(
                    ok: false, saved: false, device: nil, slotName: nil,
                    errorCode: .invalidDeviceName,
                    errorMessage: "设备名称包含无效控制字符"
                )
            }
        } else {
            targetDevice = AppConfig.sanitizeDeviceName(fallbackController)
        }

        let effectiveSlot: String?
        if let rawSlot = slotName, !rawSlot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch AppConfig.validateSlotName(rawSlot) {
            case .success(let clean):
                effectiveSlot = clean
            case .failure(.tooLong(let max)):
                return WindowFitSaveOutcome(
                    ok: false, saved: false, device: targetDevice, slotName: nil,
                    errorCode: .slotNameTooLong,
                    errorMessage: "槽位名称不能超过 \(max) 个字符"
                )
            case .failure(.empty):
                return WindowFitSaveOutcome(
                    ok: false, saved: false, device: targetDevice, slotName: nil,
                    errorCode: .invalidSlotName,
                    errorMessage: "槽位名称包含无效控制字符"
                )
            }
        } else {
            effectiveSlot = nil
        }

        guard DeviceConfig.validSize.contains(width),
              DeviceConfig.validSize.contains(height),
              DeviceConfig.validSize.contains(alignedW),
              DeviceConfig.validSize.contains(alignedH) else {
            return WindowFitSaveOutcome(
                ok: false, saved: false, device: targetDevice, slotName: effectiveSlot,
                errorCode: .invalidSize,
                errorMessage: "分辨率超出有效范围（\(DeviceConfig.validSize.lowerBound)...\(DeviceConfig.validSize.upperBound)）"
            )
        }

        guard save else {
            return WindowFitSaveOutcome(ok: true, saved: false, device: targetDevice, slotName: effectiveSlot, errorCode: nil, errorMessage: nil)
        }

        if let sName = effectiveSlot {
            guard let devName = targetDevice else {
                return WindowFitSaveOutcome(
                    ok: false, saved: false, device: nil, slotName: sName,
                    errorCode: .deviceRequiredForSave,
                    errorMessage: "未识别到控制端设备名，无法保存命名槽位「\(sName)」"
                )
            }
            let slotResult = upsertSlotWithResult(
                NamedDisplaySlot(name: sName, width: alignedW, height: alignedH, hiDPI: hiDPI),
                for: devName
            )
            switch slotResult {
            case .success(let savedSlot):
                let didRemember: Bool
                if shouldRememberLastResolution {
                    didRemember = recordChoice(
                        .custom(width: alignedW, height: alignedH, hiDPI: hiDPI, label: savedSlot.name, slotName: savedSlot.name),
                        for: devName
                    )
                } else {
                    didRemember = false
                }
                return WindowFitSaveOutcome(
                    ok: true, saved: true, remembered: didRemember,
                    device: devName, slotName: savedSlot.name, errorCode: nil, errorMessage: nil
                )
            case .failure(.slotLimitReached(let max)):
                return WindowFitSaveOutcome(
                    ok: false, saved: false, device: devName, slotName: sName,
                    errorCode: .slotLimitReached,
                    errorMessage: "该设备已达到命名槽位上限（最多 \(max) 个），无法保存「\(sName)」"
                )
            case .failure(.deviceLimitReached(let max)):
                return WindowFitSaveOutcome(
                    ok: false, saved: false, device: devName, slotName: sName,
                    errorCode: .deviceLimitReached,
                    errorMessage: "已保存槽位的设备数已达上限（最多 \(max) 台），无法保存「\(sName)」"
                )
            case .failure:
                return WindowFitSaveOutcome(
                    ok: false, saved: false, device: devName, slotName: sName,
                    errorCode: .invalidSize,
                    errorMessage: "保存命名槽位失败"
                )
            }
        }

        guard let devName = targetDevice else {
            return WindowFitSaveOutcome(
                ok: true, saved: false, device: nil, slotName: nil,
                errorCode: nil,
                errorMessage: "已应用当前尺寸（未识别到控制端设备名，暂仅本次生效）"
            )
        }
        guard shouldRememberLastResolution else {
            return WindowFitSaveOutcome(
                ok: true, saved: false, device: devName, slotName: nil,
                errorCode: nil,
                errorMessage: "已应用当前尺寸（已关闭自动记住分辨率，暂仅本次生效）"
            )
        }
        let recorded = recordChoice(
            .custom(width: alignedW, height: alignedH, hiDPI: hiDPI, label: "窗口适配", slotName: nil),
            for: devName
        )
        return WindowFitSaveOutcome(ok: true, saved: recorded, remembered: recorded, device: devName, slotName: nil, errorCode: nil, errorMessage: nil)
    }

    /// 同步清理因设备列表变更/导入而失效的 keepWarmDevice，确保不留悬空引用
    private mutating func pruneStaleKeepWarmDevice() {
        guard let warm = keepWarmDevice, !warm.isEmpty else { return }
        let stillValid = devices.contains {
            $0.name == warm && $0.shouldApplyStaticResolution
        }
        if !stillValid {
            keepWarmDevice = nil
        }
    }

    /// 按行增量合并 UI 编辑过的脏设备行到最新 `devices` 中（绝不用窗口旧快照整表覆盖 `devices`）：
    /// 完整保留外部并发写入（如菜单栏一键保存）的其他设备；非法半途尺寸回退保留既有记录，不写入非法值也不误清 `keepWarmDevice`。
    @discardableResult
    mutating func mergeEditedDeviceRows(_ dirtyRows: [DeviceConfig]) -> Bool {
        !mergeEditedDeviceRows(dirtyRows, clearRememberedForEdited: false).isEmpty
    }

    /// 按行增量合并 UI 编辑过的脏设备行，返回实际发生变更的设备名集合；
    /// 当 `clearRememberedForEdited == true` 时，同步清除已修改设备的旧 `lastUsedByDevice` 记忆，
    /// 防止旧的临时切屏记忆在后台静默覆盖用户刚刚亲手保存的默认配置。
    @discardableResult
    mutating func mergeEditedDeviceRows(
        _ dirtyRows: [DeviceConfig],
        clearRememberedForEdited: Bool
    ) -> Set<String> {
        guard !dirtyRows.isEmpty else { return [] }
        var changedNames: Set<String> = []
        for row in dirtyRows {
            if let idx = devices.firstIndex(where: { $0.name == row.name }) {
                let resolved = row.isRowValidForSave ? row : devices[idx]
                if resolved != devices[idx] {
                    devices[idx] = resolved
                    changedNames.insert(resolved.name)
                }
            } else {
                let resolved: DeviceConfig
                if row.isRowValidForSave {
                    resolved = row
                } else {
                    var cleared = row
                    cleared.width = 0
                    cleared.height = 0
                    resolved = cleared
                }
                devices.append(resolved)
                changedNames.insert(resolved.name)
            }
        }
        if clearRememberedForEdited && !changedNames.isEmpty {
            for name in changedNames {
                _ = forgetRememberedChoice(for: name)
            }
        }
        if !changedNames.isEmpty {
            pruneStaleKeepWarmDevice()
        }
        return changedNames
    }

    /// 将设备的「上次记忆」写回静态默认配置并清除冲突记忆条目
    @discardableResult
    mutating func applyRememberedAsStaticDefault(for deviceName: String) -> Bool {
        guard let choice = rememberedChoice(for: deviceName) else { return false }
        let idx: Int
        if let exact = devices.firstIndex(where: { $0.name == deviceName }) {
            idx = exact
        } else {
            let norm = AppConfig.normalizeKey(deviceName)
            guard !norm.isEmpty,
                  let matched = devices.firstIndex(where: { $0.name == norm || AppConfig.normalizeKey($0.name) == norm }) else {
                return false
            }
            idx = matched
        }
        switch choice.mode {
        case .noAdjust:
            if devices[idx].uuComputer == nil {
                devices[idx].uuComputer = (devices[idx].kind == .computer)
            }
            devices[idx].customEnabled = false
        case .custom:
            guard choice.hasValidSize else { return false }
            let ep = choice.effectivePixels
            devices[idx].customEnabled = true
            devices[idx].width = ep.width
            devices[idx].height = ep.height
            devices[idx].hiDPI = choice.hiDPI
        }
        _ = forgetRememberedChoice(for: deviceName)
        pruneStaleKeepWarmDevice()
        return true
    }

    /// 将完整设备列表（如从 UU「全部设备」刷新）合并写入配置，并同步清理已失效的 keepWarmDevice；返回是否发生实际变更
    @discardableResult
    mutating func applyEditedDevices(_ edited: [DeviceConfig]) -> Bool {
        var changed = false
        let merged = ConfigStore.mergeValidDevices(edited: edited, previous: devices)
        if merged != devices {
            devices = merged
            changed = true
        }
        if changed {
            pruneStaleKeepWarmDevice()
        }
        return changed
    }

    /// 将未知连入名 `alias` 绑定为已有主设备 `targetName` 的别名：
    /// - 严格防自指/循环（禁止把其他已有主设备名绑成别名）
    /// - 自动去重并清理旧归属设备上的同名别名
    /// - 清理该别名下可能残留的冲突记忆，确保立刻沿用目标主设备配置
    @discardableResult
    mutating func bindAlias(_ alias: String, toDeviceNamed targetName: String) -> Bool {
        guard case .success(let cleanAlias) = AppConfig.validateDeviceName(alias) else {
            return false
        }
        let aliasKey = AppConfig.aliasCanonicalKey(cleanAlias)
        guard !aliasKey.isEmpty else { return false }

        let targetNorm = AppConfig.normalizeKey(targetName)
        guard let targetIdx = devices.firstIndex(where: {
            $0.name == targetName || (!targetNorm.isEmpty && AppConfig.normalizeKey($0.name) == targetNorm)
        }) else {
            return false
        }

        // 防自指与防循环：禁止把目标自身或任意已有主设备名作为别名绑定
        if devices.contains(where: { AppConfig.aliasCanonicalKey($0.name) == aliasKey }) {
            return false
        }

        // 清理旧别名归属（保证同一别名只属于唯一一台主设备）
        for idx in devices.indices where idx != targetIdx {
            guard let existing = devices[idx].aliases, !existing.isEmpty else { continue }
            let filtered = existing.filter { AppConfig.aliasCanonicalKey($0) != aliasKey }
            if filtered.count != existing.count {
                devices[idx].aliases = filtered.isEmpty ? nil : filtered
            }
        }

        // 目标设备内部去重并追加
        var nextAliases = devices[targetIdx].normalizedAliases.filter {
            AppConfig.aliasCanonicalKey($0) != aliasKey
        }
        nextAliases.append(cleanAlias)
        devices[targetIdx].aliases = nextAliases

        // 合并该别名下可能存在的槽位至目标主设备（不超上限时保留），并清除别名独立记忆避免反向盖过主设备
        let primaryName = devices[targetIdx].name
        if var slotsMap = savedSlotsByDevice {
            let aliasSlotKeys = slotsMap.keys.filter {
                $0 != primaryName && AppConfig.aliasCanonicalKey($0) == aliasKey
            }
            for k in aliasSlotKeys {
                let items = slotsMap.removeValue(forKey: k) ?? []
                savedSlotsByDevice = slotsMap
                for item in items {
                    _ = upsertSlot(item, for: primaryName)
                }
                slotsMap = savedSlotsByDevice ?? [:]
            }
        }
        if var memMap = lastUsedByDevice {
            let aliasMemKeys = memMap.keys.filter {
                $0 != primaryName && AppConfig.aliasCanonicalKey($0) == aliasKey
            }
            for k in aliasMemKeys {
                memMap.removeValue(forKey: k)
            }
            lastUsedByDevice = memMap
        }
        return true
    }

    /// 从指定设备移除单条别名
    @discardableResult
    mutating func removeAlias(_ alias: String, fromDeviceNamed targetName: String) -> Bool {
        let aliasKey = AppConfig.aliasCanonicalKey(alias)
        guard !aliasKey.isEmpty else { return false }
        let targetNorm = AppConfig.normalizeKey(targetName)
        guard let targetIdx = devices.firstIndex(where: {
            $0.name == targetName || (!targetNorm.isEmpty && AppConfig.normalizeKey($0.name) == targetNorm)
        }) else {
            return false
        }
        guard let existing = devices[targetIdx].aliases, !existing.isEmpty else { return false }
        let filtered = existing.filter { AppConfig.aliasCanonicalKey($0) != aliasKey }
        guard filtered.count != existing.count else { return false }
        devices[targetIdx].aliases = filtered.isEmpty ? nil : filtered
        return true
    }

    /// 已知设备一键回写当前生效规格为静态默认（支持通过别名命中主设备），并清理冲突记忆使默认配置立刻成为唯一真相
    @discardableResult
    mutating func updateStaticSpecToCurrent(width: Int, height: Int, hiDPI: Bool, for deviceName: String) -> Bool {
        guard DeviceConfig.validSize.contains(width),
              DeviceConfig.validSize.contains(height) else {
            return false
        }
        guard let matched = deviceConfig(named: deviceName),
              let idx = devices.firstIndex(where: { $0.name == matched.name }) else {
            return false
        }
        let ep = hiDPI ? (width & ~1, height & ~1) : (width, height)
        devices[idx].width = ep.0
        devices[idx].height = ep.1
        devices[idx].hiDPI = hiDPI
        devices[idx].customEnabled = true
        _ = forgetRememberedChoice(for: matched.name)
        _ = forgetRememberedChoice(for: deviceName)
        pruneStaleKeepWarmDevice()
        return true
    }

    /// 将指定设备的当前活跃虚拟屏规格写入静态设备列表并按设置同步记忆（优先精确匹配已有设备键）
    mutating func saveCurrentSpec(width: Int, height: Int, hiDPI: Bool, for deviceName: String) -> Bool {
        guard DeviceConfig.validSize.contains(width),
              DeviceConfig.validSize.contains(height) else {
            return false
        }
        let targetName: String
        if let idx = devices.firstIndex(where: { $0.name == deviceName }) {
            devices[idx].width = width
            devices[idx].height = height
            devices[idx].hiDPI = hiDPI
            devices[idx].customEnabled = true
            targetName = deviceName
        } else {
            guard case .success(let clean) = AppConfig.validateDeviceName(deviceName) else {
                return false
            }
            if let idx = devices.firstIndex(where: { $0.name == clean }) {
                devices[idx].width = width
                devices[idx].height = height
                devices[idx].hiDPI = hiDPI
                devices[idx].customEnabled = true
            } else {
                guard devices.count < AppConfig.maxTrackedDevices else { return false }
                let guessedKind = Presets.guessKind(name: clean, isComputerGroup: false)
                devices.append(DeviceConfig(
                    name: clean,
                    kind: guessedKind,
                    width: width,
                    height: height,
                    hiDPI: hiDPI,
                    customEnabled: true
                ))
            }
            targetName = clean
        }
        if shouldRememberLastResolution {
            _ = recordChoice(.custom(width: width, height: height, hiDPI: hiDPI, label: targetName), for: targetName)
        }
        return true
    }

    func exportPortableProfile(now: Date = Date()) -> PortableProfile {
        PortableProfile(
            schemaVersion: 1,
            exportedAt: now,
            devices: devices,
            lastUsedByDevice: lastUsedByDevice ?? [:],
            savedSlotsByDevice: savedSlotsByDevice ?? [:],
            customQuickSpecs: effectiveQuickSpecs
        )
    }

    /// 仅覆盖设备与记忆类便携配置（先经 schemaVersion 校验与去重清洗），绝不改动本机硬件策略与服务开关；
    /// 同步清理因导入而失效的 keepWarmDevice，确保不留悬空引用。
    mutating func applyPortableProfile(_ profile: PortableProfile) throws {
        let clean = try profile.sanitized()
        devices = clean.devices
        lastUsedByDevice = clean.lastUsedByDevice
        savedSlotsByDevice = clean.savedSlotsByDevice
        if !clean.customQuickSpecs.isEmpty {
            customQuickSpecs = clean.customQuickSpecs
        }
        pruneStaleKeepWarmDevice()
    }
}

// MARK: - 纯分辨率匹配优先级解析与断线宽限状态机（纯函数，便于单元测试）

enum ResolutionSource: String, Equatable {
    case sessionOverride
    case rememberedLastUsed
    case staticDeviceConfig
    case fallbackConfiguredSpec
    case fallbackMostRecent
}

enum ResolvedDisplayPlan: Equatable {
    case useConfig(DeviceConfig, source: ResolutionSource)
    case noAdjust(reason: String)
}

enum DisplayResolutionResolver {
    /// 优先级：当前会话显式操作 → lastUsedByDevice[controllerName/主设备]（开启记忆时）→ devices 静态配置（含别名）→ 未知设备独立安全兜底/最近一次（开启容错时）→ 不调整
    static func resolve(
        controllerName: String?,
        config: AppConfig,
        sessionOverride: DeviceConfig?,
        sessionNoAdjust: Bool,
        allowUnknownFallback: Bool = false
    ) -> ResolvedDisplayPlan {
        if sessionNoAdjust {
            return .noAdjust(reason: "当前会话已选「本机屏幕 / 不调整」")
        }
        if let override = sessionOverride, override.hasSize {
            return .useConfig(override, source: .sessionOverride)
        }

        if let name = controllerName {
            let staticCfg = config.deviceConfig(named: name)
            let canonicalName = staticCfg?.name ?? name
            if config.shouldRememberLastResolution, let remembered = config.rememberedChoice(for: name) {
                switch remembered.mode {
                case .noAdjust:
                    return .noAdjust(reason: "已记住「\(canonicalName)」使用本机屏幕（不调整）")
                case .custom:
                    let existingKind = staticCfg?.kind ?? .tablet
                    if let cfg = remembered.toDeviceConfig(deviceName: canonicalName, kind: existingKind) {
                        return .useConfig(cfg, source: .rememberedLastUsed)
                    }
                }
            }

            if let staticCfg {
                if staticCfg.shouldApplyStaticResolution {
                    return .useConfig(staticCfg, source: .staticDeviceConfig)
                }
                return .noAdjust(reason: "该设备已设为「不指定分辨率」")
            }

            return .noAdjust(reason: "「\(name)」不在设备列表且暂无历史记忆")
        }

        if allowUnknownFallback && config.shouldFallbackToLastOnUnknown {
            if let fallbackSpec = config.effectiveUnknownFallbackSpec {
                return .useConfig(
                    fallbackSpec.toDeviceConfig(defaultName: "未识别设备兜底"),
                    source: .fallbackConfiguredSpec
                )
            }
            if let recent = config.mostRecentCustomChoice(),
               let cfg = recent.choice.toDeviceConfig(deviceName: recent.deviceName) {
                return .useConfig(cfg, source: .fallbackMostRecent)
            }
        }

        return .noAdjust(reason: "正在或未能读取控制端设备名")
    }
}

/// 断线虚拟屏复用宽限期状态机（显式枚举状态，从类型层面消除 active 与 retainedConfig/expiresAt 撕裂）
struct DisconnectGraceState: Equatable {
    enum PhaseKind: Equatable { case idle, awaitingReconnect }

    enum Phase: Equatable {
        case idle
        case awaitingReconnect(deviceName: String?, config: DeviceConfig, expiresAt: Date)

        var kind: PhaseKind {
            switch self {
            case .idle: return .idle
            case .awaitingReconnect: return .awaitingReconnect
            }
        }
    }

    private(set) var phase: Phase = .idle

    var active: Bool { phase != .idle }
    var expiresAt: Date? {
        if case .awaitingReconnect(_, _, let exp) = phase { return exp }
        return nil
    }
    var deviceName: String? {
        if case .awaitingReconnect(let name, _, _) = phase { return name }
        return nil
    }
    var retainedConfig: DeviceConfig? {
        if case .awaitingReconnect(_, let cfg, _) = phase { return cfg }
        return nil
    }

    enum ReconnectOutcome: Equatable {
        case none
        case reuseExisting(DeviceConfig)
        case cancelAndSwitch
    }

    static func canTransition(from: PhaseKind, to: PhaseKind) -> Bool {
        switch (from, to) {
        case (.idle, .idle),
             (.idle, .awaitingReconnect),
             (.awaitingReconnect, .idle):
            return true
        default:
            return false
        }
    }

    private mutating func transition(to next: Phase) {
        precondition(
            Self.canTransition(from: phase.kind, to: next.kind),
            "Invalid DisconnectGraceState transition: \(phase.kind) -> \(next.kind)"
        )
        phase = next
    }

    mutating func begin(deviceName: String?, config: DeviceConfig?, graceSeconds: Int, now: Date) -> Bool {
        if phase != .idle {
            transition(to: .idle)
        }
        guard graceSeconds > 0, let config else {
            return false
        }
        transition(to: .awaitingReconnect(
            deviceName: deviceName,
            config: config,
            expiresAt: now.addingTimeInterval(TimeInterval(graceSeconds))
        ))
        return true
    }

    mutating func handleReconnect(resolvedConfig: DeviceConfig?) -> ReconnectOutcome {
        guard case .awaitingReconnect(_, let kept, _) = phase else { return .none }
        transition(to: .idle)
        if let target = resolvedConfig {
            let a = kept.effectivePixels
            let b = target.effectivePixels
            if a.width == b.width && a.height == b.height && kept.hiDPI == target.hiDPI {
                return .reuseExisting(kept)
            }
        }
        return .cancelAndSwitch
    }

    mutating func checkExpired(now: Date) -> Bool {
        guard case .awaitingReconnect(_, _, let exp) = phase else { return false }
        if now >= exp {
            transition(to: .idle)
            return true
        }
        return false
    }

    mutating func cancel() {
        transition(to: .idle)
    }
}

final class ConfigStore {
    static let shared = ConfigStore()

    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("UUDisplay", isDirectory: true)
    private let url: URL
    private let lock = NSLock()
    private var _config: AppConfig
    private var _lastSaveError: String?
    private var _loadError: String?
    private var _corruptBackupURL: URL?

    var lastSaveError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastSaveError
    }

    var loadError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _loadError
    }

    var corruptBackupURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return _corruptBackupURL
    }

    /// 只读快照访问：所有写入强制经由单锁原子 `update` / `updateIf` / `tryUpdate`，从类型层面杜绝非原子 RMW 竞争与静默丢错
    var config: AppConfig {
        lock.lock()
        defer { lock.unlock() }
        return _config
    }

    /// 原子读改写更新（可抛出落盘失败错误）：
    /// 在单次加锁内完成读取、修改与变更时原子落盘；若落盘失败自动回滚内存状态为写入前快照，杜绝内存与磁盘状态分裂。
    /// 注意：mutate 闭包内禁止再次访问 `ConfigStore.shared` / `self.config`，避免非递归锁重入死锁。
    @discardableResult
    func tryUpdate<T>(_ mutate: (inout AppConfig) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        _lastSaveError = nil
        let previous = _config
        var next = previous
        let result = try mutate(&next)
        if next != previous {
            do {
                try saveLocked(next)
                _config = next
                _lastSaveError = nil
            } catch {
                _config = previous
                _lastSaveError = error.localizedDescription
                throw ConfigStoreError.persistFailed(error.localizedDescription)
            }
        }
        return result
    }

    /// 非抛出原子更新：返回 true 表示成功（已落盘或无变更）；落盘失败时回滚内存状态、记录 `lastSaveError` 并明确返回 false。
    @discardableResult
    func update(_ mutate: (inout AppConfig) -> Void) -> Bool {
        do {
            try tryUpdate(mutate)
            return true
        } catch {
            return false
        }
    }

    /// 带条件返回值的原子更新：仅当 mutate 返回 true 且落盘成功（或无变更）时返回 true；
    /// 若落盘失败触发内存回滚，一律返回 false，绝不向调用方误报成功。
    @discardableResult
    func updateIf(_ mutate: (inout AppConfig) -> Bool) -> Bool {
        do {
            return try tryUpdate(mutate)
        } catch {
            return false
        }
    }

    var isConfigured: Bool { !config.devices.isEmpty }

    static func isNoSuchFileError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        if nsErr.domain == NSCocoaErrorDomain &&
            (nsErr.code == NSFileNoSuchFileError || nsErr.code == NSFileReadNoSuchFileError) {
            return true
        }
        if nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOENT)
        }
        return false
    }

    init(url: URL = ConfigStore.dir.appendingPathComponent("config.json")) {
        self.url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            let data = try Data(contentsOf: url)
            do {
                let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
                self._config = decoded.migratedLegacyKeys()
            } catch {
                // 配置文件损坏时绝不静默清空覆写：先备份为 config.json.corrupt.<ts> 再回退默认配置并记录 loadError
                let ts = Int(Date().timeIntervalSince1970 * 1000)
                let backup = url.deletingLastPathComponent()
                    .appendingPathComponent("\(url.lastPathComponent).corrupt.\(ts)")
                if (try? FileManager.default.copyItem(at: url, to: backup)) != nil {
                    self._corruptBackupURL = backup
                    self._loadError = "配置文件解析失败（已备份至 \(backup.lastPathComponent)）：\(error.localizedDescription)"
                } else {
                    self._loadError = "配置文件解析失败（尝试备份至 \(backup.lastPathComponent) 失败）：\(error.localizedDescription)"
                }
                self._config = AppConfig()
            }
        } catch where ConfigStore.isNoSuchFileError(error) {
            self._config = AppConfig()
        } catch {
            self._loadError = "读取配置文件失败：\(error.localizedDescription)"
            self._config = AppConfig()
        }
    }

    func device(named name: String?) -> DeviceConfig? {
        guard let name else { return nil }
        return config.deviceConfig(named: name)
    }

    /// 合并编辑中的设备列表：有效行立即保存；正在半途输入的单行回退保留其上次已保存值，避免互相阻塞（兼容重复名称防崩溃）
    static func mergeValidDevices(edited: [DeviceConfig], previous: [DeviceConfig]) -> [DeviceConfig] {
        let prevMap = Dictionary(previous.map { ($0.name, $0) }, uniquingKeysWith: { _, latest in latest })
        var result: [DeviceConfig] = []
        var seenIndex: [String: Int] = [:]
        for row in edited {
            let resolved: DeviceConfig
            if row.isRowValidForSave {
                resolved = row
            } else if let old = prevMap[row.name] {
                resolved = old
            } else {
                var cleared = row
                cleared.width = 0
                cleared.height = 0
                resolved = cleared
            }
            if let existing = seenIndex[resolved.name] {
                result[existing] = resolved
            } else {
                seenIndex[resolved.name] = result.count
                result.append(resolved)
            }
        }
        return result
    }

    private func saveLocked(_ snapshot: AppConfig) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(snapshot)
        try data.write(to: url, options: .atomic)
    }
}
