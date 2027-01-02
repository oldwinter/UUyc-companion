// 菜单栏：状态与内建屏告警 / 折叠屏形态与槽位直达 / 横竖屏互换 (⌃⌥⌘0) / 窗口实时校准 / 切屏与记忆管理 / 隐私暗屏与物理屏开关 / 恢复 / 诊断 / 设置 / 退出
import AppKit

final class StatusBarController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let coordinator: Coordinator
    private let openSettings: (SettingsPane?) -> Void
    private let openDiagnostics: () -> Void
    private let openPermissions: () -> Void
    private let openCalibrator: () -> Void
    private let store = ConfigStore.shared
    private var manualPresetTargets: [(config: DeviceConfig, slotName: String?)] = []
    private var aliasBindTargets: [String] = []

    init(coordinator: Coordinator,
         openSettings: @escaping (SettingsPane?) -> Void,
         openDiagnostics: @escaping () -> Void = {},
         openPermissions: @escaping () -> Void = {},
         openCalibrator: @escaping () -> Void = {}) {
        self.coordinator = coordinator
        self.openSettings = openSettings
        self.openDiagnostics = openDiagnostics
        self.openPermissions = openPermissions
        self.openCalibrator = openCalibrator
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        refresh()
    }

    private enum IconBadge { case active, warning }

    private static let baseMenuBarIcon: NSImage = {
        if let image = NSImage(named: "MenuBarIconTemplate") {
            image.isTemplate = true
            image.size = NSSize(width: 18, height: 18)
            return image
        }
        return NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil)!
    }()

    private static let activeMenuBarIcon: NSImage = makeBadgedIcon(badge: .active)
    private static let warningMenuBarIcon: NSImage = makeBadgedIcon(badge: .warning)

    private static func makeBadgedIcon(badge: IconBadge) -> NSImage {
        let base = baseMenuBarIcon
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            let haloRect = NSRect(x: 11.2, y: 0.4, width: 6.4, height: 6.4)
            NSGraphicsContext.current?.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .copy
            NSColor.clear.setFill()
            NSBezierPath(ovalIn: haloRect).fill()
            NSGraphicsContext.current?.restoreGraphicsState()

            NSColor.labelColor.setFill()
            switch badge {
            case .active:
                NSBezierPath(ovalIn: NSRect(x: 12.2, y: 1.4, width: 4.4, height: 4.4)).fill()
            case .warning:
                NSBezierPath(ovalIn: NSRect(x: 11.7, y: 0.9, width: 5.4, height: 5.4)).fill()
                NSGraphicsContext.current?.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .copy
                NSColor.clear.setFill()
                NSBezierPath(rect: NSRect(x: 14.0, y: 3.1, width: 0.85, height: 2.2)).fill()
                NSBezierPath(ovalIn: NSRect(x: 13.95, y: 1.7, width: 0.95, height: 0.95)).fill()
                NSGraphicsContext.current?.restoreGraphicsState()
            }
            return true
        }
        img.isTemplate = true
        return img
    }

    func refresh() {
        let needsAttention = !UUReader.isTrusted || coordinator.display.wedged || coordinator.display.builtInRecoveryRequired
        let icon: NSImage
        if needsAttention {
            icon = StatusBarController.warningMenuBarIcon
        } else if coordinator.connected && coordinator.display.isActive {
            icon = StatusBarController.activeMenuBarIcon
        } else {
            icon = StatusBarController.baseMenuBarIcon
        }
        icon.accessibilityDescription = "UU远程伴侣"
        item.button?.image = icon
        item.button?.appearsDisabled = store.config.paused && !needsAttention
        item.button?.toolTip = "UU远程伴侣：\(coordinator.statusText)"

        if store.config.shouldShowCompactSpecInMenuBar,
           let compact = coordinator.compactMenuBarSpecLabel,
           !store.config.paused {
            item.length = NSStatusItem.variableLength
            item.button?.imagePosition = .imageLeading
            item.button?.attributedTitle = NSAttributedString(
                string: " \(compact)",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                ]
            )
        } else {
            item.length = NSStatusItem.squareLength
            item.button?.title = ""
            item.button?.attributedTitle = NSAttributedString(string: "")
            item.button?.imagePosition = .imageOnly
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        manualPresetTargets = []
        aliasBindTargets = []

        // 展开菜单栏时若正处于「已连接但未读到设备名」，顺带做一次低成本节流探查（>3s 节流，不阻塞菜单打开）
        if coordinator.connected && coordinator.controllerName == nil {
            coordinator.pokeForUnknownController(forceOpenUUWindow: false)
        }

        // 1. 状态摘要
        let status = NSMenuItem(title: coordinator.statusText, action: nil, keyEquivalent: "")
        let (primary, secondary) = coordinator.statusSummary
        let attr = NSMutableAttributedString(string: primary, attributes: [
            .font: NSFont.menuFont(ofSize: 13),
            .foregroundColor: coordinator.display.builtInRecoveryRequired ? NSColor.systemOrange : NSColor.labelColor,
        ])
        if let secondary, !secondary.isEmpty {
            attr.append(NSAttributedString(string: "\n\(secondary)", attributes: [
                .font: NSFont.menuFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        status.attributedTitle = attr
        status.isEnabled = false
        menu.addItem(status)

        if coordinator.display.builtInRecoveryRequired {
            menu.addItem(action("✅ 内建屏已恢复，清理告警", #selector(clearBuiltInAlert)))
        }
        if !UUReader.isTrusted {
            menu.addItem(action("🔑 授予辅助功能权限…", #selector(openPermissionsPanel)))
        }
        // P1-4：已连接但未读到控制端名时，顶部提供一键唤醒核对与安全高清兜底直达
        if coordinator.connected && coordinator.controllerName == nil && UUReader.isTrusted {
            menu.addItem(action("⚠️ 未读到控制端设备名 · 点此唤醒 UU远程 核对", #selector(pokeUnknownController)))
            let fallbackSpec = store.config.effectiveUnknownFallbackSpec ?? VirtualDisplaySpec.recommended1080p2x
            let fallbackCfg = fallbackSpec.toDeviceConfig(defaultName: "未识别设备兜底")
            if !matchesActiveDisplay(fallbackCfg) {
                menu.addItem(action("立即套用默认高清兜底（\(fallbackSpec.displaySummary)）", #selector(applyUnknownFallbackNow)))
            }
        }
        menu.addItem(.separator())

        // 2. 当前控制端直达形态（折叠屏多形态）与已保存窗口槽位（一级直达，减少展开二级菜单停留）
        var shownVariantDeviceAtTopLevel: String? = nil
        if let activeName = coordinator.controllerName {
            let canonicalName = coordinator.canonicalCurrentDeviceName ?? activeName
            let variants = Presets.variants(for: activeName).isEmpty
                ? Presets.variants(for: canonicalName)
                : Presets.variants(for: activeName)
            let slots = store.config.savedSlots(for: activeName)
            var addedDirectSection = false

            if !variants.isEmpty {
                shownVariantDeviceAtTopLevel = activeName
                menu.addItem(headerItem("\(canonicalName) · 形态直达"))
                for preset in variants {
                    let cfg = DeviceConfig(name: canonicalName, kind: .phone, width: preset.width, height: preset.height, hiDPI: preset.hiDPI, customEnabled: true)
                    let shortTitle = preset.title.replacingOccurrences(of: "\(canonicalName) ", with: "")
                    addManualOption(to: menu, title: "\(shortTitle) · \(preset.sizeText)", config: cfg, slotName: nil, checked: matchesActiveDisplay(cfg))
                }
                addedDirectSection = true
            }

            if !slots.isEmpty {
                menu.addItem(headerItem("\(canonicalName) · 已保存槽位"))
                for slot in slots {
                    let cfg = slot.toDeviceConfig(deviceName: canonicalName)
                    addManualOption(to: menu, title: "\(slot.name) · \(slot.displaySummary)", config: cfg, slotName: slot.name, checked: matchesActiveDisplay(cfg))
                }
                addedDirectSection = true
            }

            if addedDirectSection {
                menu.addItem(.separator())
            }
        }

        // 3. 实时高频直达区：1x↔2x 高清切换 + 前 2~3 个最常用高清快捷规格 + 横竖屏互换 (⌃⌥⌘0) + 窗口校准
        if (coordinator.connected || coordinator.display.isActive),
           let hiInfo = coordinator.currentHiDPIToggleInfo {
            let hiItem = action(hiInfo.menuTitle, #selector(toggleCurrentHiDPI))
            hiItem.isEnabled = hiInfo.canToggle
            menu.addItem(hiItem)
        }

        let topQuickLimit = shownVariantDeviceAtTopLevel != nil ? 2 : 3
        let topQuickSpecs = Array(store.config.effectiveQuickSpecs.prefix(topQuickLimit))
        if !topQuickSpecs.isEmpty {
            menu.addItem(headerItem("常用规格直达"))
            for spec in topQuickSpecs {
                let cfg = spec.toDeviceConfig()
                addManualOption(to: menu, title: "\(spec.title) · \(spec.displaySummary)", config: cfg, slotName: nil, checked: matchesActiveDisplay(cfg))
            }
            menu.addItem(.separator())
        }

        if coordinator.canSwapOrientation {
            let swapTitle = coordinator.swappedSizeText.map { "横竖屏互换 (→ 显示 \($0))  ⌃⌥⌘0" } ?? "横竖屏互换  ⌃⌥⌘0"
            menu.addItem(action(swapTitle, #selector(swapOrientation)))
        }
        menu.addItem(action("适配当前窗口大小…", #selector(openWindowCalibrator)))

        // P1-1：未知设备保存 / 关联到已有设备别名；已知设备规格变动时一键回写为默认
        if let name = coordinator.controllerName {
            if coordinator.isCurrentDeviceUnknown {
                if coordinator.display.isActive {
                    menu.addItem(action("为「\(name)」保存当前规格（新设备）", #selector(saveCurrentSpecForDevice)))
                }
                if !store.config.devices.isEmpty {
                    menu.addItem(buildBindAliasSubmenu(for: name))
                }
            } else if coordinator.canSaveCurrentSpecAsDefaultForKnownDevice,
                      let canonical = coordinator.canonicalCurrentDeviceName {
                menu.addItem(action("将当前规格设为「\(canonical)」默认", #selector(updateKnownDeviceDefault)))
            }
        }

        // 4. 切换虚拟屏规格二级菜单（避免与一级形态直达重复堆叠）
        menu.addItem(buildSwitchSpecSubmenu(excludeVariantDeviceName: shownVariantDeviceAtTopLevel))

        // 5. 当前设备记忆操作
        if let activeController = coordinator.controllerName {
            let canonical = coordinator.canonicalCurrentDeviceName ?? activeController
            if coordinator.hasRememberedForCurrentDevice {
                menu.addItem(action("忘记「\(canonical)」上次记忆", #selector(forgetCurrentDeviceMemory)))
            }
            let noAdjItem = action("本次 / 「\(canonical)」恢复为不调整", #selector(selectNoAdjust))
            noAdjItem.state = coordinator.sessionNoAdjust ? .on : .off
            menu.addItem(noAdjItem)
        }

        let rememberItem = action("自动记住各设备上次分辨率", #selector(toggleRememberLastResolution))
        rememberItem.state = store.config.shouldRememberLastResolution ? .on : .off
        menu.addItem(rememberItem)

        menu.addItem(.separator())

        // 6. 核心开关（按主机形态适配内建屏隐私暗屏）
        let autoVirtual = action("自动准备虚拟屏", #selector(toggleAutoVirtual))
        autoVirtual.state = store.config.paused ? .off : .on
        menu.addItem(autoVirtual)

        let hostProfile = PhysicalDisplays.currentHostProfile()
        if hostProfile.supportsBuiltInControls {
            let dimItem = action("远程时内建屏隐私暗屏（背光归零）", #selector(toggleDimBuiltIn))
            dimItem.state = store.config.shouldDimBuiltInDisplay ? .on : .off
            menu.addItem(dimItem)
        }

        let physicalTitle = hostProfile.supportsBuiltInControls && !store.config.shouldAllowDisableBuiltIn
            ? "远程时关闭外接物理屏（保护内建屏）"
            : "远程时只保留虚拟屏"
        let physical = action(physicalTitle, #selector(toggleDisablePhysical))
        physical.state = store.config.shouldDisablePhysical ? .on : .off
        menu.addItem(physical)

        if coordinator.needsRecovery {
            menu.addItem(.separator())
            menu.addItem(action("⚠️ 立即恢复所有屏幕 (⌃⌥⌘9)", #selector(restorePhysicalNow)))
        }

        menu.addItem(.separator())
        menu.addItem(action("打开 UU远程 主界面", #selector(openUURemote)))
        menu.addItem(action("诊断与日志…", #selector(openDiagnosticsPanel)))
        menu.addItem(action("设置…", #selector(reconfigure), key: ","))
        menu.addItem(.separator())
        menu.addItem(action("完全退出", #selector(quit), key: "q"))
    }

    private func matchesActiveDisplay(_ cfg: DeviceConfig) -> Bool {
        guard coordinator.display.isActive, let current = coordinator.display.current else { return false }
        let a = current.effectivePixels
        let b = cfg.effectivePixels
        return a.width == b.width && a.height == b.height && current.hiDPI == cfg.hiDPI
    }

    private func addManualOption(to targetMenu: NSMenu, title: String, config: DeviceConfig, slotName: String?, checked: Bool) {
        let idx = manualPresetTargets.count
        manualPresetTargets.append((config, slotName))
        let it = action(title, #selector(selectManualPreset(_:)))
        it.tag = idx
        it.state = checked ? .on : .off
        targetMenu.addItem(it)
    }

    private func headerItem(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    private func buildBindAliasSubmenu(for unknownName: String) -> NSMenuItem {
        let root = NSMenuItem(title: "关联「\(unknownName)」到已有设备…", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        sub.addItem(headerItem("选择要合并使用的主设备"))
        for dev in store.config.devices {
            let idx = aliasBindTargets.count
            aliasBindTargets.append(dev.name)
            let suffix = dev.shouldApplyStaticResolution ? " · \(dev.displaySummary)" : " · 默认不调整"
            let it = action("\(dev.name)\(suffix)", #selector(bindAliasToDevice(_:)))
            it.tag = idx
            sub.addItem(it)
        }
        root.submenu = sub
        return root
    }

    private func buildSwitchSpecSubmenu(excludeVariantDeviceName: String? = nil) -> NSMenuItem {
        let root = NSMenuItem(title: "切换虚拟屏规格", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false

        let variantName = coordinator.controllerName
            ?? store.config.devices.first(where: { !Presets.variants(for: $0.name).isEmpty })?.name
        if let vName = variantName, vName != excludeVariantDeviceName {
            let variants = Presets.variants(for: vName)
            if !variants.isEmpty {
                sub.addItem(headerItem("\(vName) 形态"))
                for preset in variants {
                    let cfg = DeviceConfig(name: vName, kind: .phone, width: preset.width, height: preset.height, hiDPI: preset.hiDPI, customEnabled: true)
                    addManualOption(to: sub, title: "\(preset.title) · \(preset.sizeText)", config: cfg, slotName: nil, checked: matchesActiveDisplay(cfg))
                }
                sub.addItem(.separator())
            }
        }

        let configured = store.config.devices.filter { $0.hasSize }
        if !configured.isEmpty {
            sub.addItem(headerItem("已配置设备"))
            for dev in configured {
                let canonicalCurrent = coordinator.canonicalCurrentDeviceName
                let isCurrentAuto = coordinator.manualOverride == nil && canonicalCurrent == dev.name && matchesActiveDisplay(dev)
                let isCurrentManual = coordinator.manualOverride?.name == dev.name && matchesActiveDisplay(dev)
                addManualOption(to: sub, title: "\(dev.name) · \(dev.displaySummary)", config: dev, slotName: nil, checked: isCurrentAuto || isCurrentManual)
            }
            sub.addItem(.separator())
        }

        sub.addItem(headerItem("全部常用快捷规格"))
        for spec in store.config.effectiveQuickSpecs {
            let cfg = spec.toDeviceConfig()
            let checked = coordinator.manualOverride != nil && matchesActiveDisplay(cfg)
            addManualOption(to: sub, title: "\(spec.title) · \(spec.displaySummary)", config: cfg, slotName: nil, checked: checked)
        }

        sub.addItem(.separator())
        let noAdj = action("本机屏幕 / 不调整", #selector(selectNoAdjust))
        noAdj.state = (!coordinator.display.isActive && coordinator.connected) || coordinator.sessionNoAdjust ? .on : .off
        sub.addItem(noAdj)

        let autoItem = action("恢复自动按设备匹配", #selector(restoreAutoMatch))
        autoItem.state = (coordinator.manualOverride == nil && !coordinator.sessionNoAdjust) ? .on : .off
        autoItem.isEnabled = (coordinator.manualOverride != nil || coordinator.sessionNoAdjust)
        sub.addItem(autoItem)

        root.submenu = sub
        return root
    }

    private func action(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        it.target = self
        return it
    }

    @objc private func selectManualPreset(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard manualPresetTargets.indices.contains(idx) else { return }
        let target = manualPresetTargets[idx]
        coordinator.applyManualOverride(target.config, slotName: target.slotName, remember: true)
    }

    @objc private func restoreAutoMatch() {
        coordinator.applyManualOverride(nil)
    }

    @objc private func selectNoAdjust() {
        coordinator.selectNoAdjustForCurrentSession(remember: true)
    }

    @objc private func forgetCurrentDeviceMemory() {
        coordinator.forgetRememberedForCurrentDevice()
    }

    @objc private func saveCurrentSpecForDevice() {
        coordinator.saveCurrentSpecForCurrentDevice()
    }

    @objc private func bindAliasToDevice(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard aliasBindTargets.indices.contains(idx) else { return }
        _ = coordinator.bindCurrentDeviceAsAlias(to: aliasBindTargets[idx])
    }

    @objc private func updateKnownDeviceDefault() {
        _ = coordinator.updateKnownDeviceDefaultToCurrentSpec()
    }

    @objc private func pokeUnknownController() {
        coordinator.pokeForUnknownController(forceOpenUUWindow: true)
    }

    @objc private func applyUnknownFallbackNow() {
        _ = coordinator.applyUnknownDeviceFallbackNow()
    }

    @objc private func toggleRememberLastResolution() {
        coordinator.setRememberLastResolution(!store.config.shouldRememberLastResolution)
    }

    @objc private func toggleCurrentHiDPI() {
        _ = coordinator.toggleCurrentHiDPI()
    }

    @objc private func swapOrientation() { coordinator.swapOrientation() }

    @objc private func openWindowCalibrator() { openCalibrator() }

    @objc private func toggleAutoVirtual() { coordinator.setPaused(!store.config.paused) }

    @objc private func toggleDimBuiltIn() { coordinator.setDimBuiltInDisplay(!store.config.shouldDimBuiltInDisplay) }

    @objc private func toggleDisablePhysical() { coordinator.setDisablePhysical(!store.config.shouldDisablePhysical) }

    @objc private func restorePhysicalNow() { coordinator.restorePhysical() }

    @objc private func clearBuiltInAlert() { coordinator.clearBuiltInRecoveryAlert() }

    @objc private func openUURemote() {
        DispatchQueue.global(qos: .userInitiated).async {
            let shown = UUReader.showMainWindow()
            DispatchQueue.main.async {
                if !shown {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/UURemote.app"))
                }
                if let app = UUReader.app {
                    app.activate(options: .activateAllWindows)
                }
            }
        }
    }

    @objc private func openDiagnosticsPanel() { openDiagnostics() }

    @objc private func openPermissionsPanel() { openPermissions() }

    @objc private func reconfigure() { openSettings(coordinator.preferredSettingsPane) }

    @objc private func quit() {
        // 看门狗必须在 applicationShouldTerminate 完成显示器还原后再停，绝不能在退屏前提前卸载兜底安全网
        NSApp.terminate(nil)
    }
}
