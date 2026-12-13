import CoreGraphics
import Foundation

@main struct PhysicalDisplayTests {
    static func main() {
        Log.writeToFile = false
        // === 原有回归测试 ===
        // 1. 全部已在活跃列表中：跳过批处理与单屏启用
        let r1 = PhysicalDisplays.restoreIds(
            [7, 13],
            activeIds: [7, 13],
            enableBatch: { _ in preconditionFailure("已在线不应调用 enableBatch") },
            enableSingle: { _ in preconditionFailure("已在线不应调用 enableSingle") }
        )
        precondition(r1.remaining.isEmpty)
        precondition(r1.alreadyActive == [7, 13])

        // 2. 只有 macOS 无头占位屏 #7，返回 1001 (.illegalArgument) 时视作已失效清理出 remaining
        let r2 = PhysicalDisplays.restoreIds(
            [7],
            activeIds: [],
            enableBatch: { _ in .illegalArgument },
            enableSingle: { id in id == 7 ? .illegalArgument : .failure }
        )
        precondition(r2.remaining.isEmpty, "1001 占位屏应从待恢复队列清理，防止无限死循环")
        precondition(r2.invalidated == [7])

        // 3. 混合：真物理屏 #1 恢复成功，失效占位屏 #7 返回 1001
        let r3 = PhysicalDisplays.restoreIds(
            [1, 7],
            activeIds: [],
            enableBatch: { _ in .illegalArgument },
            enableSingle: { id in id == 1 ? .success : .illegalArgument }
        )
        precondition(r3.remaining.isEmpty)
        precondition(r3.restored == [1])
        precondition(r3.invalidated == [7])

        // 4. 混合短暂失败：#1 恢复成功，#2 返回暂态错误 (.failure) 应缩窄 remaining 并保留重试
        let r4 = PhysicalDisplays.restoreIds(
            [1, 2],
            activeIds: [],
            enableBatch: { _ in .failure },
            enableSingle: { id in id == 1 ? .success : .failure }
        )
        precondition(r4.remaining == [2])
        precondition(r4.restored == [1])
        precondition(r4.invalidated.isEmpty)
        precondition(r4.lastError == .failure)

        // 5. Marker 文件写入与清除测试（旧版 [UInt32] 格式完全向后兼容）
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("uu-physical-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let legacyMarker = tempDir.appendingPathComponent("legacy-disabled.json")
        try! JSONEncoder().encode([UInt32(7)]).write(to: legacyMarker)
        precondition(PhysicalDisplays.pending(from: legacyMarker) == [7])
        precondition(PhysicalDisplays.pendingRecords(from: legacyMarker)?.first?.id == 7)
        PhysicalDisplays.clearMarker(at: legacyMarker)
        precondition(PhysicalDisplays.pending(from: legacyMarker) == nil)

        // === v1.5.0 新增测试 ===
        // 6. 主机显示形态识别（带内建屏笔记本 / 外接物理屏主机 / 无头 Mac）
        let builtInDesc = DisplayDescriptor(id: 1, isVirtual: false, isHeadlessPlaceholder: false, isBuiltIn: true, vendor: 0x0610, model: 0xA050)
        let extDesc = DisplayDescriptor(id: 2, isVirtual: false, isHeadlessPlaceholder: false, isBuiltIn: false, vendor: 0x10AC, model: 0xD123)
        let headlessDesc = DisplayDescriptor(id: 7, isVirtual: false, isHeadlessPlaceholder: true, isBuiltIn: false, vendor: PhysicalDisplays.headlessVendorID, model: PhysicalDisplays.headlessModelID)
        let virtDesc = DisplayDescriptor(id: 9, isVirtual: true, isHeadlessPlaceholder: false, isBuiltIn: false, vendor: PhysicalDisplays.virtualVendorID, model: 0x0001)

        let laptopProfile = PhysicalDisplays.classifyHost(displays: [builtInDesc, extDesc, virtDesc], hasLaptopHardware: true)
        precondition(laptopProfile.formFactor == .laptopWithBuiltIn)
        precondition(laptopProfile.builtInIDs == [1] && laptopProfile.externalPhysicalIDs == [2])
        precondition(laptopProfile.supportsBuiltInControls && laptopProfile.hasAnyRealPhysical)

        let desktopProfile = PhysicalDisplays.classifyHost(displays: [extDesc], hasLaptopHardware: false)
        precondition(desktopProfile.formFactor == .externalPhysicalHost)
        precondition(!desktopProfile.supportsBuiltInControls && desktopProfile.hasAnyRealPhysical)

        let headlessProfile = PhysicalDisplays.classifyHost(displays: [headlessDesc, virtDesc], hasLaptopHardware: false)
        precondition(headlessProfile.formFactor == .headless)
        precondition(!headlessProfile.supportsBuiltInControls && !headlessProfile.hasAnyRealPhysical)

        let clamshellProfile = PhysicalDisplays.classifyHost(displays: [headlessDesc], hasLaptopHardware: true)
        precondition(clamshellProfile.formFactor == .headless && clamshellProfile.supportsBuiltInControls)

        // 7. 默认保护内建屏：allowBuiltIn=false 时仅返回外接物理屏，跳过内建屏、虚拟屏与占位屏
        let safeTargets = PhysicalDisplays.disableTargets(from: [builtInDesc, extDesc, headlessDesc, virtDesc], allowBuiltIn: false)
        precondition(safeTargets.map(\.id) == [2], "默认必须跳过内建屏，只禁用外接物理屏 #2")

        let riskyTargets = PhysicalDisplays.disableTargets(from: [builtInDesc, extDesc, headlessDesc, virtDesc], allowBuiltIn: true)
        precondition(riskyTargets.map(\.id) == [1, 2], "显式允许时才包含内建屏，但仍排除占位屏与虚拟屏")

        // 8. 致命 Bug 回归：曾记录为内建屏遇到 CGError=1001 (.illegalArgument) 时绝不静默清除，必须进入 builtInRecoveryRequired 告警态且停止死循环重试
        let builtInRec = DisabledDisplayRecord(id: 1, isBuiltIn: true, vendor: 0x0610, model: 0xA050, recoveryRequired: nil)
        let unpluggedExtRec = DisabledDisplayRecord(id: 3, isBuiltIn: false, vendor: 0x10AC, model: 0x9999, recoveryRequired: nil)

        let rBuiltIn1001 = PhysicalDisplays.restoreRecords(
            [builtInRec, unpluggedExtRec],
            activeIds: [],
            enableBatch: { _ in .illegalArgument },
            enableSingle: { _ in .illegalArgument }
        )
        precondition(rBuiltIn1001.remaining.isEmpty, "内建屏 1001 不应进入普通无限重试 remaining")
        precondition(rBuiltIn1001.invalidated.map(\.id) == [3], "已拔出非内建屏 1001 可正常清理")
        precondition(rBuiltIn1001.builtInRecoveryRequired.count == 1 && rBuiltIn1001.builtInRecoveryRequired[0].id == 1 && rBuiltIn1001.builtInRecoveryRequired[0].isRecoveryRequired,
                     "内建屏 1001 必须转入 builtInRecoveryRequired 告警态，绝不能静默删除！")

        // 再次运行恢复：已处于 builtInRecoveryRequired 的记录不再重复调用 enableSingle（停止死循环）
        let rNoLoop = PhysicalDisplays.restoreRecords(
            rBuiltIn1001.builtInRecoveryRequired,
            activeIds: [],
            enableBatch: { _ in preconditionFailure("告警态内建屏不应死循环调用 enableBatch") },
            enableSingle: { _ in preconditionFailure("告警态内建屏不应死循环调用 enableSingle") }
        )
        precondition(rNoLoop.builtInRecoveryRequired.map(\.id) == [1])

        // 用户合盖重开或重启后，内建屏 #1 回到 activeIds -> 自动解除告警！
        let rRecovered = PhysicalDisplays.restoreRecords(
            rBuiltIn1001.builtInRecoveryRequired,
            activeIds: [1],
            enableBatch: { _ in preconditionFailure("已在线不应调用 enableBatch") },
            enableSingle: { _ in preconditionFailure("已在线不应调用 enableSingle") }
        )
        precondition(rRecovered.builtInRecoveryRequired.isEmpty && rRecovered.alreadyActive.map(\.id) == [1])

        // 结构化 marker 落盘与清理告警
        let structMarker = tempDir.appendingPathComponent("structured-disabled.json")
        let alertedData = try! JSONEncoder().encode(rBuiltIn1001.builtInRecoveryRequired)
        try! alertedData.write(to: structMarker)
        precondition(PhysicalDisplays.builtInRecoveryAlerts(from: structMarker).map(\.id) == [1])
        precondition(!PhysicalDisplays.hasRetryablePending(from: structMarker), "仅剩告警态内建屏时 hasRetryablePending 应为 false")
        PhysicalDisplays.clearBuiltInRecoveryAlerts(at: structMarker)
        precondition(PhysicalDisplays.pendingRecords(from: structMarker) == nil)

        // 9. 内建屏隐私暗屏落盘与恢复状态机（含幂等防覆盖原亮度 + 离线保留 + 在线无损还原）
        let dimMarker = tempDir.appendingPathComponent("dimmed-builtin.json")
        var simulatedBrightness: Float = 0.72
        let mockBackend = BuiltInBrightnessController.Backend(
            canControl: { $0 == 1 },
            getBrightness: { _ in simulatedBrightness },
            setBrightness: { id, val in
                guard id == 1 else { return false }
                simulatedBrightness = val
                return true
            }
        )

        precondition(BuiltInBrightnessController.dim(displayIDs: [1], markerURL: dimMarker, backend: mockBackend))
        precondition(abs(simulatedBrightness - 0.0) < 0.001, "暗屏后背光应为 0")
        let savedDim = BuiltInBrightnessController.pendingRecords(from: dimMarker)
        precondition(savedDim?.count == 1 && abs((savedDim?.first?.originalBrightness ?? 0) - 0.72) < 0.001)

        // 重复调用 dim()（幂等保护）：绝不能用当前 0.0 覆盖已落盘的原亮度 0.72！
        precondition(BuiltInBrightnessController.dim(displayIDs: [1], markerURL: dimMarker, backend: mockBackend))
        let savedDimAgain = BuiltInBrightnessController.pendingRecords(from: dimMarker)
        precondition(abs((savedDimAgain?.first?.originalBrightness ?? 0) - 0.72) < 0.001, "重复暗屏绝不能覆盖已落盘原亮度")

        // 若内建屏暂时离线（合盖中），restore 应保留 marker 以便开盖后还原
        let offlineRestore = BuiltInBrightnessController.restore(reason: "合盖中测试", onlineDisplayIDs: [], markerURL: dimMarker, backend: mockBackend)
        precondition(!offlineRestore && BuiltInBrightnessController.pendingRecords(from: dimMarker) != nil)

        // 内建屏重新在线，restore 无损还原原亮度 0.72 并删除 marker
        let onlineRestore = BuiltInBrightnessController.restore(reason: "远程结束", onlineDisplayIDs: [1], markerURL: dimMarker, backend: mockBackend)
        precondition(onlineRestore)
        precondition(abs(simulatedBrightness - 0.72) < 0.001, "应无损还原至 0.72，实际 \(simulatedBrightness)")
        precondition(BuiltInBrightnessController.pendingRecords(from: dimMarker) == nil)

        // 10. 笔记本 keepWarmDevice 不抢主屏逻辑测试（纯策略断言）
        precondition(DisplayManager.shouldPromoteVirtualToMain(isRemoteSessionActive: true, hasRealPhysicalDisplay: true) == true)
        precondition(DisplayManager.shouldPromoteVirtualToMain(isRemoteSessionActive: false, hasRealPhysicalDisplay: true) == false,
                     "带真实物理屏的 Mac 在待机 keepWarm 或宽限期绝不能抢占主屏")
        precondition(DisplayManager.shouldPromoteVirtualToMain(isRemoteSessionActive: false, hasRealPhysicalDisplay: false) == true,
                     "无头 Mac 待机 keepWarm 应维持主屏")

        print("PASS: PhysicalDisplays host-mode, built-in protection, 1001 alert non-silent, BuiltInBrightness dim/restore & keepWarm non-main")
    }
}
