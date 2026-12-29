import CoreGraphics
import Foundation

private final class FakeVirtualDisplay: VirtualDisplayHandle {
    let displayID: CGDirectDisplayID
    var applyResult: Bool
    init(displayID: CGDirectDisplayID, applyResult: Bool = true) {
        self.displayID = displayID
        self.applyResult = applyResult
    }
    func applyDisplaySettings(_ settings: CGVirtualDisplaySettings) -> Bool { applyResult }
}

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

        // 11. 回归测试：旧版 [UInt32] JSON（如 [1]）在离线状态解码时，CGDisplayIsBuiltin 返回 false，
        // 必须保守标记 identityUnknown=true，遇 1001 时进入 builtInRecoveryRequired 并保留 marker，绝不静默 invalidated！
        let legacyOfflineMarker = tempDir.appendingPathComponent("legacy-offline-builtin.json")
        try! JSONEncoder().encode([UInt32(1)]).write(to: legacyOfflineMarker)
        let migratedRecords = PhysicalDisplays.pendingRecords(
            from: legacyOfflineMarker,
            isOnlineLookup: { _ in false },
            isBuiltInLookup: { _ in false },
            vendorLookup: { _ in 0 },
            modelLookup: { _ in 0 }
        )
        precondition(migratedRecords?.count == 1)
        precondition(migratedRecords?[0].isIdentityUnknown == true && migratedRecords?[0].requiresBuiltInGuard == true,
                     "离线旧版 [UInt32] 标记必须保守置 identityUnknown=true")

        let legacy1001 = PhysicalDisplays.restoreRecords(
            migratedRecords!,
            activeIds: [],
            enableBatch: { _ in .illegalArgument },
            enableSingle: { _ in .illegalArgument }
        )
        precondition(legacy1001.invalidated.isEmpty, "离线旧版 [UInt32] 遇 1001 绝不能被静默 invalidated")
        precondition(legacy1001.builtInRecoveryRequired.map(\.id) == [1] && legacy1001.builtInRecoveryRequired[0].isRecoveryRequired,
                     "离线旧版 [UInt32] 遇 1001 必须进入 builtInRecoveryRequired 告警态")
        // 持久化告警后检查 builtInRecoveryAlerts 仍能识别并保留 marker
        try! JSONEncoder().encode(legacy1001.builtInRecoveryRequired).write(to: legacyOfflineMarker)
        precondition(PhysicalDisplays.builtInRecoveryAlerts(from: legacyOfflineMarker).map(\.id) == [1])
        precondition(!PhysicalDisplays.hasRetryablePending(from: legacyOfflineMarker))

        // 12. 回归测试：批量恢复 enableBatch 返回 .success 但二次核验发现部分 ID 仍未上线 -> 必须回退逐个启用并捕获 1001
        let partialBatch = PhysicalDisplays.restoreRecords(
            [
                DisabledDisplayRecord(id: 1, isBuiltIn: true, vendor: 0x0610, model: 0xA050, recoveryRequired: nil),
                DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil),
            ],
            activeIds: [],
            enableBatch: { _ in .success },
            enableSingle: { id in id == 1 ? .illegalArgument : .success },
            verifyOnlineAfterBatch: { [2] }
        )
        precondition(partialBatch.restored.map(\.id) == [2], "#2 已核验上线应计入 restored")
        precondition(partialBatch.builtInRecoveryRequired.map(\.id) == [1], "#1 批量后未上线且单屏返回 1001 必须转入告警")
        precondition(partialBatch.invalidated.isEmpty)

        // 13. 回归测试：DisplayManager.recoverIfNeeded 绝不在主线程同步调用 applyDisplayConfig，且完全隔离宿主机路径
        let recoverAlertMarker = tempDir.appendingPathComponent("recover-alert.json")
        let recoverSessionMarker = tempDir.appendingPathComponent("recover-session.json")
        let recoverBrightnessMarker = tempDir.appendingPathComponent("recover-dimmed.json")
        let activeNow = PhysicalDisplays.activeDisplays()
        let testAlertID = activeNow.first ?? 999_999
        let recoverRecord = DisabledDisplayRecord(id: testAlertID, isBuiltIn: true, vendor: 0x0610, model: 0xA050, recoveryRequired: true)
        try! JSONEncoder().encode([recoverRecord]).write(to: recoverAlertMarker)
        // 写入一个仅含无效 JSON 的临时 session 标记，确认 recoverIfNeeded 只清理注入路径而不触碰宿主机 ~/Library/Application Support/UUDisplay
        try! Data("{}".utf8).write(to: recoverSessionMarker)

        var applyOnMainThreadCalls = 0
        PhysicalDisplays.onApplyDisplayConfig = { isMain in
            if isMain { applyOnMainThreadCalls += 1 }
        }
        defer { PhysicalDisplays.onApplyDisplayConfig = nil }

        let dm = DisplayManager(
            physicalMarkerURL: recoverAlertMarker,
            sessionMarkerURL: recoverSessionMarker,
            brightnessMarkerURL: recoverBrightnessMarker
        )
        dm.recoverIfNeeded(
            physicalMarkerURL: recoverAlertMarker,
            sessionMarkerURL: recoverSessionMarker,
            brightnessMarkerURL: recoverBrightnessMarker,
            observeExternalChanges: false
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        precondition(applyOnMainThreadCalls == 0, "recoverIfNeeded 绝不能在主线程同步调用 applyDisplayConfig，实际主线程调用次数=\(applyOnMainThreadCalls)")
        precondition(!FileManager.default.fileExists(atPath: recoverSessionMarker.path), "空临时 sessionMarkerURL 应被干净清理")
        precondition(!dm.builtInDimmed && !dm.hasSavedStates, "隔离路径下 DisplayManager 状态不应受宿主机真实标记污染")

        // 14. 回归测试：休眠态或读数 <= 0.02 拒绝落盘原亮度；合盖离线 restore 不反复重写文件
        let rejectDimMarker = tempDir.appendingPathComponent("reject-dim.json")
        let asleepBackend = BuiltInBrightnessController.Backend(
            canControl: { _ in true },
            isAsleep: { _ in true },
            getBrightness: { _ in 0.6 },
            setBrightness: { _, _ in true }
        )
        precondition(!BuiltInBrightnessController.dim(displayIDs: [1], markerURL: rejectDimMarker, backend: asleepBackend))
        precondition(BuiltInBrightnessController.pendingRecords(from: rejectDimMarker) == nil, "休眠态内建屏绝不能落盘暗屏记录")

        let lowBrightBackend = BuiltInBrightnessController.Backend(
            canControl: { _ in true },
            isAsleep: { _ in false },
            getBrightness: { _ in 0.01 },
            setBrightness: { _, _ in true }
        )
        precondition(!BuiltInBrightnessController.dim(displayIDs: [1], markerURL: rejectDimMarker, backend: lowBrightBackend))
        precondition(BuiltInBrightnessController.pendingRecords(from: rejectDimMarker) == nil, "读数 <= 0.02 绝不能存作原亮度")

        // 合盖离线期间重复 restore 不重写 dimmed-builtin.json（验证 inode 与 mtime 均未变动）
        let noRewriteMarker = tempDir.appendingPathComponent("no-rewrite-dim.json")
        precondition(BuiltInBrightnessController.dim(displayIDs: [1], markerURL: noRewriteMarker, backend: mockBackend))
        let attrsBefore = try! FileManager.default.attributesOfItem(atPath: noRewriteMarker.path)
        let inodeBefore = attrsBefore[.systemFileNumber] as? NSNumber
        let mtimeBefore = attrsBefore[.modificationDate] as? Date
        Thread.sleep(forTimeInterval: 0.05)
        precondition(!BuiltInBrightnessController.restore(reason: "合盖离线", onlineDisplayIDs: [], markerURL: noRewriteMarker, backend: mockBackend))
        let attrsAfter = try! FileManager.default.attributesOfItem(atPath: noRewriteMarker.path)
        precondition((attrsAfter[.systemFileNumber] as? NSNumber) == inodeBefore && (attrsAfter[.modificationDate] as? Date) == mtimeBefore,
                     "离线无变化时绝不重复重写 dimmed-builtin.json")

        // 15. 回归测试：clearResidualMarkers 保护活跃远控会话与正常熄屏/暗屏状态
        precondition(!DisplayManager.canClearResidualMarkers(isRemoteSessionActive: true, physicalOff: false, builtInDimmed: false, wedged: false, builtInRecoveryRequired: false).allowed)
        precondition(!DisplayManager.canClearResidualMarkers(isRemoteSessionActive: false, physicalOff: true, builtInDimmed: false, wedged: false, builtInRecoveryRequired: false).allowed)
        precondition(!DisplayManager.canClearResidualMarkers(isRemoteSessionActive: false, physicalOff: false, builtInDimmed: true, wedged: false, builtInRecoveryRequired: false).allowed)
        precondition(DisplayManager.canClearResidualMarkers(isRemoteSessionActive: false, physicalOff: false, builtInDimmed: false, wedged: true, builtInRecoveryRequired: false).allowed)
        precondition(DisplayManager.canClearResidualMarkers(isRemoteSessionActive: false, physicalOff: false, builtInDimmed: false, wedged: false, builtInRecoveryRequired: true).allowed)

        // 16. 回归测试：虚拟屏未在线时严禁关闭物理屏或执行内建屏隐私暗屏
        precondition(!DisplayManager.canBlankOrDimPhysicalDisplays(virtualDisplayID: nil, onlineDisplays: [1, 2]),
                     "无虚拟屏 ID 时禁止关物理屏或暗屏")
        precondition(!DisplayManager.canBlankOrDimPhysicalDisplays(virtualDisplayID: 99, onlineDisplays: [1, 2]),
                     "虚拟屏尚未出现在 onlineDisplays 时禁止关物理屏或暗屏")
        precondition(DisplayManager.canBlankOrDimPhysicalDisplays(virtualDisplayID: 99, onlineDisplays: [1, 2, 99]),
                     "仅确认虚拟屏真实在线后才允许关物理屏或暗屏")

        // 17. 回归测试：BuiltInBrightnessController.dim() 在 setBrightness 返回 false 时必须无条件回滚脏盘，markerURL 零残留
        let failDimMarker = tempDir.appendingPathComponent("fail-dim-rollback.json")
        let failingSetBackend = BuiltInBrightnessController.Backend(
            canControl: { _ in true },
            isAsleep: { _ in false },
            getBrightness: { _ in 0.68 },
            setBrightness: { _, _ in false }
        )
        let failDimOK = BuiltInBrightnessController.dim(displayIDs: [1], markerURL: failDimMarker, backend: failingSetBackend)
        precondition(!failDimOK, "setBrightness 返回 false 时 dim() 必须返回 false")
        precondition(BuiltInBrightnessController.pendingRecords(from: failDimMarker) == nil, "setBrightness 失败后绝不能残留暗屏记录")
        precondition(!FileManager.default.fileExists(atPath: failDimMarker.path), "setBrightness 失败回滚后 markerURL 必须彻底删除零残留")

        // 已有其他屏幕记录时，新增屏幕 setBrightness 失败应仅回滚失败项并保留已有记录
        let partialRollbackMarker = tempDir.appendingPathComponent("partial-dim-rollback.json")
        let priorRec = DimmedBuiltInRecord(displayID: 99, originalBrightness: 0.55, dimmedAt: Date(timeIntervalSince1970: 1000))
        try! JSONEncoder().encode([priorRec]).write(to: partialRollbackMarker)
        let partialFailOK = BuiltInBrightnessController.dim(displayIDs: [1], markerURL: partialRollbackMarker, backend: failingSetBackend)
        precondition(!partialFailOK)
        let afterPartialRollback = BuiltInBrightnessController.pendingRecords(from: partialRollbackMarker)
        precondition(afterPartialRollback?.map(\.displayID) == [99], "部分失败回滚应移除失败新记录并完整保留既有记录 #99")

        // 18. DisplayManager 完整状态机防黑屏回归测试（建屏超时、稳态掉线自动恢复、failedCfg 手动恢复与物理恢复有界退避）
        let testCfg = DeviceConfig(name: "TestTablet", kind: .tablet, width: 2360, height: 1640, hiDPI: true, customEnabled: true)

        // 18a. 首次建屏后 5 秒未上线 -> 移入 broken、置 failedCfg、绝不触发关物理屏或暗屏
        do {
            let physURL = tempDir.appendingPathComponent("stall-phys.json")
            let sessURL = tempDir.appendingPathComponent("stall-sess.json")
            let dimURL = tempDir.appendingPathComponent("stall-dim.json")
            var disableCalls = 0
            var dimCalls = 0

            let stallDM = DisplayManager(physicalMarkerURL: physURL, sessionMarkerURL: sessURL, brightnessMarkerURL: dimURL)
            stallDM.settleTimeScale = 0.005
            stallDM.shouldDisablePhysical = { true }
            stallDM.shouldDimBuiltInDisplay = { true }
            stallDM.isRemoteSessionActive = { true }
            stallDM.onlineDisplaysProvider = { [] }
            stallDM.virtualDisplayFactory = { _, _, _, _ in FakeVirtualDisplay(displayID: 9001) }
            stallDM.physicalDisableHandler = { _, _, _ in disableCalls += 1; return .success }
            stallDM.brightnessDimHandler = { _, _ in dimCalls += 1; return true }

            stallDM.create(testCfg)
            let deadline = Date().addingTimeInterval(3.0)
            while (stallDM.isActive || stallDM.isBusy) && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(!stallDM.isActive && !stallDM.isBusy, "虚拟屏 5 秒未上线后应放弃并退出忙态")
            precondition(disableCalls == 0 && dimCalls == 0, "虚拟屏未上线绝不能穿透调用关物理屏或暗屏")
        }

        // 18b. 真实稳态虚拟屏掉线测试：虚拟屏已在线收敛 + 物理屏已关 + 内建屏已暗 + 会话无新 AX 更新 -> 仅触发 removeFlag -> 自动恢复物理与背光 1/1
        do {
            let physURL = tempDir.appendingPathComponent("drop-phys.json")
            let sessURL = tempDir.appendingPathComponent("drop-sess.json")
            let dimURL = tempDir.appendingPathComponent("drop-dim.json")

            var onlineIDs: [CGDirectDisplayID] = [9002]
            var policyEnabled = false
            var physicalRestoreCalls = 0
            var brightnessRestoreCalls = 0

            let dropDM = DisplayManager(physicalMarkerURL: physURL, sessionMarkerURL: sessURL, brightnessMarkerURL: dimURL)
            dropDM.settleTimeScale = 0.005
            dropDM.shouldDisablePhysical = { policyEnabled }
            dropDM.shouldDimBuiltInDisplay = { policyEnabled }
            dropDM.isRemoteSessionActive = { true }
            dropDM.onlineDisplaysProvider = { onlineIDs }
            dropDM.isMainDisplayProvider = { $0 == 9002 }
            dropDM.promoteMainHandler = { _, _ in .success }
            dropDM.virtualDisplayFactory = { _, _, _, _ in FakeVirtualDisplay(displayID: 9002) }
            dropDM.physicalDisableHandler = { _, _, _ in .success }
            dropDM.brightnessDimHandler = { _, _ in true }
            dropDM.physicalRestoreHandler = { _, url in
                physicalRestoreCalls += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }
            dropDM.brightnessRestoreHandler = { _, url in
                brightnessRestoreCalls += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }

            // 第一步：让虚拟屏 #9002 在线并收敛至稳态（isActive == true 且 isBusy == false）
            dropDM.create(testCfg)
            let steadyDeadline = Date().addingTimeInterval(2.0)
            while (!dropDM.isActive || dropDM.isBusy) && Date() < steadyDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(dropDM.isActive && dropDM.activeDisplayID == 9002 && !dropDM.isBusy,
                         "虚拟屏应先进入在线稳态")
            precondition(physicalRestoreCalls == 0 && brightnessRestoreCalls == 0,
                         "稳态期间不应提前触发恢复")

            // 第二步：模拟稳态中物理屏已关、内建屏已暗，且策略开关保持开启、会话维持连接无任何新 AX 更新
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: physURL)
            try! JSONEncoder().encode([DimmedBuiltInRecord(displayID: 1, originalBrightness: 0.75, dimmedAt: Date())]).write(to: dimURL)
            policyEnabled = true
            precondition(dropDM.physicalOff && dropDM.builtInDimmed && !dropDM.isBusy)

            // 第三步：仅模拟 CoreGraphics 发出 removeFlag 移除虚拟屏 #9002
            onlineIDs = []
            dropDM.handleDisplayReconfiguration(display: 9002, flags: [.removeFlag])

            let recoverDeadline = Date().addingTimeInterval(3.0)
            while (dropDM.physicalOff || dropDM.builtInDimmed || dropDM.isActive || dropDM.isBusy) && Date() < recoverDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(brightnessRestoreCalls == 1 && !dropDM.builtInDimmed,
                         "稳态虚拟屏收到 removeFlag 后必须自动恢复内建屏亮度 1/1，实际 calls=\(brightnessRestoreCalls)")
            precondition(physicalRestoreCalls == 1 && !dropDM.physicalOff,
                         "稳态虚拟屏收到 removeFlag 后必须自动恢复外接物理屏 1/1，实际 calls=\(physicalRestoreCalls)")
            precondition(!dropDM.isActive && !dropDM.isBusy, "稳态掉线自动恢复后应干净退出忙态")
        }

        // 18c. failedCfg 已命中且 desired 不变 -> 手动 restorePhysicalNow 必须无条件 100% 恢复物理屏与内建屏亮度
        do {
            let physURL = tempDir.appendingPathComponent("manual-phys.json")
            let sessURL = tempDir.appendingPathComponent("manual-sess.json")
            let dimURL = tempDir.appendingPathComponent("manual-dim.json")
            var physicalRestoreCalls = 0
            var brightnessRestoreCalls = 0

            let manualDM = DisplayManager(physicalMarkerURL: physURL, sessionMarkerURL: sessURL, brightnessMarkerURL: dimURL)
            manualDM.settleTimeScale = 0.005
            manualDM.shouldDisablePhysical = { true }
            manualDM.shouldDimBuiltInDisplay = { true }
            manualDM.isRemoteSessionActive = { true }
            manualDM.onlineDisplaysProvider = { [] }
            // 返回 nil 直接让 createDisplay 失败并置 failedCfg = testCfg
            manualDM.virtualDisplayFactory = { _, _, _, _ in nil }
            manualDM.physicalRestoreHandler = { _, url in
                physicalRestoreCalls += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }
            manualDM.brightnessRestoreHandler = { _, url in
                brightnessRestoreCalls += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }

            manualDM.create(testCfg)
            let failSettleDeadline = Date().addingTimeInterval(2.0)
            while manualDM.isBusy && Date() < failSettleDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }

            // 此时 desired == testCfg 且 failedCfg == testCfg；写入物理屏已关与内建已暗标记，再触发手动紧急恢复
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: physURL)
            try! JSONEncoder().encode([DimmedBuiltInRecord(displayID: 1, originalBrightness: 0.65, dimmedAt: Date())]).write(to: dimURL)
            precondition(manualDM.physicalOff && manualDM.builtInDimmed)

            manualDM.restorePhysicalNow(override: true)
            let deadline = Date().addingTimeInterval(2.0)
            while (manualDM.physicalOff || manualDM.builtInDimmed || manualDM.isBusy) && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(brightnessRestoreCalls == 1 && !manualDM.builtInDimmed,
                         "failedCfg 命中时手动 restorePhysicalNow 必须恢复内建屏亮度，实际 calls=\(brightnessRestoreCalls)")
            precondition(physicalRestoreCalls == 1 && !manualDM.physicalOff,
                         "failedCfg 命中时手动 restorePhysicalNow 必须恢复外接物理屏，实际 calls=\(physicalRestoreCalls)")
            precondition(!manualDM.isBusy)
        }

        // 18d. 物理恢复持续失败有界重试：达到上限后停止无界自旋并释放 busy=false，且不阻断后续手动 restorePhysicalNow
        do {
            let physURL = tempDir.appendingPathComponent("retry-phys.json")
            let sessURL = tempDir.appendingPathComponent("retry-sess.json")
            let dimURL = tempDir.appendingPathComponent("retry-dim.json")
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: physURL)

            var physicalRestoreCalls = 0
            var shouldSucceed = false

            let retryDM = DisplayManager(physicalMarkerURL: physURL, sessionMarkerURL: sessURL, brightnessMarkerURL: dimURL)
            retryDM.settleTimeScale = 0.005
            retryDM.shouldDisablePhysical = { true }
            retryDM.isRemoteSessionActive = { true }
            retryDM.onlineDisplaysProvider = { [] }
            retryDM.virtualDisplayFactory = { _, _, _, _ in nil }
            retryDM.physicalRestoreHandler = { _, url in
                physicalRestoreCalls += 1
                if shouldSucceed {
                    try? FileManager.default.removeItem(at: url)
                    return true
                }
                return false
            }

            retryDM.create(testCfg)
            let capDeadline = Date().addingTimeInterval(2.0)
            while (!retryDM.physicalRestorePausedUntilWake || retryDM.isBusy) && Date() < capDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(retryDM.physicalRestorePausedUntilWake && !retryDM.isBusy,
                         "物理恢复连续失败达上限后必须暂停自动重试并退出 busy=true")
            precondition(physicalRestoreCalls == DisplayManager.maxPhysicalRestoreRetries,
                         "物理恢复自动重试必须受限于上限 \(DisplayManager.maxPhysicalRestoreRetries)，实际 calls=\(physicalRestoreCalls)")

            // 额外等待一段时间确认不会继续无界增长
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            precondition(physicalRestoreCalls == DisplayManager.maxPhysicalRestoreRetries && !retryDM.isBusy,
                         "退避期间绝不能继续自旋重试，实际 calls=\(physicalRestoreCalls)")

            // 后续手动触发 restorePhysicalNow 必须重置退避并成功恢复
            shouldSucceed = true
            retryDM.restorePhysicalNow(override: true)
            let manualDeadline = Date().addingTimeInterval(2.0)
            while (retryDM.physicalOff || retryDM.isBusy) && Date() < manualDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(!retryDM.physicalOff && !retryDM.isBusy && physicalRestoreCalls == DisplayManager.maxPhysicalRestoreRetries + 1,
                         "退避后手动 restorePhysicalNow 必须能正常恢复物理屏")
        }

        // 18e. removeFlag 发出后 CG 在线快照滞后 0.9s，有界多点复查序列（0s/0.15s/0.45s/0.95s/1.5s）稳定完成 1/1 恢复
        do {
            let physURL = tempDir.appendingPathComponent("lag900-phys.json")
            let sessURL = tempDir.appendingPathComponent("lag900-sess.json")
            let dimURL = tempDir.appendingPathComponent("lag900-dim.json")
            var onlineIDs: [CGDirectDisplayID] = [9004]
            var policyEnabled = false
            var physicalRestoreCalls = 0
            var brightnessRestoreCalls = 0

            let lagDM = DisplayManager(physicalMarkerURL: physURL, sessionMarkerURL: sessURL, brightnessMarkerURL: dimURL)
            lagDM.settleTimeScale = 0.01
            lagDM.shouldDisablePhysical = { policyEnabled }
            lagDM.shouldDimBuiltInDisplay = { policyEnabled }
            lagDM.isRemoteSessionActive = { true }
            lagDM.onlineDisplaysProvider = { onlineIDs }
            lagDM.isMainDisplayProvider = { $0 == 9004 }
            lagDM.promoteMainHandler = { _, _ in .success }
            lagDM.virtualDisplayFactory = { _, _, _, _ in FakeVirtualDisplay(displayID: 9004) }
            lagDM.physicalRestoreHandler = { _, url in
                physicalRestoreCalls += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }
            lagDM.brightnessRestoreHandler = { _, url in
                brightnessRestoreCalls += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }

            lagDM.create(testCfg)
            let steadyDeadline = Date().addingTimeInterval(2.0)
            while (!lagDM.isActive || lagDM.isBusy) && Date() < steadyDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: physURL)
            try! JSONEncoder().encode([DimmedBuiltInRecord(displayID: 1, originalBrightness: 0.72, dimmedAt: Date())]).write(to: dimURL)
            policyEnabled = true

            // 模拟 CG 在线列表滞后 0.90s 后才移除虚拟屏 #9004
            lagDM.handleDisplayReconfiguration(display: 9004, flags: [.removeFlag])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.90) {
                onlineIDs = []
            }

            let recoverDeadline = Date().addingTimeInterval(3.0)
            while (lagDM.physicalOff || lagDM.builtInDimmed || lagDM.isActive || lagDM.isBusy) && Date() < recoverDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(brightnessRestoreCalls == 1 && !lagDM.builtInDimmed && physicalRestoreCalls == 1 && !lagDM.physicalOff && !lagDM.isActive && !lagDM.isBusy,
                         "removeFlag 快照滞后 0.9s 时有界多点复查必须自动完成 1/1 恢复，实际 bright=\(brightnessRestoreCalls), phys=\(physicalRestoreCalls)")
        }

        // 18e2. removeFlag 后 0.05s 收到同规格幂等 create() + 0.12s 快照下线：绝不取消复查，稳定恢复物理与背光 1/1
        do {
            let physURL = tempDir.appendingPathComponent("lag-create-phys.json")
            let sessURL = tempDir.appendingPathComponent("lag-create-sess.json")
            let dimURL = tempDir.appendingPathComponent("lag-create-dim.json")
            var onlineIDs: [CGDirectDisplayID] = [9005]
            var policyEnabled = false
            var physicalRestoreCalls = 0
            var brightnessRestoreCalls = 0

            let raceDM = DisplayManager(physicalMarkerURL: physURL, sessionMarkerURL: sessURL, brightnessMarkerURL: dimURL)
            raceDM.settleTimeScale = 0.01
            raceDM.shouldDisablePhysical = { policyEnabled }
            raceDM.shouldDimBuiltInDisplay = { policyEnabled }
            raceDM.isRemoteSessionActive = { true }
            raceDM.onlineDisplaysProvider = { onlineIDs }
            raceDM.isMainDisplayProvider = { $0 == 9005 }
            raceDM.promoteMainHandler = { _, _ in .success }
            raceDM.virtualDisplayFactory = { _, _, _, _ in FakeVirtualDisplay(displayID: 9005) }
            raceDM.physicalRestoreHandler = { _, url in
                physicalRestoreCalls += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }
            raceDM.brightnessRestoreHandler = { _, url in
                brightnessRestoreCalls += 1
                try? FileManager.default.removeItem(at: url)
                return true
            }

            raceDM.create(testCfg)
            let steadyDeadline = Date().addingTimeInterval(2.0)
            while (!raceDM.isActive || raceDM.isBusy) && Date() < steadyDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: physURL)
            try! JSONEncoder().encode([DimmedBuiltInRecord(displayID: 1, originalBrightness: 0.72, dimmedAt: Date())]).write(to: dimURL)
            policyEnabled = true

            // t=0: removeFlag；t=0.05s: 收到同规格 create()；t=0.12s: CG 快照真正移除 #9005
            raceDM.handleDisplayReconfiguration(display: 9005, flags: [.removeFlag])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                raceDM.create(testCfg)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                onlineIDs = []
            }

            let recoverDeadline = Date().addingTimeInterval(2.0)
            while (raceDM.physicalOff || raceDM.builtInDimmed || raceDM.isActive || raceDM.isBusy) && Date() < recoverDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(brightnessRestoreCalls == 1 && !raceDM.builtInDimmed && physicalRestoreCalls == 1 && !raceDM.physicalOff && !raceDM.isActive && !raceDM.isBusy,
                         "removeFlag 后 0.05s 收到同规格 create() 绝不能取消 0.12s 掉线复查，实际 bright=\(brightnessRestoreCalls), phys=\(physicalRestoreCalls)")
        }

        // 18f. 重复 remove()（模拟 AX 轮询 noAdjust）、启动恢复后 syncSessionState 与只读标记均严格封顶 3 次且 busy==false
        do {
            let roPhysDir = tempDir.appendingPathComponent("ro-phys-dir")
            try! FileManager.default.createDirectory(at: roPhysDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: roPhysDir.path) }
            let roPhysURL = roPhysDir.appendingPathComponent("disabled-displays.json")
            let sessURL = tempDir.appendingPathComponent("remove-sess.json")
            let dimURL = tempDir.appendingPathComponent("remove-dim.json")
            // 使用当前已活跃的真实 ID 验证 PhysicalDisplays.restore 在 toPersist.isEmpty 但只读目录 removeItem 失败时必须返回 false
            let activeIDForRO = PhysicalDisplays.activeDisplays().first ?? 1
            try! JSONEncoder().encode([DisabledDisplayRecord(id: activeIDForRO, isBuiltIn: false, vendor: 0, model: 0, recoveryRequired: nil)]).write(to: roPhysURL)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: roPhysDir.path)

            if PhysicalDisplays.available && PhysicalDisplays.activeDisplays().contains(activeIDForRO) {
                let realRestoreOK = PhysicalDisplays.restore(reason: "只读目录物理标记清理失败测试", markerURL: roPhysURL)
                precondition(!realRestoreOK, "disabled-displays.json 删除失败时 PhysicalDisplays.restore 必须返回 false")
                precondition(FileManager.default.fileExists(atPath: roPhysURL.path))
            }

            // 手动清理只读标记文件失败时，PhysicalDisplays.clearMarker / clearBuiltInRecoveryAlerts / BuiltInBrightnessController.clearMarker
            // 以及 DisplayManager.clearResidualMarkers / clearBuiltInRecoveryAlert 均必须如实返回 false（绝不虚报成功）
            precondition(!PhysicalDisplays.clearMarker(at: roPhysURL), "只读目录 PhysicalDisplays.clearMarker 必须返回 false")
            let roAlertDir = tempDir.appendingPathComponent("ro-alert-dir")
            try! FileManager.default.createDirectory(at: roAlertDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: roAlertDir.path) }
            let roAlertPhysURL = roAlertDir.appendingPathComponent("disabled-displays.json")
            let roAlertDimURL = roAlertDir.appendingPathComponent("dimmed-builtin.json")
            let roAlertSessURL = roAlertDir.appendingPathComponent("session.json")
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 1, isBuiltIn: true, vendor: 0x0610, model: 0xA050, recoveryRequired: true)]).write(to: roAlertPhysURL)
            try! JSONEncoder().encode([DimmedBuiltInRecord(displayID: 1, originalBrightness: 0.7, dimmedAt: Date())]).write(to: roAlertDimURL)
            try! Data("{}".utf8).write(to: roAlertSessURL)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: roAlertDir.path)

            precondition(!PhysicalDisplays.clearBuiltInRecoveryAlerts(at: roAlertPhysURL), "只读目录 clearBuiltInRecoveryAlerts 必须返回 false")
            precondition(!BuiltInBrightnessController.clearMarker(at: roAlertDimURL), "只读目录 BuiltInBrightnessController.clearMarker 必须返回 false")
            let roClearDM = DisplayManager(physicalMarkerURL: roAlertPhysURL, sessionMarkerURL: roAlertSessURL, brightnessMarkerURL: roAlertDimURL)
            precondition(!roClearDM.clearBuiltInRecoveryAlert(), "只读目录 DisplayManager.clearBuiltInRecoveryAlert 必须返回 false")
            let roClearRes = roClearDM.clearResidualMarkers()
            precondition(!roClearRes.cleared && roClearRes.message.contains("失败"),
                         "只读目录 DisplayManager.clearResidualMarkers 必须返回 cleared=false，实际 \(roClearRes)")

            // 模拟活跃虚拟屏稳态下存在只读物理标记后：在撤屏期间与撤屏完成后持续反复调用 remove()（模拟 AX 轮询 noAdjust）与 syncSessionState()，
            // 物理恢复必须严格封顶 3 次、释放虚拟屏、触发完成回调且最终 busy==false
            var removeRestoreCalls = 0
            var removeCompleted = false
            var removeOnlineIDs: [CGDirectDisplayID] = []
            let removePhysDir = tempDir.appendingPathComponent("ro-remove-phys-dir")
            try! FileManager.default.createDirectory(at: removePhysDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: removePhysDir.path) }
            let removePhysURL = removePhysDir.appendingPathComponent("disabled-displays.json")

            let removeDM = DisplayManager(physicalMarkerURL: removePhysURL, sessionMarkerURL: sessURL, brightnessMarkerURL: dimURL)
            removeDM.settleTimeScale = 0.005
            removeDM.shouldDisablePhysical = { false }
            removeDM.isRemoteSessionActive = { true }
            removeDM.onlineDisplaysProvider = { removeOnlineIDs }
            removeDM.isMainDisplayProvider = { $0 == 9003 }
            removeDM.promoteMainHandler = { _, _ in .success }
            removeDM.virtualDisplayFactory = { _, _, _, _ in
                removeOnlineIDs = [9003]
                return FakeVirtualDisplay(displayID: 9003)
            }
            removeDM.onVirtualDisplayChange = { id, _ in
                if id == nil { removeOnlineIDs = [] }
            }
            removeDM.physicalRestoreHandler = { _, _ in
                removeRestoreCalls += 1
                // 故意模拟返回 true 但未删除只读标记，验证 DisplayManager 以 !physicalOff 判真并严格封顶 3 次
                return true
            }

            removeDM.create(testCfg)
            let upDeadline = Date().addingTimeInterval(2.0)
            while (!removeDM.isActive || removeDM.isBusy) && Date() < upDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(removeDM.isActive && !removeDM.isBusy && removeRestoreCalls == 0)

            // 稳态中落盘只读 disabled-displays.json，调用 remove() 并在撤屏过程中模拟 AX 轮询反复触发 remove() 与 syncSessionState()
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: removePhysURL)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: removePhysDir.path)
            precondition(removeDM.physicalOff)

            removeDM.remove { removeCompleted = true }
            let rmDeadline = Date().addingTimeInterval(3.0)
            while (!removeCompleted || removeDM.isBusy) && Date() < rmDeadline {
                // 模拟撤屏期间 AX 轮询频繁进入 noAdjust 重复调用 remove() 与 syncSessionState()
                removeDM.remove()
                removeDM.syncSessionState()
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            // 撤屏收敛后再多次调用 remove() 与 syncSessionState()，确认严格幂等且不再触发额外重试
            for _ in 0..<5 {
                removeDM.remove()
                removeDM.syncSessionState()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            precondition(removeCompleted && !removeDM.isActive && !removeDM.isBusy,
                         "重复 remove() 与 syncSessionState() 遇到只读标记清理失败必须释放虚拟屏、触发完成回调并退出 busy=true")
            precondition(removeRestoreCalls == DisplayManager.maxPhysicalRestoreRetries,
                         "重复 remove() 路径物理恢复重试必须严格封顶 \(DisplayManager.maxPhysicalRestoreRetries) 次，实际 calls=\(removeRestoreCalls)")

            // 18g. 启动 recoverIfNeeded() 恢复失败达 3 次后，repeated syncSessionState() / remove() 绝不重置计数引发第 4~6 次重试
            let startupPhysURL = tempDir.appendingPathComponent("startup-cap-phys.json")
            let startupSessURL = tempDir.appendingPathComponent("startup-cap-sess.json")
            let startupDimURL = tempDir.appendingPathComponent("startup-cap-dim.json")
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: startupPhysURL)

            var startupRestoreCalls = 0
            let startupDM = DisplayManager(physicalMarkerURL: startupPhysURL, sessionMarkerURL: startupSessURL, brightnessMarkerURL: startupDimURL)
            startupDM.settleTimeScale = 0.005
            startupDM.onlineDisplaysProvider = { [] }
            startupDM.physicalRestoreHandler = { _, _ in
                startupRestoreCalls += 1
                return false
            }
            startupDM.recoverIfNeeded(
                physicalMarkerURL: startupPhysURL,
                sessionMarkerURL: startupSessURL,
                brightnessMarkerURL: startupDimURL,
                observeExternalChanges: false
            )
            let bootCapDeadline = Date().addingTimeInterval(2.0)
            while (!startupDM.physicalRestorePausedUntilWake || startupDM.isBusy) && Date() < bootCapDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(startupRestoreCalls == DisplayManager.maxPhysicalRestoreRetries && !startupDM.isBusy,
                         "启动恢复失败应严格停在 \(DisplayManager.maxPhysicalRestoreRetries) 次，实际 \(startupRestoreCalls)")

            for _ in 0..<5 {
                startupDM.syncSessionState()
                startupDM.remove()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            precondition(startupRestoreCalls == DisplayManager.maxPhysicalRestoreRetries && !startupDM.isBusy,
                         "启动恢复触顶后 syncSessionState()/remove() 绝不能重置计数引发二次 3 轮重试，实际 calls=\(startupRestoreCalls)")

            // 18h. keepWarm 启动路径 + 未清除只读标记：启动恢复触顶 3 次后创建 keepWarm 虚拟屏绝不清零计数，总自动恢复严格停在 3 次且 busy==false
            let kwPhysDir = tempDir.appendingPathComponent("ro-keepwarm-phys-dir")
            try! FileManager.default.createDirectory(at: kwPhysDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: kwPhysDir.path) }
            let kwPhysURL = kwPhysDir.appendingPathComponent("disabled-displays.json")
            let kwSessURL = tempDir.appendingPathComponent("keepwarm-sess.json")
            let kwDimURL = tempDir.appendingPathComponent("keepwarm-dim.json")
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: kwPhysURL)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: kwPhysDir.path)

            var kwRestoreCalls = 0
            var kwOnlineIDs: [CGDirectDisplayID] = []
            let kwDM = DisplayManager(physicalMarkerURL: kwPhysURL, sessionMarkerURL: kwSessURL, brightnessMarkerURL: kwDimURL)
            kwDM.settleTimeScale = 0.005
            kwDM.shouldDisablePhysical = { false }
            kwDM.isRemoteSessionActive = { false }
            kwDM.onlineDisplaysProvider = { kwOnlineIDs }
            kwDM.isMainDisplayProvider = { _ in false }
            kwDM.promoteMainHandler = { _, _ in .success }
            kwDM.virtualDisplayFactory = { _, _, _, _ in
                kwOnlineIDs = [9006]
                return FakeVirtualDisplay(displayID: 9006)
            }
            kwDM.physicalRestoreHandler = { _, _ in
                kwRestoreCalls += 1
                return false
            }

            // 模拟 Coordinator.start() 先 recoverIfNeeded() 再 applyKeepWarmIfIdle() -> display.create(warm)
            kwDM.recoverIfNeeded(
                physicalMarkerURL: kwPhysURL,
                sessionMarkerURL: kwSessURL,
                brightnessMarkerURL: kwDimURL,
                observeExternalChanges: false
            )
            kwDM.create(testCfg)
            let kwDeadline = Date().addingTimeInterval(3.0)
            while (!kwDM.isActive || !kwDM.physicalRestorePausedUntilWake || kwDM.isBusy) && Date() < kwDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            precondition(kwDM.isActive && !kwDM.isBusy && kwDM.physicalRestorePausedUntilWake,
                         "keepWarm 启动遇只读标记应在 3 次失败后建好预热屏并退出忙态")
            precondition(kwRestoreCalls == DisplayManager.maxPhysicalRestoreRetries,
                         "keepWarm 启动路径绝不能清零未清除标记的重试计数（严禁 3+3=6），实际 calls=\(kwRestoreCalls)")

            // 18i. clearBuiltInRecoveryAlerts 遇到不可读文件或无法解析的损坏标记时绝不删除文件，避免丢失混合待恢复记录
            let unreadableDir = tempDir.appendingPathComponent("unreadable-alert-dir")
            try! FileManager.default.createDirectory(at: unreadableDir, withIntermediateDirectories: true)
            let unreadableFile = unreadableDir.appendingPathComponent("disabled-displays.json")
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: unreadableFile)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o000)], ofItemAtPath: unreadableFile.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: unreadableFile.path) }
            precondition(!PhysicalDisplays.clearBuiltInRecoveryAlerts(at: unreadableFile),
                         "读取 disabled-displays.json 失败时 clearBuiltInRecoveryAlerts 必须返回 false")
            precondition(FileManager.default.fileExists(atPath: unreadableFile.path),
                         "读取失败时绝不能删除 disabled-displays.json")

            let corruptFile = tempDir.appendingPathComponent("corrupt-disabled-displays.json")
            try! Data("{truncated-json".utf8).write(to: corruptFile)
            precondition(!PhysicalDisplays.clearBuiltInRecoveryAlerts(at: corruptFile),
                         "解析 disabled-displays.json 失败时 clearBuiltInRecoveryAlerts 必须返回 false")
            precondition(FileManager.default.fileExists(atPath: corruptFile.path),
                         "无法确认标记内容为空时绝不能删除 disabled-displays.json")

            // 18j. noAdjust 会话中手动 restorePhysicalNow(override: true) -> 断开 remove() -> 下一会话禁屏必须正常生效（disableCalls == 1）
            let nextPhysURL = tempDir.appendingPathComponent("next-session-phys.json")
            let nextSessURL = tempDir.appendingPathComponent("next-session-sess.json")
            let nextDimURL = tempDir.appendingPathComponent("next-session-dim.json")
            var nextOnlineIDs: [CGDirectDisplayID] = [7777]
            var nextRemoteActive = true
            var nextDisablePolicy = true
            var nextDisableCalls = 0

            let nextDM = DisplayManager(physicalMarkerURL: nextPhysURL, sessionMarkerURL: nextSessURL, brightnessMarkerURL: nextDimURL)
            nextDM.settleTimeScale = 0.005
            nextDM.shouldDisablePhysical = { nextDisablePolicy }
            nextDM.shouldAllowDisableBuiltIn = { true }
            nextDM.isRemoteSessionActive = { nextRemoteActive }
            nextDM.onlineDisplaysProvider = { nextOnlineIDs }
            nextDM.isMainDisplayProvider = { $0 == 9007 }
            nextDM.promoteMainHandler = { _, _ in .success }
            nextDM.virtualDisplayFactory = { _, _, _, _ in
                nextOnlineIDs = [7777, 9007]
                return FakeVirtualDisplay(displayID: 9007)
            }
            nextDM.physicalDisableHandler = { _, _, url in
                nextDisableCalls += 1
                try? JSONEncoder().encode([DisabledDisplayRecord(id: 7777, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: url)
                return .success
            }
            nextDM.physicalRestoreHandler = { _, url in
                try? FileManager.default.removeItem(at: url)
                return true
            }

            // 会话 1：noAdjust（desired == nil）期间用户手动恢复物理屏，随后断开调用 remove()
            nextDM.restorePhysicalNow(override: true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            nextRemoteActive = false
            nextDM.remove()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            precondition(nextDisableCalls == 0 && !nextDM.isBusy)

            // 会话 2：重新连入并创建虚拟屏 -> 必须正常关闭物理屏（disableCalls == 1）
            nextRemoteActive = true
            nextDisablePolicy = true
            nextDM.create(testCfg)
            let nextDeadline = Date().addingTimeInterval(2.0)
            while (!nextDM.isActive || !nextDM.physicalOff || nextDM.isBusy) && Date() < nextDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(nextDisableCalls == 1 && nextDM.physicalOff && !nextDM.isBusy,
                         "noAdjust 手动恢复并断开后，下一会话必须清除 physicalOverride 并正常禁屏（期望 1，实际 \(nextDisableCalls)）")

            // 18k. 混合标记（已在线内建告警 + 离线外接待恢复）遇只读目录：recoverIfNeeded 与 pokeAfterWake 均统一计入 3 轮总上限（严禁 1+3=4 轮）
            let mixedDir = tempDir.appendingPathComponent("ro-mixed-marker-dir")
            try! FileManager.default.createDirectory(at: mixedDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: mixedDir.path) }
            let mixedPhysURL = mixedDir.appendingPathComponent("disabled-displays.json")
            let mixedSessURL = tempDir.appendingPathComponent("mixed-sess.json")
            let mixedDimURL = tempDir.appendingPathComponent("mixed-dim.json")
            try! JSONEncoder().encode([
                DisabledDisplayRecord(id: 1, isBuiltIn: true, vendor: 0x0610, model: 0xA050, recoveryRequired: true),
                DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil),
            ]).write(to: mixedPhysURL)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: mixedDir.path)

            var mixedRestoreCalls = 0
            let mixedDM = DisplayManager(physicalMarkerURL: mixedPhysURL, sessionMarkerURL: mixedSessURL, brightnessMarkerURL: mixedDimURL)
            mixedDM.settleTimeScale = 0.005
            mixedDM.activeDisplaysProvider = { [1] }
            mixedDM.onlineDisplaysProvider = { [1] }
            mixedDM.physicalRestoreHandler = { _, _ in
                mixedRestoreCalls += 1
                return false
            }

            mixedDM.recoverIfNeeded(
                physicalMarkerURL: mixedPhysURL,
                sessionMarkerURL: mixedSessURL,
                brightnessMarkerURL: mixedDimURL,
                observeExternalChanges: false
            )
            let mixedDeadline = Date().addingTimeInterval(2.5)
            while (!mixedDM.physicalRestorePausedUntilWake || mixedDM.isBusy) && Date() < mixedDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            precondition(mixedRestoreCalls == DisplayManager.maxPhysicalRestoreRetries && !mixedDM.isBusy && mixedDM.physicalRestorePausedUntilWake,
                         "混合标记启动恢复必须严格停在 \(DisplayManager.maxPhysicalRestoreRetries) 轮（绝不 1+3=4 轮），实际 calls=\(mixedRestoreCalls)")

            // 屏幕唤醒后再测试一次混合只读标记：同样严格停在 3 轮（累计 6 轮，绝不 1+3=4 轮）
            mixedDM.pokeAfterWake()
            let wakeMixedDeadline = Date().addingTimeInterval(2.5)
            while (!mixedDM.physicalRestorePausedUntilWake || mixedDM.isBusy) && Date() < wakeMixedDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            precondition(mixedRestoreCalls == DisplayManager.maxPhysicalRestoreRetries * 2 && !mixedDM.isBusy,
                         "唤醒后混合标记恢复同样必须严格停在 \(DisplayManager.maxPhysicalRestoreRetries) 轮，实际累计 calls=\(mixedRestoreCalls)")

            // 18l. 父目录无权限（0000 / EACCES）时严禁因 fileExists 返回 false 而误判文件缺失并虚报成功；真实缺失（ENOENT）仍返回 true
            let lockedParentDir = tempDir.appendingPathComponent("no-access-parent-dir")
            try! FileManager.default.createDirectory(at: lockedParentDir, withIntermediateDirectories: true)
            let lockedPhysFile = lockedParentDir.appendingPathComponent("disabled-displays.json")
            let lockedDimFile = lockedParentDir.appendingPathComponent("dimmed-builtin.json")
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: lockedPhysFile)
            try! JSONEncoder().encode([DimmedBuiltInRecord(displayID: 1, originalBrightness: 0.7, dimmedAt: Date())]).write(to: lockedDimFile)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o000)], ofItemAtPath: lockedParentDir.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: lockedParentDir.path) }

            precondition(!PhysicalDisplays.clearBuiltInRecoveryAlerts(at: lockedPhysFile),
                         "父目录 0000（EACCES）时 clearBuiltInRecoveryAlerts 绝不能误判文件缺失返回 true")
            precondition(!PhysicalDisplays.clearMarker(at: lockedPhysFile),
                         "父目录 0000（EACCES）时 PhysicalDisplays.clearMarker 绝不能返回 true")
            precondition(!BuiltInBrightnessController.clearMarker(at: lockedDimFile),
                         "父目录 0000（EACCES）时 BuiltInBrightnessController.clearMarker 绝不能返回 true")
            precondition(!PhysicalDisplays.restore(reason: "父目录无权限测试", markerURL: lockedPhysFile),
                         "父目录 0000（EACCES）时 PhysicalDisplays.restore 必须返回 false 而非误判无标记返回 true")
            precondition(!BuiltInBrightnessController.restore(reason: "父目录无权限测试", onlineDisplayIDs: [1], markerURL: lockedDimFile, backend: mockBackend),
                         "父目录 0000（EACCES）时 BuiltInBrightnessController.restore 必须返回 false 而非误判无标记返回 true")

            let missingFile = tempDir.appendingPathComponent("truly-missing-marker.json")
            precondition(PhysicalDisplays.clearBuiltInRecoveryAlerts(at: missingFile),
                         "文件真实不存在（ENOENT）时 clearBuiltInRecoveryAlerts 应返回 true")
            precondition(PhysicalDisplays.clearMarker(at: missingFile),
                         "文件真实不存在（ENOENT）时 PhysicalDisplays.clearMarker 应返回 true")
            precondition(BuiltInBrightnessController.clearMarker(at: missingFile),
                         "文件真实不存在（ENOENT）时 BuiltInBrightnessController.clearMarker 应返回 true")
            precondition(PhysicalDisplays.restore(reason: "真实缺失标记测试", markerURL: missingFile),
                         "文件真实不存在（ENOENT）时 PhysicalDisplays.restore 应返回 true")
            precondition(BuiltInBrightnessController.restore(reason: "真实缺失标记测试", onlineDisplayIDs: [1], markerURL: missingFile, backend: mockBackend),
                         "文件真实不存在（ENOENT）时 BuiltInBrightnessController.restore 应返回 true")

            // 18m. 外屏待恢复时权限为 0000 的有效 session.json 必须完整保留（绝不因读取报 EACCES 而误删有效布局文件）
            let permSessDir = tempDir.appendingPathComponent("perm-session-preserve-dir")
            try! FileManager.default.createDirectory(at: permSessDir, withIntermediateDirectories: true)
            let permPhysURL = permSessDir.appendingPathComponent("disabled-displays.json")
            let permSessURL = permSessDir.appendingPathComponent("session.json")
            let permDimURL = permSessDir.appendingPathComponent("dimmed-builtin.json")
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: permPhysURL)
            try! JSONEncoder().encode(["2": SavedDisplayState(x: 0, y: 0, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60)]).write(to: permSessURL)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o000)], ofItemAtPath: permSessURL.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: permSessURL.path) }

            let permSessDM = DisplayManager(physicalMarkerURL: permPhysURL, sessionMarkerURL: permSessURL, brightnessMarkerURL: permDimURL)
            permSessDM.settleTimeScale = 0.005
            permSessDM.onlineDisplaysProvider = { [] }
            permSessDM.physicalRestoreHandler = { _, _ in false }
            permSessDM.recoverIfNeeded(
                physicalMarkerURL: permPhysURL,
                sessionMarkerURL: permSessURL,
                brightnessMarkerURL: permDimURL,
                observeExternalChanges: false
            )
            let permSessDeadline = Date().addingTimeInterval(2.0)
            while (!permSessDM.physicalRestorePausedUntilWake || permSessDM.isBusy) && Date() < permSessDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(FileManager.default.fileExists(atPath: permSessURL.path),
                         "外屏待恢复且 session.json 为 0000 不可读时绝不能误删有效的 session.json")
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: permSessURL.path)
            let preservedSession = try! JSONDecoder().decode([String: SavedDisplayState].self, from: Data(contentsOf: permSessURL))
            precondition(preservedSession["2"]?.width == 2560, "保留的 session.json 内容必须 100% 完好")

            // 18n. 外屏恢复失败 3 次（online=[]、physicalOff=true、paused=true）时，可读 0600 session.json 必须依然完整保留（绝不因 targets.isEmpty 误删）
            let fail3SessDir = tempDir.appendingPathComponent("fail3-session-preserve-dir")
            try! FileManager.default.createDirectory(at: fail3SessDir, withIntermediateDirectories: true)
            let fail3PhysURL = fail3SessDir.appendingPathComponent("disabled-displays.json")
            let fail3SessURL = fail3SessDir.appendingPathComponent("session.json")
            let fail3DimURL = fail3SessDir.appendingPathComponent("dimmed-builtin.json")
            try! JSONEncoder().encode([DisabledDisplayRecord(id: 2, isBuiltIn: false, vendor: 0x10AC, model: 0xD123, recoveryRequired: nil)]).write(to: fail3PhysURL)
            try! JSONEncoder().encode(["2": SavedDisplayState(x: 1920, y: 0, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60)]).write(to: fail3SessURL)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: fail3SessURL.path)

            var fail3RestoreCalls = 0
            let fail3DM = DisplayManager(physicalMarkerURL: fail3PhysURL, sessionMarkerURL: fail3SessURL, brightnessMarkerURL: fail3DimURL)
            fail3DM.settleTimeScale = 0.005
            fail3DM.onlineDisplaysProvider = { [] }
            fail3DM.physicalRestoreHandler = { _, _ in
                fail3RestoreCalls += 1
                return false
            }
            fail3DM.recoverIfNeeded(
                physicalMarkerURL: fail3PhysURL,
                sessionMarkerURL: fail3SessURL,
                brightnessMarkerURL: fail3DimURL,
                observeExternalChanges: false
            )
            let fail3Deadline = Date().addingTimeInterval(2.5)
            while (!fail3DM.physicalRestorePausedUntilWake || fail3DM.isBusy) && Date() < fail3Deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(fail3RestoreCalls == DisplayManager.maxPhysicalRestoreRetries && fail3DM.physicalOff && fail3DM.physicalRestorePausedUntilWake && !fail3DM.isBusy,
                         "外屏恢复失败 3 次后应停在退避态且退出忙态，实际 calls=\(fail3RestoreCalls)")
            precondition(FileManager.default.fileExists(atPath: fail3SessURL.path) && fail3DM.hasSavedStates,
                         "外屏恢复失败 3 次且 physicalOff=true 时，0600 session.json 与内存布局记录必须完整保留")
            let preserved0600 = try! JSONDecoder().decode([String: SavedDisplayState].self, from: Data(contentsOf: fail3SessURL))
            precondition(preserved0600["2"]?.width == 2560 && preserved0600["2"]?.x == 1920,
                         "保留的 0600 session.json 内容必须 100% 完好")
        }

        // 19. dimmed-builtin.json 删除/回滚 I/O 失败透传测试：只读目录下清理失败绝不能被静默吞错
        let roDir = tempDir.appendingPathComponent("ro-dim-dir")
        try! FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: roDir.path) }
        let roMarker = roDir.appendingPathComponent("dimmed-builtin.json")
        try! JSONEncoder().encode([DimmedBuiltInRecord(displayID: 1, originalBrightness: 0.7, dimmedAt: Date())]).write(to: roMarker)
        try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: roDir.path)

        let roRestoreOK = BuiltInBrightnessController.restore(reason: "只读目录清理失败测试", onlineDisplayIDs: [1], markerURL: roMarker, backend: mockBackend)
        precondition(!roRestoreOK, "清理 dimmed-builtin.json 发生 I/O 失败时 restore() 必须返回 false 避免误判已清干净")
        precondition(FileManager.default.fileExists(atPath: roMarker.path), "只读目录下标记文件应仍存在以供后续重试")

        print("PASS: PhysicalDisplays host-mode, built-in protection, legacy offline 1001 guard, batch verify, async recoverIfNeeded, BuiltInBrightness guards/rollback/IO-check, DisplayManager steady-drop/bounded-retry/manual recovery & clearResidualMarkers protection")
    }
}
