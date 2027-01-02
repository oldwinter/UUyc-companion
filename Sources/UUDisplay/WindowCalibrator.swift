// 纯被控端「填满当前窗口」实时校准器：
// 1. 在当前虚拟屏四边铺设无边框、透明、鼠标穿透的高亮贴边参考框，便于远控端肉眼判断是否紧贴窗口四边无黑边
// 2. 悬浮紧凑校准条：实时显示物理像素/逻辑尺寸/宽高比，支持「左右有黑边」「上下有黑边」粗调/微调、常见比例快选、HiDPI 开关与多槽位保存
// 3. 支持 `--render-calibrator <png>` 离屏渲染用于视觉验收
import AppKit
import CoreGraphics
import SwiftUI

enum CalibratorAspectPreset: String, CaseIterable, Identifiable {
    case r16x9 = "16:9"
    case r16x10 = "16:10"
    case r4x3 = "4:3"
    case r3x2 = "3:2"
    case half8x9 = "半屏 8:9"

    var id: String { rawValue }

    var ratio: (w: Int, h: Int) {
        switch self {
        case .r16x9: return (16, 9)
        case .r16x10: return (16, 10)
        case .r4x3: return (4, 3)
        case .r3x2: return (3, 2)
        case .half8x9: return (8, 9)
        }
    }
}

enum CalibratorDesktopPreset: String, CaseIterable, Identifiable {
    case p1080_2x = "1080p 2x"
    case p1440_2x = "1440p 2x"
    case p900_2x = "1600×900 2x"

    var id: String { rawValue }

    var spec: (width: Int, height: Int, hiDPI: Bool) {
        switch self {
        case .p1080_2x: return (3840, 2160, true)
        case .p1440_2x: return (5120, 2880, true)
        case .p900_2x: return (3200, 1800, true)
        }
    }
}

final class WindowCalibratorModel: ObservableObject {
    @Published var deviceName: String?
    @Published var width: Int
    @Published var height: Int
    @Published var hiDPI: Bool
    @Published var logicalWidthInput: String
    @Published var logicalHeightInput: String
    @Published var fineStep = false
    @Published var slotName = ""
    @Published var savedHint = false
    @Published var statusNote: String?
    @Published var statusNoteIsError = false

    private(set) var initialSnapshot: (width: Int, height: Int, hiDPI: Bool)
    let previewDebounceInterval: TimeInterval
    private var previewDebounceWork: DispatchWorkItem?

    var hasPendingPreviewDebounce: Bool { previewDebounceWork != nil }

    var onApplyPreview: ((Int, Int, Bool) -> Void)?
    var onSave: ((Int, Int, Bool, String?) -> (saved: Bool, message: String?))?
    var onClose: (() -> Void)?

    init(
        deviceName: String? = nil,
        width: Int = 2560,
        height: Int = 1440,
        hiDPI: Bool = true,
        previewDebounceInterval: TimeInterval = 0.18
    ) {
        let clampedW = min(max(width, DeviceConfig.validSize.lowerBound), DeviceConfig.validSize.upperBound) & ~1
        let clampedH = min(max(height, DeviceConfig.validSize.lowerBound), DeviceConfig.validSize.upperBound) & ~1
        self.deviceName = deviceName
        self.width = clampedW
        self.height = clampedH
        self.hiDPI = hiDPI
        self.initialSnapshot = (clampedW, clampedH, hiDPI)
        self.previewDebounceInterval = max(0, previewDebounceInterval)
        let initLogicalW = hiDPI ? clampedW / 2 : clampedW
        let initLogicalH = hiDPI ? clampedH / 2 : clampedH
        self.logicalWidthInput = String(initLogicalW)
        self.logicalHeightInput = String(initLogicalH)
    }

    deinit {
        previewDebounceWork?.cancel()
    }

    var stepPixels: Int { fineStep ? 16 : 64 }

    var effectivePixels: (width: Int, height: Int) {
        hiDPI ? (width & ~1, height & ~1) : (width, height)
    }

    var logicalSize: (width: Int, height: Int) {
        let ep = effectivePixels
        return hiDPI ? (ep.width / 2, ep.height / 2) : ep
    }

    var hasChangedFromInitial: Bool {
        let ep = effectivePixels
        return ep.width != initialSnapshot.width
            || ep.height != initialSnapshot.height
            || hiDPI != initialSnapshot.hiDPI
    }

    func resetInitialSnapshot(width: Int, height: Int, hiDPI: Bool) {
        cancelPendingPreview()
        let clampedW = clampEven(width)
        let clampedH = clampEven(height)
        self.width = clampedW
        self.height = clampedH
        self.hiDPI = hiDPI
        self.initialSnapshot = (clampedW, clampedH, hiDPI)
        syncLogicalInputsFromCurrent()
    }

    func syncExternalDimensions(width: Int, height: Int, hiDPI: Bool) {
        guard !hasPendingPreviewDebounce else { return }
        let clampedW = clampEven(width)
        let clampedH = clampEven(height)
        self.width = clampedW
        self.height = clampedH
        self.hiDPI = hiDPI
        syncLogicalInputsFromCurrent()
    }

    private func syncLogicalInputsFromCurrent() {
        let ls = logicalSize
        let wStr = String(ls.width)
        let hStr = String(ls.height)
        if logicalWidthInput != wStr { logicalWidthInput = wStr }
        if logicalHeightInput != hStr { logicalHeightInput = hStr }
    }

    var aspectRatioText: String {
        let ep = effectivePixels
        guard ep.width > 0, ep.height > 0 else { return "—" }
        let g = Self.gcd(ep.width, ep.height)
        let rw = ep.width / g
        let rh = ep.height / g
        let decimal = String(format: "%.2f:1", Double(ep.width) / Double(ep.height))
        if rw <= 32 && rh <= 32 {
            return "\(rw):\(rh)（\(decimal)）"
        }
        return decimal
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = abs(a), y = abs(b)
        while y != 0 { let t = x % y; x = y; y = t }
        return max(1, x)
    }

    func cancelPendingPreview() {
        previewDebounceWork?.cancel()
        previewDebounceWork = nil
    }

    /// 连续加减微调走 180ms 防抖合并：界面读数即时刷新无延迟，停顿后合并执行一次底层原地变焦
    func adjust(dw: Int = 0, dh: Int = 0) {
        let nextW = clampEven(width + dw)
        let nextH = clampEven(height + dh)
        guard nextW != width || nextH != height else { return }
        width = nextW
        height = nextH
        syncLogicalInputsFromCurrent()
        savedHint = false
        statusNote = nil
        statusNoteIsError = false
        scheduleDebouncedPreview()
    }

    func swapOrientation() {
        cancelPendingPreview()
        let oldW = width
        width = clampEven(height)
        height = clampEven(oldW)
        syncLogicalInputsFromCurrent()
        savedHint = false
        statusNoteIsError = false
        applyLive()
    }

    func applyAspect(_ preset: CalibratorAspectPreset) {
        cancelPendingPreview()
        let (rw, rh) = preset.ratio
        // 保持当前高度为锚（半屏 8:9 与宽屏切换时视野最自然），同时避免超出合理像素上限
        let baseH = max(640, height)
        let newW = clampEven(Int((Double(baseH) * Double(rw) / Double(rh)).rounded()))
        width = newW
        height = clampEven(baseH)
        syncLogicalInputsFromCurrent()
        savedHint = false
        statusNoteIsError = false
        statusNote = "已切换为 \(preset.rawValue) 比例"
        applyLive()
    }

    /// P1-6：桌面高频胶囊一键套用（1080p 2x / 1440p 2x / 1600×900 2x）
    func applyDesktopPreset(_ preset: CalibratorDesktopPreset) {
        cancelPendingPreview()
        let spec = preset.spec
        width = clampEven(spec.width)
        height = clampEven(spec.height)
        hiDPI = spec.hiDPI
        syncLogicalInputsFromCurrent()
        savedHint = false
        statusNoteIsError = false
        let ls = logicalSize
        statusNote = "已套用 \(preset.rawValue)（显示 \(ls.width)×\(ls.height)）"
        applyLive()
    }

    /// P1-6：读数区逻辑显示大小直接编辑提交（回车或失焦触发）
    @discardableResult
    func commitLogicalInput() -> Bool {
        let trimmedW = logicalWidthInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedH = logicalHeightInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lw = Int(trimmedW), let lh = Int(trimmedH),
              let phys = DeviceConfig.physicalPixels(fromLogicalWidth: lw, logicalHeight: lh, hiDPI: hiDPI) else {
            syncLogicalInputsFromCurrent()
            statusNoteIsError = true
            statusNote = "请输入有效显示大小（\(hiDPI ? "2x 高清支持 160–8192" : "1x 标准支持 320–16384")）"
            return false
        }
        cancelPendingPreview()
        let changed = (phys.width != width || phys.height != height)
        width = phys.width
        height = phys.height
        syncLogicalInputsFromCurrent()
        statusNoteIsError = false
        if changed {
            savedHint = false
            let ls = logicalSize
            statusNote = "已应用显示大小 \(ls.width)×\(ls.height)（渲染 \(phys.width)×\(phys.height)）"
            applyLive()
        }
        return true
    }

    /// P1-6：一键还原打开校准器前的初始规格
    func resetToInitial() {
        guard hasChangedFromInitial else { return }
        cancelPendingPreview()
        width = initialSnapshot.width
        height = initialSnapshot.height
        hiDPI = initialSnapshot.hiDPI
        syncLogicalInputsFromCurrent()
        savedHint = false
        statusNoteIsError = false
        let ls = logicalSize
        statusNote = "已还原为打开前规格（显示 \(ls.width)×\(ls.height) · \(hiDPI ? "2x 高清" : "1x 标准")）"
        applyLive()
    }

    func setHiDPI(_ on: Bool) {
        guard on != hiDPI else { return }
        cancelPendingPreview()
        let converted = DeviceConfig.pixelsTogglingHiDPI(
            physicalWidth: width,
            physicalHeight: height,
            from: hiDPI,
            to: on
        )
        hiDPI = on
        width = converted.width
        height = converted.height
        syncLogicalInputsFromCurrent()
        savedHint = false
        statusNoteIsError = false
        let ls = logicalSize
        let ep = effectivePixels
        statusNote = converted.clamped
            ? "已切换为 \(on ? "2x 高清" : "1x 标准")（渲染像素触及边界已夹紧至 \(ep.width)×\(ep.height)）"
            : "保持显示大小 \(ls.width)×\(ls.height)，切换为 \(on ? "2x 高清" : "1x 标准")（渲染 \(ep.width)×\(ep.height)）"
        applyLive()
    }

    private func scheduleDebouncedPreview() {
        cancelPendingPreview()
        guard previewDebounceInterval > 0 else {
            applyLive()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.previewDebounceWork = nil
            self.applyLive()
        }
        previewDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + previewDebounceInterval, execute: work)
    }

    func applyLive() {
        let ep = effectivePixels
        onApplyPreview?(ep.width, ep.height, hiDPI)
    }

    func saveToDevice() {
        cancelPendingPreview()
        let ep = effectivePixels
        let rawSlot = slotName.trimmingCharacters(in: .whitespacesAndNewlines)
        let res = onSave?(ep.width, ep.height, hiDPI, rawSlot.isEmpty ? nil : rawSlot) ?? (saved: false, message: nil)
        if res.saved {
            savedHint = true
            statusNoteIsError = false
            statusNote = res.message ?? (rawSlot.isEmpty
                ? "已保存为「\(deviceName ?? "当前设备")」默认记忆"
                : "已保存到槽位「\(rawSlot)」")
        } else {
            savedHint = false
            statusNoteIsError = false
            statusNote = res.message ?? "未能保存当前尺寸（请检查设备名与槽位数量/长度限制）"
        }
    }

    private func clampEven(_ value: Int) -> Int {
        let clamped = min(max(value, DeviceConfig.validSize.lowerBound), DeviceConfig.validSize.upperBound)
        return clamped & ~1
    }
}

// MARK: - 透明贴边参考框视图（鼠标穿透）

private final class CalibratorBorderView: NSView {
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        let b = bounds
        guard b.width > 40, b.height > 40 else { return }

        // 1. 紧贴四边的高对比亮青色细框 + 暗色描边（深浅壁纸下均清晰可见）
        let outerPath = NSBezierPath(rect: b.insetBy(dx: 1.5, dy: 1.5))
        outerPath.lineWidth = 3.0
        NSColor(calibratedRed: 0.0, green: 0.82, blue: 1.0, alpha: 0.92).setStroke()
        outerPath.stroke()

        let innerShadow = NSBezierPath(rect: b.insetBy(dx: 4.0, dy: 4.0))
        innerShadow.lineWidth = 1.0
        NSColor.black.withAlphaComponent(0.55).setStroke()
        innerShadow.stroke()

        // 2. 四角 L 型加粗贴边定位角标
        let arm: CGFloat = min(44, min(b.width, b.height) * 0.12)
        let inset: CGFloat = 5.0
        let cornerPath = NSBezierPath()
        cornerPath.lineWidth = 4.0
        cornerPath.lineCapStyle = .square
        // 左下
        cornerPath.move(to: NSPoint(x: inset, y: inset + arm))
        cornerPath.line(to: NSPoint(x: inset, y: inset))
        cornerPath.line(to: NSPoint(x: inset + arm, y: inset))
        // 右下
        cornerPath.move(to: NSPoint(x: b.maxX - inset - arm, y: inset))
        cornerPath.line(to: NSPoint(x: b.maxX - inset, y: inset))
        cornerPath.line(to: NSPoint(x: b.maxX - inset, y: inset + arm))
        // 左上
        cornerPath.move(to: NSPoint(x: inset, y: b.maxY - inset - arm))
        cornerPath.line(to: NSPoint(x: inset, y: b.maxY - inset))
        cornerPath.line(to: NSPoint(x: inset + arm, y: b.maxY - inset))
        // 右上
        cornerPath.move(to: NSPoint(x: b.maxX - inset - arm, y: b.maxY - inset))
        cornerPath.line(to: NSPoint(x: b.maxX - inset, y: b.maxY - inset))
        cornerPath.line(to: NSPoint(x: b.maxX - inset, y: b.maxY - inset - arm))

        NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.12, alpha: 0.96).setStroke()
        cornerPath.stroke()

        // 3. 四边中央小标签，方便远控确认上下左右均未被裁切或留黑边
        drawEdgeBadge("顶边对齐线", at: NSPoint(x: b.midX, y: b.maxY - 22))
        drawEdgeBadge("底边对齐线", at: NSPoint(x: b.midX, y: 22))
        drawEdgeBadge("左边", at: NSPoint(x: 34, y: b.midY))
        drawEdgeBadge("右边", at: NSPoint(x: b.maxX - 34, y: b.midY))
    }

    private func drawEdgeBadge(_ text: String, at center: NSPoint) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let padX: CGFloat = 8, padY: CGFloat = 3
        let rect = NSRect(
            x: center.x - sz.width / 2 - padX,
            y: center.y - sz.height / 2 - padY,
            width: sz.width + padX * 2,
            height: sz.height + padY * 2
        )
        NSColor.black.withAlphaComponent(0.68).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        NSColor(calibratedRed: 0.0, green: 0.82, blue: 1.0, alpha: 0.85).setStroke()
        let border = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        border.lineWidth = 1
        border.stroke()
        str.draw(at: NSPoint(x: rect.minX + padX, y: rect.minY + padY))
    }
}

// MARK: - 紧凑悬浮校准面板 SwiftUI 视图

struct WindowCalibratorView: View {
    @ObservedObject var model: WindowCalibratorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 头部：标题 + 目标设备 + 步进档位
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "viewfinder")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("适配当前窗口大小")
                        .font(.headline)
                    Text(verbatim: model.deviceName.map { "目标设备：\($0)" } ?? "未识别控制端 · 实时预览模式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Picker("", selection: $model.fineStep) {
                    Text("粗调 64px").tag(false)
                    Text("微调 16px").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 158)
            }

            // 实时显示大小（可直输逻辑宽高） / 倍率 / 渲染像素 / 宽高比读数条
            HStack(spacing: 12) {
                let ep = model.effectivePixels
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text("显示大小")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(model.hiDPI ? "2x 高清" : "1x 标准")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(model.hiDPI ? Color.white : Color.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(model.hiDPI ? Color.accentColor : Color.primary.opacity(0.10)))
                    }
                    HStack(spacing: 4) {
                        TextField("宽", text: $model.logicalWidthInput, onEditingChanged: { editing in
                            if !editing { _ = model.commitLogicalInput() }
                        }, onCommit: {
                            _ = model.commitLogicalInput()
                        })
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .frame(width: 58)
                        .multilineTextAlignment(.trailing)
                        .help("直接输入显示逻辑宽度，回车或失焦生效")

                        Text("×")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        TextField("高", text: $model.logicalHeightInput, onEditingChanged: { editing in
                            if !editing { _ = model.commitLogicalInput() }
                        }, onCommit: {
                            _ = model.commitLogicalInput()
                        })
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .frame(width: 58)
                        .help("直接输入显示逻辑高度，回车或失焦生效")
                    }
                }
                Divider().frame(height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("渲染像素")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(verbatim: "\(ep.width) × \(ep.height)")
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Divider().frame(height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("宽高比")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(verbatim: model.aspectRatioText)
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 4)
                Button {
                    model.swapOrientation()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("横竖屏互换")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08)))

            // 黑边方向快捷消除按钮组
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("左右有黑边", systemImage: "arrow.left.and.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Button("加宽 +\(model.stepPixels)") { model.adjust(dw: model.stepPixels) }
                            .buttonStyle(.bordered)
                        Button("减高 -\(model.stepPixels)") { model.adjust(dh: -model.stepPixels) }
                            .buttonStyle(.bordered)
                    }
                    .controlSize(.regular)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))

                VStack(alignment: .leading, spacing: 6) {
                    Label("上下有黑边", systemImage: "arrow.up.and.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Button("加高 +\(model.stepPixels)") { model.adjust(dh: model.stepPixels) }
                            .buttonStyle(.bordered)
                        Button("减宽 -\(model.stepPixels)") { model.adjust(dw: -model.stepPixels) }
                            .buttonStyle(.bordered)
                    }
                    .controlSize(.regular)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            }

            // 桌面高频胶囊 + 倍率切换（锁定逻辑显示大小）
            HStack(spacing: 6) {
                Text("桌面")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .leading)
                ForEach(CalibratorDesktopPreset.allCases) { preset in
                    let sp = preset.spec
                    let isSelected = model.effectivePixels.width == sp.width
                        && model.effectivePixels.height == sp.height
                        && model.hiDPI == sp.hiDPI
                    Button(preset.rawValue) { model.applyDesktopPreset(preset) }
                        .buttonStyle(.bordered)
                        .tint(isSelected ? .accentColor : nil)
                        .controlSize(.small)
                }
                Spacer(minLength: 6)
                Picker("", selection: Binding(get: { model.hiDPI }, set: { model.setHiDPI($0) })) {
                    Text("1x 标准").tag(false)
                    Text("2x 高清").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 132)
                .help("保持当前显示大小不变：选「2x 高清」将渲染像素倍增（2x）让文字更清晰")
            }

            // 常见比例快选
            HStack(spacing: 6) {
                Text("比例")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .leading)
                ForEach(CalibratorAspectPreset.allCases) { preset in
                    Button(preset.rawValue) { model.applyAspect(preset) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Spacer(minLength: 4)
            }

            // 槽位命名与保存 / 还原操作
            HStack(spacing: 8) {
                TextField("槽位名，如「半屏」「全屏」（可选）", text: $model.slotName)
                    .textFieldStyle(.roundedBorder)
                Button("还原打开前") { model.resetToInitial() }
                    .buttonStyle(.bordered)
                    .disabled(!model.hasChangedFromInitial)
                    .help("一键退回打开校准器前的初始分辨率与倍率")
                Button {
                    model.saveToDevice()
                } label: {
                    Label(model.savedHint ? "已保存" : "保存", systemImage: model.savedHint ? "checkmark.circle.fill" : "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                Button("关闭") { model.onClose?() }
            }

            if let note = model.statusNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(model.statusNoteIsError ? .orange : (model.savedHint ? .green : .secondary))
                    .lineLimit(1)
            } else {
                Text("观察屏幕四边高亮青色参考框：当四边与四角刚好紧贴远控窗口无黑边时点击保存。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 560)
    }
}

// MARK: - 校准器窗口控制器（同时管理参考框覆盖窗与悬浮校准条）

@MainActor
final class WindowCalibratorController {
    private var panel: NSPanel?
    private var overlayWindow: NSWindow?
    private var model: WindowCalibratorModel?
    private var closeObserver: NSObjectProtocol?
    private var overlaySyncWorkItem: DispatchWorkItem?
    private var lastOverlayDisplayID: CGDirectDisplayID?
    private weak var coordinator: Coordinator?

    deinit {
        overlaySyncWorkItem?.cancel()
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }

    var isVisible: Bool { panel != nil }

    func show(coordinator: Coordinator) {
        self.coordinator = coordinator

        let initialSize: (w: Int, h: Int, hiDPI: Bool)
        if let active = coordinator.display.current, active.hasSize {
            let ep = active.effectivePixels
            initialSize = (ep.width, ep.height, active.hiDPI)
        } else if let screen = NSScreen.main {
            let scale = screen.backingScaleFactor
            let w = Int((screen.frame.width * scale).rounded()) & ~1
            let h = Int((screen.frame.height * scale).rounded()) & ~1
            initialSize = (max(1280, w), max(720, h), scale >= 1.5)
        } else {
            initialSize = (2560, 1440, true)
        }

        if let panel, let model {
            if model.deviceName != coordinator.controllerName {
                model.deviceName = coordinator.controllerName
                model.savedHint = false
                model.statusNote = nil
                model.slotName = ""
            }
            model.resetInitialSnapshot(width: initialSize.w, height: initialSize.h, hiDPI: initialSize.hiDPI)
            lastOverlayDisplayID = coordinator.display.activeDisplayID
            updateOverlayFrame(targetDisplayID: coordinator.display.activeDisplayID)
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let m = WindowCalibratorModel(
            deviceName: coordinator.controllerName,
            width: initialSize.w,
            height: initialSize.h,
            hiDPI: initialSize.hiDPI
        )
        m.onApplyPreview = { [weak coordinator] w, h, hiDPI in
            coordinator?.applyCalibrationPreview(width: w, height: h, hiDPI: hiDPI)
        }
        m.onSave = { [weak coordinator] w, h, hiDPI, slotName in
            guard let coordinator else { return (false, "当前会话不可用") }
            let result = coordinator.applyWindowFit(
                device: coordinator.controllerName,
                width: w,
                height: h,
                hiDPI: hiDPI,
                save: true,
                slotName: slotName,
                source: .calibrator
            )
            if result.ok && result.saved {
                let note: String
                if let savedSlot = result.slotName {
                    note = result.remembered
                        ? "已保存到槽位「\(savedSlot)」并设为当前记忆"
                        : "已保存到槽位「\(savedSlot)」（未开启自动记忆）"
                } else {
                    note = "已保存为「\(result.device ?? "当前设备")」默认记忆"
                }
                return (true, note)
            }
            return (false, result.errorMessage ?? "未能保存当前尺寸")
        }
        m.onClose = { [weak self] in
            self?.close()
        }
        model = m

        lastOverlayDisplayID = coordinator.display.activeDisplayID
        showOverlay(targetDisplayID: coordinator.display.activeDisplayID)

        let hosting = NSHostingController(rootView: WindowCalibratorView(model: m))
        hosting.sizingOptions = [.preferredContentSize]
        let p = NSPanel(contentViewController: hosting)
        p.styleMask = [.titled, .closable, .utilityWindow, .nonactivatingPanel]
        p.title = "窗口实时校准"
        p.level = .floating
        p.isFloatingPanel = true
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.setContentSize(hosting.view.fittingSize)
        positionPanel(p, targetDisplayID: coordinator.display.activeDisplayID)

        removeCloseObserver()
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.overlaySyncWorkItem?.cancel()
                self?.overlaySyncWorkItem = nil
                self?.lastOverlayDisplayID = nil
                self?.removeCloseObserver()
                self?.cleanupOverlayOnly()
                self?.model?.cancelPendingPreview()
                self?.panel = nil
                self?.model = nil
            }
        }
        panel = p
        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func syncDeviceNameIfVisible(_ controllerName: String?) {
        guard isVisible, let model else { return }
        if model.deviceName != controllerName {
            model.deviceName = controllerName
            model.savedHint = false
            model.statusNote = nil
        }
    }

    func syncOverlayIfVisible(displayID: CGDirectDisplayID?, config: DeviceConfig? = nil, controllerName: String? = nil) {
        guard isVisible else { return }
        if let model {
            if let controllerName, model.deviceName != controllerName {
                model.deviceName = controllerName
                model.savedHint = false
                model.statusNote = nil
            } else if displayID == nil, coordinator?.controllerName == nil {
                model.deviceName = nil
            }
            if let config, config.hasSize {
                let ep = config.effectivePixels
                model.syncExternalDimensions(width: ep.width, height: ep.height, hiDPI: config.hiDPI)
            }
        }
        overlaySyncWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return }
                self.overlaySyncWorkItem = nil
                if displayID == nil {
                    self.lastOverlayDisplayID = nil
                    self.cleanupOverlayOnly()
                    return
                }
                let displayChanged = (self.lastOverlayDisplayID != displayID)
                self.lastOverlayDisplayID = displayID
                self.updateOverlayFrame(targetDisplayID: displayID)
                // 仅在切换显示器或面板超出可见区域时重新定位，避免每次 +/-64 调像素把用户拖开的面板拉回原位
                if displayChanged, let p = self.panel {
                    self.positionPanel(p, targetDisplayID: displayID)
                }
            }
        }
        overlaySyncWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func close() {
        overlaySyncWorkItem?.cancel()
        overlaySyncWorkItem = nil
        lastOverlayDisplayID = nil
        removeCloseObserver()
        cleanupOverlayOnly()
        model?.cancelPendingPreview()
        panel?.close()
        panel = nil
        model = nil
    }

    private func removeCloseObserver() {
        if let obs = closeObserver {
            NotificationCenter.default.removeObserver(obs)
            closeObserver = nil
        }
    }

    private func cleanupOverlayOnly() {
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
    }

    private func targetScreen(for displayID: CGDirectDisplayID?) -> NSScreen? {
        if let displayID {
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                   CGDirectDisplayID(num.uint32Value) == displayID {
                    return screen
                }
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func showOverlay(targetDisplayID: CGDirectDisplayID?) {
        cleanupOverlayOnly()
        guard let screen = targetScreen(for: targetDisplayID) else { return }
        let w = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .screenSaver
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        w.isReleasedWhenClosed = false
        let borderView = CalibratorBorderView(frame: NSRect(origin: .zero, size: screen.frame.size))
        borderView.autoresizingMask = [.width, .height]
        w.contentView = borderView
        w.setFrame(screen.frame, display: true)
        w.orderFrontRegardless()
        overlayWindow = w
    }

    private func updateOverlayFrame(targetDisplayID: CGDirectDisplayID?) {
        guard let screen = targetScreen(for: targetDisplayID) else { return }
        if overlayWindow == nil {
            showOverlay(targetDisplayID: targetDisplayID)
            return
        }
        overlayWindow?.setFrame(screen.frame, display: true)
        overlayWindow?.contentView?.needsDisplay = true
    }

    private func positionPanel(_ p: NSPanel, targetDisplayID: CGDirectDisplayID?) {
        guard let screen = targetScreen(for: targetDisplayID) else {
            p.center()
            return
        }
        let vf = screen.visibleFrame
        let x = vf.midX - p.frame.width / 2
        let y = vf.minY + max(48, (vf.height - p.frame.height) * 0.28)
        p.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// 调试：离屏渲染校准器面板为 PNG（--render-calibrator <png>）
    static func render(to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sample = WindowCalibratorModel(deviceName: "Windows 办公本", width: 3840, height: 2160, hiDPI: true, previewDebounceInterval: 0)
        sample.adjust(dw: -128, dh: 0)
        sample.slotName = "半屏"
        let dark = ProcessInfo.processInfo.environment["UUDISPLAY_RENDER_DARK"] == "1"
        let root = WindowCalibratorView(model: sample)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        let view = NSHostingView(rootView: root)
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }
}
