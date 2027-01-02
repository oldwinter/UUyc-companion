// 设备配置面板（设置窗口第一栏）：列出从 UU「全部设备」导入的设备，支持手机/平板/电脑分辨率自定义、
// 按设备记忆与槽位摘要展示、常用预设、横竖屏互换以及多机共享便携配置的导入/导出（排除单机硬件策略）
import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class WizardModel: ObservableObject {
    @Published var rows: [DeviceConfig] = [] {
        didSet {
            guard !loading else { return }
            recordDirtyRows(from: oldValue, to: rows)
            scheduleSave()
        }
    }
    @Published var rememberedByDevice: [String: RememberedDisplayChoice] = [:]
    @Published var slotsByDevice: [String: [NamedDisplaySlot]] = [:]
    @Published var expandedSlotDevices: Set<String> = []
    @Published var activeControllerName: String? = nil
    @Published var liveDisplay: LiveDisplaySnapshot? = nil
    @Published var message: String?
    @Published var hasErrorMessage = false
    @Published var trusted = false
    @Published var refreshing = false
    @Published var collapsedComputers = false
    @Published var collapsedMobiles = false
    @Published var collapsedQuickSpecs = true
    @Published var quickSpecs: [CustomQuickSpec] = CustomQuickSpec.defaults
    @Published var newSpecTitle = ""
    @Published var newSpecWidth: Int? = nil
    @Published var newSpecHeight: Int? = nil
    @Published var newSpecHiDPI = true

    /// 自动保存或导入配置成功后回调
    var onSaved: (() -> Void)?
    /// 自动保存成功后回调发生实际变更的设备名集合（供 Coordinator 立即解除旧手动覆盖并生效）
    var onSavedDevices: ((Set<String>) -> Void)?
    /// 写盘失败回滚时回调（立即清掉外层“已自动保存”提示并取消旧定时器）
    var onSaveFailed: (() -> Void)?

    private let injectedStore: ConfigStore?
    private var store: ConfigStore { injectedStore ?? ConfigStore.shared }
    private var loading = false
    private var saveWork: DispatchWorkItem?
    /// 仅追踪在当前窗口中被用户实际编辑过的设备名，落盘时按行增量合并，绝不用窗口旧快照覆盖后台并发新增设备
    private var dirtyDeviceNames: Set<String> = []

    init(forRenderSample: Bool = false, store: ConfigStore? = nil) {
        self.injectedStore = store
        if forRenderSample {
            loading = true
            trusted = true
            activeControllerName = "Windows 办公本"
            liveDisplay = LiveDisplaySnapshot(
                displayID: 11,
                pixelWidth: 1920,
                pixelHeight: 1080,
                logicalWidth: 1920,
                logicalHeight: 1080,
                refreshRate: 60,
                isMain: true,
                isActive: true,
                isAsleep: false,
                isVirtual: false,
                isBuiltIn: false,
                isHeadlessPlaceholder: true,
                vendor: PhysicalDisplays.headlessVendorID,
                model: PhysicalDisplays.headlessModelID,
                serial: 0,
                availableHiDPIModeCount: 0
            )
            rows = [
                DeviceConfig(name: "iPad Air 11\"", kind: .tablet, width: 2360, height: 1640, hiDPI: true, uuComputer: false, platform: "ios", customEnabled: true),
                DeviceConfig(name: "vivoV2545A", kind: .phone, width: 2312, height: 2504, hiDPI: true, uuComputer: false, platform: "android", customEnabled: true, aliases: ["vivo X Fold6"]),
                DeviceConfig(name: "iPhone 17 Pro", kind: .phone, width: 2622, height: 1206, hiDPI: true, uuComputer: false, platform: "ios", customEnabled: true),
                DeviceConfig(name: "Windows 办公本", kind: .computer, width: 3840, height: 2160, hiDPI: true, uuComputer: true, platform: "windows", customEnabled: true),
                DeviceConfig(name: "MacBook Pro 14\"", kind: .computer, width: 0, height: 0, hiDPI: true, uuComputer: true, platform: "macos", customEnabled: false),
            ]
            rememberedByDevice = [
                "Windows 办公本": .custom(width: 2560, height: 1440, hiDPI: true, label: "半屏", slotName: "半屏"),
            ]
            slotsByDevice = [
                "Windows 办公本": [
                    NamedDisplaySlot(name: "半屏", width: 1440, height: 1600, hiDPI: true),
                    NamedDisplaySlot(name: "全屏", width: 5120, height: 2880, hiDPI: true),
                ],
            ]
            expandedSlotDevices = ["Windows 办公本"]
            collapsedComputers = false
            collapsedMobiles = false
            collapsedQuickSpecs = true
            quickSpecs = CustomQuickSpec.defaults
            loading = false
            return
        }

        let activeStore = store ?? ConfigStore.shared
        let cfg = activeStore.config
        loading = true
        trusted = UUReader.isTrusted
        rows = cfg.devices
        rememberedByDevice = cfg.lastUsedByDevice ?? [:]
        slotsByDevice = cfg.savedSlotsByDevice ?? [:]
        quickSpecs = cfg.effectiveQuickSpecs
        loading = false
        updateDefaultCollapse()
        if rows.isEmpty && trusted {
            refreshFromUU()
        } else if !trusted {
            setStatusMessage("需要先完成授权，才能自动从 UU远程 读取设备列表。")
        }
    }

    private func cancelPendingDebouncedSave() {
        saveWork?.cancel()
        saveWork = nil
    }

    private func recordDirtyRows(from oldRows: [DeviceConfig], to newRows: [DeviceConfig]) {
        let oldByName = Dictionary(oldRows.map { ($0.name, $0) }, uniquingKeysWith: { _, latest in latest })
        for row in newRows {
            if oldByName[row.name] != row {
                dirtyDeviceNames.insert(row.name)
            }
        }
    }

    private func currentDirtyRows() -> [DeviceConfig] {
        guard !dirtyDeviceNames.isEmpty else { return [] }
        return rows.filter { dirtyDeviceNames.contains($0.name) }
    }

    private func markCommittedDirtyRows(_ committedRows: [DeviceConfig]) {
        for row in committedRows where row.isRowValidForSave {
            dirtyDeviceNames.remove(row.name)
        }
    }

    private func rollbackRowsFromStore() {
        loading = true
        rows = store.config.devices
        loading = false
        dirtyDeviceNames.removeAll()
        reloadMetadataFromStore()
    }

    private func setStatusMessage(_ text: String?) {
        hasErrorMessage = false
        message = text
    }

    private func setErrorMessage(_ text: String) {
        cancelPendingDebouncedSave()
        hasErrorMessage = true
        message = text
        onSaveFailed?()
    }

    private func clearErrorMessageIfNeeded() {
        if hasErrorMessage {
            hasErrorMessage = false
            message = nil
        }
    }

    func reloadMetadataFromStore() {
        let cfg = store.config
        rememberedByDevice = cfg.lastUsedByDevice ?? [:]
        slotsByDevice = cfg.savedSlotsByDevice ?? [:]
        quickSpecs = cfg.effectiveQuickSpecs
        // 同步外部（如菜单栏一键保存/关联别名）新增或更新的非脏设备行，绝不覆盖用户正在编辑的脏行
        let storedByName = Dictionary(cfg.devices.map { ($0.name, $0) }, uniquingKeysWith: { _, latest in latest })
        var needsSync = false
        var syncedRows = rows
        for idx in syncedRows.indices {
            let name = syncedRows[idx].name
            if !dirtyDeviceNames.contains(name), let stored = storedByName[name], syncedRows[idx] != stored {
                syncedRows[idx] = stored
                needsSync = true
            }
        }
        let existingNames = Set(syncedRows.map(\.name))
        let externalNew = cfg.devices.filter { !existingNames.contains($0.name) && !dirtyDeviceNames.contains($0.name) }
        if !externalNew.isEmpty {
            syncedRows.append(contentsOf: externalNew)
            needsSync = true
        }
        if needsSync {
            loading = true
            rows = syncedRows
            loading = false
            updateDefaultCollapse()
        }
    }

    func remembered(for deviceName: String) -> RememberedDisplayChoice? {
        if let direct = rememberedByDevice[deviceName] { return direct }
        let cfg = store.config
        return cfg.rememberedChoice(for: deviceName)
    }

    func slots(for deviceName: String) -> [NamedDisplaySlot] {
        if let direct = slotsByDevice[deviceName], !direct.isEmpty { return direct }
        return store.config.savedSlots(for: deviceName)
    }

    func toggleSlotsExpanded(for deviceName: String) {
        if expandedSlotDevices.contains(deviceName) {
            expandedSlotDevices.remove(deviceName)
        } else {
            expandedSlotDevices.insert(deviceName)
        }
    }

    func removeSlot(named slotName: String, for deviceName: String) {
        cancelPendingDebouncedSave()
        onSaveFailed?()
        let dirtyRows = currentDirtyRows()
        var changedNames: Set<String> = []
        let saved = store.update { cfg in
            changedNames = cfg.mergeEditedDeviceRows(dirtyRows, clearRememberedForEdited: true)
            _ = cfg.removeSlot(named: slotName, for: deviceName)
        }
        reloadMetadataFromStore()
        if saved {
            markCommittedDirtyRows(dirtyRows)
            if slots(for: deviceName).isEmpty {
                expandedSlotDevices.remove(deviceName)
            }
            setStatusMessage("已删除「\(deviceName)」的窗口槽位「\(slotName)」。")
            onSavedDevices?(changedNames)
            onSaved?()
        } else {
            let detail = store.lastSaveError ?? "请检查配置目录写入权限"
            Log.info("❌ 删除槽位「\(slotName)」写盘失败（已回滚）：\(detail)")
            rollbackRowsFromStore()
            setErrorMessage("删除槽位失败（已恢复原配置）：\(detail)")
        }
    }

    func removeAlias(_ alias: String, from deviceName: String) {
        cancelPendingDebouncedSave()
        onSaveFailed?()
        let otherDirtyRows = currentDirtyRows().filter { $0.name != deviceName }
        var changedNames: Set<String> = []
        let saved = store.update { cfg in
            changedNames = cfg.mergeEditedDeviceRows(otherDirtyRows, clearRememberedForEdited: true)
            if cfg.removeAlias(alias, fromDeviceNamed: deviceName) {
                changedNames.insert(deviceName)
            }
        }
        if saved {
            if let updated = store.device(named: deviceName),
               let idx = rows.firstIndex(where: { $0.name == deviceName }) {
                loading = true
                rows[idx] = updated
                loading = false
            }
            dirtyDeviceNames.remove(deviceName)
            markCommittedDirtyRows(otherDirtyRows)
            reloadMetadataFromStore()
            setStatusMessage("已从「\(deviceName)」移除别名「\(alias)」。")
            onSavedDevices?(changedNames)
            onSaved?()
        } else {
            let detail = store.lastSaveError ?? "请检查配置目录写入权限"
            Log.info("❌ 移除别名「\(alias)」写盘失败（已回滚）：\(detail)")
            rollbackRowsFromStore()
            setErrorMessage("移除别名失败（已恢复原配置）：\(detail)")
        }
    }

    func isDeviceCurrentlyConnected(_ name: String) -> Bool {
        guard let active = activeControllerName, !active.isEmpty else { return false }
        if active == name { return true }
        let normA = AppConfig.normalizeKey(active)
        let normB = AppConfig.normalizeKey(name)
        if !normA.isEmpty && normA == normB { return true }
        if let row = rows.first(where: { $0.name == name }), row.matchesAlias(active) {
            return true
        }
        return false
    }

    func updateLiveContext(controllerName: String?, liveDisplay: LiveDisplaySnapshot?) {
        if activeControllerName != controllerName {
            activeControllerName = controllerName
            // 若当前连入的是电脑组设备，自动展开电脑分组便于直观查看与修改
            if controllerName != nil,
               rows.contains(where: { $0.inComputerGroup && isDeviceCurrentlyConnected($0.name) }) {
                collapsedComputers = false
            }
        }
        if self.liveDisplay != liveDisplay {
            self.liveDisplay = liveDisplay
        }
    }

    func addCustomQuickSpec() {
        let title = newSpecTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty,
              let lw = newSpecWidth, let lh = newSpecHeight,
              let phys = DeviceConfig.physicalPixels(fromLogicalWidth: lw, logicalHeight: lh, hiDPI: newSpecHiDPI) else {
            hasErrorMessage = true
            message = "请输入快捷规格名称与有效显示大小（2x 高清为 160–8192，1x 标准为 320–16384）。"
            onSaveFailed?()
            return
        }
        cancelPendingDebouncedSave()
        onSaveFailed?()
        let dirtyRows = currentDirtyRows()
        let spec = CustomQuickSpec(title: title, width: phys.width, height: phys.height, hiDPI: newSpecHiDPI)
        var changedNames: Set<String> = []
        let saved = store.update { cfg in
            // 仅按行增量合并当前界面已编辑的脏行（无脏行时不触碰 cfg.devices），既保留刚改好的有效分辨率又绝不覆盖并发新增设备
            changedNames = cfg.mergeEditedDeviceRows(dirtyRows, clearRememberedForEdited: true)
            var list = cfg.effectiveQuickSpecs
            list.removeAll { $0.title == title }
            list.append(spec)
            cfg.customQuickSpecs = list
        }
        quickSpecs = store.config.effectiveQuickSpecs
        rememberedByDevice = store.config.lastUsedByDevice ?? [:]
        if saved {
            markCommittedDirtyRows(dirtyRows)
            newSpecTitle = ""
            newSpecWidth = nil
            newSpecHeight = nil
            setStatusMessage("已添加快捷规格「\(title)」（\(spec.displaySummary)）。")
            onSavedDevices?(changedNames)
            onSaved?()
        } else {
            let detail = store.lastSaveError ?? "请检查配置目录写入权限"
            Log.info("❌ 添加快捷规格保存失败（已回滚）：\(detail)")
            rollbackRowsFromStore()
            setErrorMessage("保存快捷规格失败（已恢复原配置）：\(detail)")
        }
    }

    func removeCustomQuickSpec(_ spec: CustomQuickSpec) {
        cancelPendingDebouncedSave()
        onSaveFailed?()
        let dirtyRows = currentDirtyRows()
        var changedNames: Set<String> = []
        let saved = store.update { cfg in
            changedNames = cfg.mergeEditedDeviceRows(dirtyRows, clearRememberedForEdited: true)
            var list = cfg.effectiveQuickSpecs
            list.removeAll { $0.id == spec.id }
            cfg.customQuickSpecs = list.isEmpty ? nil : list
        }
        quickSpecs = store.config.effectiveQuickSpecs
        rememberedByDevice = store.config.lastUsedByDevice ?? [:]
        if saved {
            markCommittedDirtyRows(dirtyRows)
            clearErrorMessageIfNeeded()
            onSavedDevices?(changedNames)
            onSaved?()
        } else {
            let detail = store.lastSaveError ?? "请检查配置目录写入权限"
            Log.info("❌ 删除快捷规格保存失败（已回滚）：\(detail)")
            rollbackRowsFromStore()
            setErrorMessage("删除快捷规格失败（已恢复原配置）：\(detail)")
        }
    }

    func resetQuickSpecsToDefaults() {
        cancelPendingDebouncedSave()
        onSaveFailed?()
        let dirtyRows = currentDirtyRows()
        var changedNames: Set<String> = []
        let saved = store.update { cfg in
            changedNames = cfg.mergeEditedDeviceRows(dirtyRows, clearRememberedForEdited: true)
            cfg.customQuickSpecs = nil
        }
        quickSpecs = store.config.effectiveQuickSpecs
        rememberedByDevice = store.config.lastUsedByDevice ?? [:]
        if saved {
            markCommittedDirtyRows(dirtyRows)
            setStatusMessage("已恢复默认 4 项常用快捷规格。")
            onSavedDevices?(changedNames)
            onSaved?()
        } else {
            let detail = store.lastSaveError ?? "请检查配置目录写入权限"
            Log.info("❌ 重置快捷规格保存失败（已回滚）：\(detail)")
            rollbackRowsFromStore()
            setErrorMessage("重置快捷规格失败（已恢复原配置）：\(detail)")
        }
    }

    /// 存在手机/平板且所有电脑端均未开启自定义、无历史记忆且未正在连入时，默认折叠电脑分组以突出移动设备
    private func updateDefaultCollapse() {
        let hasMobiles = rows.contains { !$0.inComputerGroup }
        let allComputersDefault = rows.filter { $0.inComputerGroup }.allSatisfy { dev in
            !dev.isCustomModeSelected && rememberedByDevice[dev.name] == nil && !isDeviceCurrentlyConnected(dev.name)
        }
        collapsedComputers = hasMobiles && allComputersDefault
    }

    var computers: [Binding<DeviceConfig>] { bindings { $0.inComputerGroup } }
    var mobiles: [Binding<DeviceConfig>] { bindings { !$0.inComputerGroup } }

    private func bindings(_ keep: @escaping (DeviceConfig) -> Bool) -> [Binding<DeviceConfig>] {
        rows.filter(keep).map { row in
            Binding(get: { [weak self] in self?.rows.first { $0.name == row.name } ?? row },
                    set: { [weak self] new in
                        guard let self, let i = self.rows.firstIndex(where: { $0.name == row.name }) else { return }
                        self.rows[i] = new
                    })
        }
    }

    func openUUMainWindow() {
        guard trusted else {
            message = "需要先完成授权，才能唤醒 UU远程 主界面。"
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            UUReader.showMainWindow()
        }
    }

    func forgetMemory(for deviceName: String) {
        cancelPendingDebouncedSave()
        onSaveFailed?()
        let dirtyRows = currentDirtyRows()
        var changedNames: Set<String> = []
        let saved = store.update { cfg in
            changedNames = cfg.mergeEditedDeviceRows(dirtyRows, clearRememberedForEdited: true)
            _ = cfg.forgetRememberedChoice(for: deviceName)
        }
        reloadMetadataFromStore()
        if saved {
            markCommittedDirtyRows(dirtyRows)
            clearErrorMessageIfNeeded()
            changedNames.insert(deviceName)
            onSavedDevices?(changedNames)
            onSaved?()
        } else {
            let detail = store.lastSaveError ?? "请检查配置目录写入权限"
            Log.info("❌ 忘记「\(deviceName)」设备记忆写盘失败（已回滚）：\(detail)")
            rollbackRowsFromStore()
            setErrorMessage("忘记设备记忆失败（已恢复原配置）：\(detail)")
        }
    }

    /// 将某设备的「上次记忆」直接写回为该设备的静态默认配置并清除冲突记忆条目
    func applyRememberedAsDefault(for deviceName: String) {
        cancelPendingDebouncedSave()
        onSaveFailed?()
        let otherDirtyRows = currentDirtyRows().filter { $0.name != deviceName }
        var changedNames: Set<String> = []
        let saved = store.update { cfg in
            changedNames = cfg.mergeEditedDeviceRows(otherDirtyRows, clearRememberedForEdited: true)
            if cfg.applyRememberedAsStaticDefault(for: deviceName) {
                changedNames.insert(deviceName)
            }
        }
        if saved {
            if let updated = store.device(named: deviceName),
               let idx = rows.firstIndex(where: { $0.name == deviceName }) {
                loading = true
                rows[idx] = updated
                loading = false
            }
            dirtyDeviceNames.remove(deviceName)
            markCommittedDirtyRows(otherDirtyRows)
            reloadMetadataFromStore()
            setStatusMessage("已将「\(deviceName)」的上次记忆写回为默认配置。")
            onSavedDevices?(changedNames)
            onSaved?()
        } else {
            let detail = store.lastSaveError ?? "请检查配置目录写入权限"
            Log.info("❌ 将「\(deviceName)」上次记忆写回默认失败（已回滚）：\(detail)")
            rollbackRowsFromStore()
            setErrorMessage("将记忆写回默认失败（已恢复原配置）：\(detail)")
        }
    }

    /// 读取当前真实活跃屏幕的逻辑大小与 1x/2x 状态填入指定设备并立即保存
    func applyLiveDisplay(to deviceName: String) {
        guard let live = liveDisplay ?? PhysicalDisplays.activePrimaryDisplaySnapshot() else {
            setErrorMessage("未能读取到当前活跃屏幕信息，请稍后再试。")
            return
        }
        let targetW = live.isHiDPI ? (live.pixelWidth & ~1) : live.pixelWidth
        let targetH = live.isHiDPI ? (live.pixelHeight & ~1) : live.pixelHeight
        guard DeviceConfig.validSize.contains(targetW), DeviceConfig.validSize.contains(targetH) else {
            setErrorMessage("当前屏幕规格（\(targetW)×\(targetH)）超出有效范围，无法填入。")
            return
        }
        guard let idx = rows.firstIndex(where: { $0.name == deviceName }) else { return }
        var updated = rows[idx]
        updated.customEnabled = true
        updated.width = targetW
        updated.height = targetH
        updated.hiDPI = live.isHiDPI
        rows[idx] = updated
        if saveInternal(isDebounced: false, replaceAll: false) {
            setStatusMessage("已读取当前屏幕（\(live.displaySummary)）填入「\(deviceName)」。")
        }
    }

    /// 导出多机共享便携配置（导出前先落盘当前未提交编辑，严格排除单机硬件策略与同步服务开关）
    func exportPortableProfile() {
        if !dirtyDeviceNames.isEmpty {
            _ = save()
        }
        let panel = NSSavePanel()
        panel.title = "导出设备与记忆配置（不含本机硬件策略）"
        panel.nameFieldStringValue = "uuyc-portable-profile.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let profile = store.config.exportPortableProfile()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try enc.encode(profile)
            try data.write(to: url, options: .atomic)
            setStatusMessage("已导出 \(profile.devices.count) 台设备、\(profile.lastUsedByDevice.count) 条记忆与 \(profile.savedSlotsByDevice.values.reduce(0) { $0 + $1.count }) 个槽位。")
            Log.info("导出便携配置成功：\(profile.devices.count) 台设备")
        } catch {
            setErrorMessage("导出失败：\(error.localizedDescription)")
        }
    }

    /// 导入多机共享便携配置（严格保留当前 Mac 的硬件保护、暗屏、看门狗与同步服务配置）
    func importPortableProfile() {
        let panel = NSOpenPanel()
        panel.title = "导入设备与记忆配置"
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        cancelPendingDebouncedSave()
        onSaveFailed?()
        do {
            let data = try Data(contentsOf: url)
            let profile = try JSONDecoder().decode(PortableProfile.self, from: data)
            let cfg: AppConfig = try store.tryUpdate { current in
                try current.applyPortableProfile(profile)
                return current
            }
            loading = true
            rows = cfg.devices
            rememberedByDevice = cfg.lastUsedByDevice ?? [:]
            slotsByDevice = cfg.savedSlotsByDevice ?? [:]
            quickSpecs = cfg.effectiveQuickSpecs
            loading = false
            dirtyDeviceNames.removeAll()
            updateDefaultCollapse()
            setStatusMessage("已导入 \(cfg.devices.count) 台设备与 \((cfg.lastUsedByDevice ?? [:]).count) 条记忆（已自动去重并保留本机硬件与守护策略）。")
            Log.info("导入便携配置成功：\(cfg.devices.count) 台设备")
            onSaved?()
        } catch {
            setErrorMessage("导入失败，请确认文件为有效的便携配置 JSON：\(error.localizedDescription)")
        }
    }

    /// 从 UU远程「全部设备」异步导入；保留已配置的自定义分辨率并按行自动保存
    func refreshFromUU() {
        trusted = UUReader.isTrusted
        guard trusted else {
            message = "需要先完成授权，才能读到 UU远程 里的设备。授权后点「从 UU远程 刷新设备」。"
            return
        }
        guard !refreshing else { return }
        refreshing = true
        message = "正在从 UU远程 后台读取设备列表…"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if !UUReader.hasMainWindow {
                UUReader.showMainWindow()
                Thread.sleep(forTimeInterval: 1.0)
            }
            let found = (UUReader.readDevices() ?? []).filter { !$0.isSelf }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshing = false
                self.trusted = UUReader.isTrusted
                guard !found.isEmpty else {
                    self.message = "没有读到设备列表。请打开 UU远程，点击「全部设备」页面后再点「从 UU远程 刷新设备」。"
                    return
                }
                // 在主线程回调内读取最新 rows，避免 1s 后台 AX 读取期间丢弃并发编辑或新保存的设备
                let latestRows = self.rows
                let merged: [DeviceConfig] = found.map { d in
                    let existing = latestRows.first { $0.name == d.name } ?? self.store.device(named: d.name)
                    var cfg = existing
                        ?? DeviceConfig.make(name: d.name, kind: Presets.guessKind(name: d.name, isComputerGroup: d.isComputerGroup))
                    cfg.uuComputer = d.isComputerGroup
                    cfg.platform = d.platform
                    return cfg
                }
                self.cancelPendingDebouncedSave()
                self.loading = true
                self.rows = merged
                self.loading = false
                self.dirtyDeviceNames.removeAll()
                self.updateDefaultCollapse()
                if self.saveInternal(isDebounced: false, replaceAll: true) {
                    self.setStatusMessage("已从 UU远程 同步 \(found.count) 台设备（不含这台 Mac），并已自动保存。")
                }
            }
        }
    }

    private func scheduleSave() {
        cancelPendingDebouncedSave()
        let work = DispatchWorkItem { [weak self] in
            self?.saveWork = nil
            _ = self?.saveInternal(isDebounced: true, replaceAll: false)
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    @discardableResult
    func save() -> Bool {
        saveInternal(isDebounced: false, replaceAll: false)
    }

    /// 窗口关闭或退出前立即刷盘未提交的防抖编辑，避免 0.8s 窗口内静默丢修改
    func flushPendingEdits() {
        guard saveWork != nil || !dirtyDeviceNames.isEmpty else { return }
        _ = save()
    }

    @discardableResult
    private func saveInternal(isDebounced: Bool, replaceAll: Bool) -> Bool {
        cancelPendingDebouncedSave()
        let editedRows = rows
        let dirtyRows = currentDirtyRows()
        var didChange = false
        var changedNames: Set<String> = []
        let saved = store.update { cfg in
            if replaceAll {
                didChange = cfg.applyEditedDevices(editedRows)
            } else {
                // 常规行编辑按脏行增量合并，同步清除已改设备的旧记忆防止静默覆盖默认设置
                changedNames = cfg.mergeEditedDeviceRows(dirtyRows, clearRememberedForEdited: true)
                didChange = !changedNames.isEmpty
            }
        }
        guard saved else {
            let detail = store.lastSaveError ?? "请检查配置目录写入权限"
            Log.info("❌ 保存设备配置失败（已回滚）：\(detail)")
            rollbackRowsFromStore()
            setErrorMessage("保存设备配置失败（已恢复原配置）：\(detail)")
            return false
        }
        if replaceAll {
            dirtyDeviceNames.removeAll()
        } else {
            markCommittedDirtyRows(dirtyRows)
        }
        rememberedByDevice = store.config.lastUsedByDevice ?? [:]
        // 无实际写入的空防抖回调绝不覆盖已有失败提示，也不虚闪「已自动保存」
        if isDebounced && !didChange {
            return true
        }
        clearErrorMessageIfNeeded()
        onSavedDevices?(changedNames)
        onSaved?()
        return true
    }
}

// MARK: - UU 风格的设备图标

struct AndroidGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 18
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
            var head = Path()
            head.addArc(center: p(9, 8), radius: 6 * s, startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
            head.closeSubpath()
            ctx.fill(head, with: .color(.white))
            var antenna = Path()
            antenna.move(to: p(5.6, 3.6)); antenna.addLine(to: p(4.2, 1.4))
            antenna.move(to: p(12.4, 3.6)); antenna.addLine(to: p(13.8, 1.4))
            ctx.stroke(antenna, with: .color(.white), style: StrokeStyle(lineWidth: 1.1 * s, lineCap: .round))
            for x in [6.6, 11.4] as [CGFloat] {
                ctx.fill(Path(ellipseIn: CGRect(origin: p(x - 0.8, 4.9), size: CGSize(width: 1.6 * s, height: 1.6 * s))), with: .color(.accentColor))
            }
            ctx.fill(Path(roundedRect: CGRect(origin: p(3, 9), size: CGSize(width: 12 * s, height: 7.5 * s)), cornerRadius: 1.8 * s), with: .color(.white))
        }
    }
}

struct DeviceIcon: View {
    let cfg: DeviceConfig

    var body: some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(Color.accentColor)
            .frame(width: 34, height: 34)
            .overlay(glyph.foregroundStyle(.white))
    }

    @ViewBuilder private var glyph: some View {
        switch cfg.platform ?? "" {
        case "macos", "ios": Image(systemName: "apple.logo").font(.system(size: 17, weight: .medium))
        case "android": AndroidGlyph().frame(width: 20, height: 20)
        case "win", "windows": Image(systemName: "square.grid.2x2.fill").font(.system(size: 15))
        default: Image(systemName: cfg.inComputerGroup ? "desktopcomputer" : "ipad.and.iphone").font(.system(size: 15))
        }
    }
}

// MARK: - 设备卡片

struct DeviceRow: View {
    @Binding var cfg: DeviceConfig
    var isCurrentConnected: Bool = false
    var liveDisplay: LiveDisplaySnapshot? = nil
    var remembered: RememberedDisplayChoice? = nil
    var slots: [NamedDisplaySlot] = []
    var slotsExpanded: Bool = false
    var onApplyLiveDisplay: (() -> Void)? = nil
    var onApplyRememberedAsDefault: (() -> Void)? = nil
    var onForgetMemory: (() -> Void)? = nil
    var onRemoveAlias: ((String) -> Void)? = nil
    var onToggleSlotsExpanded: (() -> Void)? = nil
    var onRemoveSlot: ((String) -> Void)? = nil

    /// 两档：不指定 / 自定义（解除电脑组限制，使用 customEnabled 独立记录，不篡改设备类型）
    private var customBinding: Binding<Bool> {
        Binding(get: { cfg.isCustomModeSelected }, set: { custom in
            if cfg.uuComputer == nil {
                cfg.uuComputer = (cfg.kind == .computer)
            }
            cfg.customEnabled = custom
        })
    }

    /// 输入框统一按「逻辑显示大小」读写，底层自动与物理像素（config.json）双向同步
    private func logicalSizeBinding(_ key: WritableKeyPath<DeviceConfig, Int>) -> Binding<Int?> {
        Binding(
            get: {
                let logical = DeviceConfig.logicalDimension(fromPhysical: cfg[keyPath: key], hiDPI: cfg.hiDPI)
                return logical == 0 ? nil : logical
            },
            set: { newValue in
                // 兼容旧版 customEnabled == nil 的电脑行：开始编辑宽高时显式锁定 customEnabled = true，防止输入中途输入框塌陷消失
                if cfg.customEnabled == nil {
                    cfg.customEnabled = true
                }
                cfg[keyPath: key] = DeviceConfig.physicalDimension(fromLogical: newValue ?? 0, hiDPI: cfg.hiDPI)
            }
        )
    }

    /// 切换 1x 标准 / 2x 高清时锁定当前逻辑显示大小不变，自动将底层物理像素 ×2 或 ÷2
    private var hiDPIBinding: Binding<Bool> {
        Binding(
            get: { cfg.hiDPI },
            set: { newHiDPI in
                if cfg.customEnabled == nil {
                    cfg.customEnabled = true
                }
                cfg.setHiDPILockingLogical(newHiDPI)
            }
        )
    }

    private func applyPreset(_ preset: ResolutionPreset) {
        cfg.customEnabled = true
        cfg.width = preset.width
        cfg.height = preset.height
        cfg.hiDPI = preset.hiDPI
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                DeviceIcon(cfg: cfg)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(cfg.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                        if isCurrentConnected {
                            HStack(spacing: 3) {
                                Circle().fill(Color.green).frame(width: 6, height: 6)
                                Text("当前连入")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.green)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.green.opacity(0.14)))
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    if cfg.isCustomModeSelected {
                        if cfg.hasSize {
                            Text(cfg.renderSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        } else if cfg.width > 0 || cfg.height > 0 {
                            Text("显示大小超出有效范围，请调整").font(.caption).foregroundStyle(.orange).lineLimit(1)
                        } else {
                            Text("待填写显示大小").font(.caption).foregroundStyle(.orange).lineLimit(1)
                        }
                    } else if cfg.hasSize {
                        Text(verbatim: "不指定（已保留 \(cfg.displaySummary)）").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("默认不调整，连入后切屏可自动记忆").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(minWidth: 132, maxWidth: .infinity, alignment: .leading)

                Picker("", selection: customBinding) {
                    Text("不指定").tag(false)
                    Text("自定义").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 110)

                if !cfg.isCustomModeSelected {
                    HStack(spacing: 8) {
                        Text("由 UU远程 或历史记忆决定")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let onApplyLiveDisplay, liveDisplay != nil {
                            Button("读取当前屏幕") { onApplyLiveDisplay() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("读取当前屏幕的显示大小与 1x/2x 状态填入该设备")
                        }
                    }
                    .frame(width: 332, alignment: .leading)
                } else {
                    HStack(spacing: 5) {
                        TextField("宽", value: logicalSizeBinding(\.width), format: .number.grouping(.never))
                            .frame(width: 52).multilineTextAlignment(.trailing)
                            .help("显示大小（逻辑宽）")
                        Text("×").foregroundStyle(.secondary)
                        TextField("高", value: logicalSizeBinding(\.height), format: .number.grouping(.never))
                            .frame(width: 52)
                            .help("显示大小（逻辑高）")

                        Button {
                            let oldW = cfg.width
                            cfg.width = cfg.height
                            cfg.height = oldW
                        } label: {
                            Image(systemName: "arrow.left.arrow.right")
                        }
                        .buttonStyle(.borderless)
                        .help("交换横竖屏宽高")
                        .disabled(cfg.width == 0 && cfg.height == 0)

                        Picker("", selection: hiDPIBinding) {
                            Text("1x").tag(false)
                            Text("2x 高清").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 98)
                        .help("保持显示大小不变，渲染像素倍增（2x）让文字更清晰")

                        Menu("预设") {
                            if let live = liveDisplay, let onApplyLiveDisplay {
                                Button("读取当前屏幕（\(live.displaySummary)）") { onApplyLiveDisplay() }
                                Divider()
                            }
                            if let suggested = Presets.suggestedPreset(for: cfg.name) {
                                Button("推荐：\(suggested.title) · \(suggested.sizeText)") { applyPreset(suggested) }
                                Divider()
                            }
                            ForEach(Presets.categories, id: \.self) { category in
                                let items = Presets.all.filter { $0.category == category }
                                Menu(category) {
                                    ForEach(items) { preset in
                                        Button("\(preset.title) · \(preset.sizeText)") {
                                            applyPreset(preset)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: 60)
                    }
                    .frame(width: 332, alignment: .leading)
                }
            }

            // P1-1：已绑定设备别名紧凑展示与单项移除
            let aliases = cfg.normalizedAliases
            if !aliases.isEmpty {
                HStack(spacing: 6) {
                    Text("别名：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(aliases, id: \.self) { alias in
                        HStack(spacing: 4) {
                            Text(verbatim: alias)
                                .font(.caption)
                                .lineLimit(1)
                            if let onRemoveAlias {
                                Button {
                                    onRemoveAlias(alias)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("移除别名「\(alias)」")
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                    Spacer(minLength: 4)
                }
                .padding(.leading, 44)
            }

            if cfg.isCustomModeSelected, let live = liveDisplay, let onApplyLiveDisplay {
                HStack(spacing: 8) {
                    Button {
                        onApplyLiveDisplay()
                    } label: {
                        Label(
                            (isCurrentConnected || !cfg.hasSize)
                                ? "读取当前屏幕（\(live.displaySummary)）"
                                : "读取当前屏幕",
                            systemImage: "display.and.arrow.down"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.link)
                    .foregroundStyle((isCurrentConnected || !cfg.hasSize) ? Color.accentColor : Color.secondary)
                    .help("一键抓取当前屏幕（\(live.displaySummary)）填入「\(cfg.name)」")
                    Spacer()
                }
                .padding(.leading, 44)
            }

            if remembered != nil || !slots.isEmpty {
                HStack(spacing: 8) {
                    if let remembered {
                        let conflicts = remembered.conflictsWithStatic(cfg)
                        let slotSuffix = remembered.slotName.map { " [\($0)]" } ?? ""
                        Label(
                            conflicts
                                ? "当前优先按上次记忆生效：\(remembered.displaySummary)\(slotSuffix)"
                                : "上次记忆：\(remembered.displaySummary)\(slotSuffix)",
                            systemImage: conflicts ? "exclamationmark.circle.fill" : "clock.arrow.circlepath"
                        )
                        .font(.caption)
                        .foregroundStyle(conflicts ? .orange : .blue)
                        if conflicts, let onApplyRememberedAsDefault {
                            Button("将记忆写回默认") { onApplyRememberedAsDefault() }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                        if let onForgetMemory {
                            Button("忘掉记忆") { onForgetMemory() }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                    if !slots.isEmpty {
                        Button {
                            onToggleSlotsExpanded?()
                        } label: {
                            HStack(spacing: 3) {
                                Text(verbatim: "已存 \(slots.count) 个窗口槽位")
                                Image(systemName: slotsExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("点击展开或收起已保存的窗口槽位列表")
                    }
                }
                .padding(.leading, 44)
            }

            // P1-7：设置页可展开槽位管理列表（展示槽位名 · 显示大小 · 1x/2x 与渲染像素，支持单项删除）
            if slotsExpanded && !slots.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(slots) { slot in
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.inset.filled")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(verbatim: slot.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text(verbatim: "· \(slot.displaySummary)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if let onRemoveSlot {
                                Button("删除") { onRemoveSlot(slot.name) }
                                    .buttonStyle(.link)
                                    .foregroundStyle(.red)
                                    .font(.caption)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                    }
                }
                .padding(.leading, 44)
                .padding(.top, 2)
            }

            if cfg.isCustomModeSelected {
                if let suspect = cfg.suspectedPhysicalInputAsLogical {
                    Button {
                        cfg.width = suspect.physicalWidth
                        cfg.height = suspect.physicalHeight
                        cfg.hiDPI = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(verbatim: "填入的是物理像素 \(suspect.physicalWidth)×\(suspect.physicalHeight) 吗？点此按 显示 \(suspect.logicalWidth)×\(suspect.logicalHeight) (2x 高清) 应用")
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.orange)
                    .padding(.leading, 44)
                } else if !cfg.hasSize && (cfg.width > 0 || cfg.height > 0) {
                    Text(verbatim: "提示：当前数值超出有效范围（暂保留上次有效配置；2x 高清显示大小支持 160–8192，1x 支持 320–16384）")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.leading, 44)
                } else if !cfg.hasSize, let suggested = Presets.suggestedPreset(for: cfg.name) {
                    Button {
                        applyPreset(suggested)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                            Text(verbatim: "检测到匹配预设：点此一键填入 \(suggested.title)（\(suggested.sizeText)）")
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.link)
                    .padding(.leading, 44)
                } else if let typo = Presets.typoSuggestion(width: cfg.logicalSize.width, height: cfg.logicalSize.height) {
                    Button {
                        cfg.width = DeviceConfig.physicalDimension(fromLogical: typo.width, hiDPI: cfg.hiDPI)
                        cfg.height = DeviceConfig.physicalDimension(fromLogical: typo.height, hiDPI: cfg.hiDPI)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "wand.and.stars")
                            Text(verbatim: "疑似误输 \(cfg.logicalSize.width)×\(cfg.logicalSize.height)，点此一键修正为 \(typo.width)×\(typo.height)")
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.orange)
                    .padding(.leading, 44)
                } else if cfg.needsEvenAlignment {
                    let aligned = cfg.effectivePixels
                    Text(verbatim: "提示：2x 高清模式下奇数渲染像素将自动对齐为偶数（实际渲染 \(aligned.width)×\(aligned.height)）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 44)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 54)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isCurrentConnected ? Color.green.opacity(0.45) : Color.primary.opacity(0.08),
                        lineWidth: isCurrentConnected ? 1.5 : 1)
        )
    }
}

struct DeviceGroupHeader: View {
    let title: String
    let count: Int
    @Binding var collapsed: Bool
    var collapsedHint: String? = nil

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { collapsed.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(verbatim: "\(count)").foregroundStyle(.secondary)
                if collapsed, let collapsedHint {
                    Text(collapsedHint).font(.caption).foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
    }
}

struct WizardView: View {
    @ObservedObject var model: WizardModel
    var openPermissions: (() -> Void)?
    var savedHint = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text("为 UU远程 已登录设备指定虚拟屏分辨率").font(.title3.bold())
                Spacer()
                if savedHint && !model.hasErrorMessage {
                    Label("已自动保存", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Button("导出配置…") { model.exportPortableProfile() }
                    .help("导出设备列表、按设备记忆、槽位与快捷规格（不含本机硬件与守护策略）")
                Button("导入配置…") { model.importPortableProfile() }
                    .help("从其他 Mac 导出的便携 JSON 恢复设备与记忆（保留本机硬件策略）")
                Button(model.refreshing ? "正在读取…" : "从 UU 刷新") { model.refreshFromUU() }
                    .disabled(model.refreshing)
            }
            if let m = model.message {
                Text(m)
                    .font(.callout)
                    .foregroundStyle(model.hasErrorMessage ? .red : .secondary)
            }
            if !model.trusted {
                Button("去授权…") { openPermissions?() }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    let computers = model.computers
                    let mobiles = model.mobiles
                    if computers.isEmpty && mobiles.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "ipad.and.iphone")
                                .font(.system(size: 36, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("暂无已同步的设备")
                                .font(.headline)
                            Text("请先在 UU远程 登录设备并切换到「全部设备」页面，然后点击下方刷新按钮；也可直接导入其他 Mac 的便携配置。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 440)
                            HStack(spacing: 10) {
                                Button("唤醒 UU远程 主界面") { model.openUUMainWindow() }
                                    .disabled(!model.trusted)
                                Button(model.refreshing ? "正在读取…" : "从 UU远程 刷新设备") { model.refreshFromUU() }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.refreshing || !model.trusted)
                            }
                        }
                        .padding(28)
                        .frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
                    } else {
                        if !mobiles.isEmpty {
                            DeviceGroupHeader(title: "手机/平板", count: mobiles.count, collapsed: $model.collapsedMobiles)
                            if !model.collapsedMobiles {
                                Text("💡 输入框统一为「显示大小」，选「2x 高清」会自动按 2 倍像素渲染让文字更锐利；也可直接从右侧「预设」一键填入。")
                                    .font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                ForEach(mobiles, id: \.wrappedValue.id) { binding in
                                    let name = binding.wrappedValue.name
                                    let mem = model.remembered(for: name)
                                    let devSlots = model.slots(for: name)
                                    DeviceRow(
                                        cfg: binding,
                                        isCurrentConnected: model.isDeviceCurrentlyConnected(name),
                                        liveDisplay: model.liveDisplay,
                                        remembered: mem,
                                        slots: devSlots,
                                        slotsExpanded: model.expandedSlotDevices.contains(name),
                                        onApplyLiveDisplay: model.liveDisplay != nil ? { model.applyLiveDisplay(to: name) } : nil,
                                        onApplyRememberedAsDefault: mem != nil ? { model.applyRememberedAsDefault(for: name) } : nil,
                                        onForgetMemory: mem != nil ? { model.forgetMemory(for: name) } : nil,
                                        onRemoveAlias: { alias in model.removeAlias(alias, from: name) },
                                        onToggleSlotsExpanded: { model.toggleSlotsExpanded(for: name) },
                                        onRemoveSlot: { slotName in model.removeSlot(named: slotName, for: name) }
                                    )
                                }
                            }
                        }
                        if !computers.isEmpty {
                            DeviceGroupHeader(
                                title: "电脑",
                                count: computers.count,
                                collapsed: $model.collapsedComputers,
                                collapsedHint: "默认不调整，切为「自定义」或远控切屏后将自动沿用"
                            )
                            if !model.collapsedComputers {
                                Text("💻 电脑端推荐直接填入期望的显示大小（如 1920×1080）并选择「2x 高清」，底层自动按 3840×2160 高清渲染，文字清晰不糊屏。")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                ForEach(computers, id: \.wrappedValue.id) { binding in
                                    let name = binding.wrappedValue.name
                                    let mem = model.remembered(for: name)
                                    let devSlots = model.slots(for: name)
                                    DeviceRow(
                                        cfg: binding,
                                        isCurrentConnected: model.isDeviceCurrentlyConnected(name),
                                        liveDisplay: model.liveDisplay,
                                        remembered: mem,
                                        slots: devSlots,
                                        slotsExpanded: model.expandedSlotDevices.contains(name),
                                        onApplyLiveDisplay: model.liveDisplay != nil ? { model.applyLiveDisplay(to: name) } : nil,
                                        onApplyRememberedAsDefault: mem != nil ? { model.applyRememberedAsDefault(for: name) } : nil,
                                        onForgetMemory: mem != nil ? { model.forgetMemory(for: name) } : nil,
                                        onRemoveAlias: { alias in model.removeAlias(alias, from: name) },
                                        onToggleSlotsExpanded: { model.toggleSlotsExpanded(for: name) },
                                        onRemoveSlot: { slotName in model.removeSlot(named: slotName, for: name) }
                                    )
                                }
                            }
                        }

                        DeviceGroupHeader(
                            title: "菜单栏常用快捷规格",
                            count: model.quickSpecs.count,
                            collapsed: $model.collapsedQuickSpecs,
                            collapsedHint: "可自定义菜单栏「切换虚拟屏规格」快捷项"
                        )
                        if !model.collapsedQuickSpecs {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(model.quickSpecs) { spec in
                                    HStack(spacing: 8) {
                                        Text(spec.title).font(.callout.weight(.medium))
                                        Text(verbatim: spec.displaySummary).font(.caption).foregroundStyle(.secondary)
                                        Spacer()
                                        Button("删除") { model.removeCustomQuickSpec(spec) }
                                            .buttonStyle(.link)
                                            .font(.caption)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
                                }
                                HStack(spacing: 6) {
                                    TextField("名称（如 1080p 高清）", text: $model.newSpecTitle)
                                        .textFieldStyle(.roundedBorder)
                                    TextField("显示宽", value: $model.newSpecWidth, format: .number.grouping(.never))
                                        .textFieldStyle(.roundedBorder).frame(width: 66)
                                    Text("×").foregroundStyle(.secondary)
                                    TextField("显示高", value: $model.newSpecHeight, format: .number.grouping(.never))
                                        .textFieldStyle(.roundedBorder).frame(width: 66)
                                    Picker("", selection: $model.newSpecHiDPI) {
                                        Text("1x").tag(false)
                                        Text("2x 高清").tag(true)
                                    }
                                    .pickerStyle(.segmented)
                                    .labelsHidden()
                                    .controlSize(.small)
                                    .frame(width: 96)
                                    Button("添加") { model.addCustomQuickSpec() }
                                    Button("恢复默认") { model.resetQuickSpecsToDefaults() }
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 4)
                            }
                        }
                    }
                }
                .padding(.trailing, 4)
            }
            .frame(minHeight: 220)
        }
        .padding(18)
    }
}
