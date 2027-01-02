import Foundation

@main struct ConfigTests {
    static func main() {
        // === 原有回归测试 ===
        // 1. HiDPI 奇数像素偶数对齐，避免半像素缩放失真
        let oddHiDPI = DeviceConfig(name: "Test Phone", kind: .phone, width: 2313, height: 2505, hiDPI: true)
        precondition(oddHiDPI.needsEvenAlignment)
        precondition(oddHiDPI.effectivePixels.width == 2312)
        precondition(oddHiDPI.effectivePixels.height == 2504)
        precondition(oddHiDPI.sizeLabel == "2312×2504 高清")

        let oddNonHiDPI = DeviceConfig(name: "Test Monitor", kind: .tablet, width: 2313, height: 2505, hiDPI: false)
        precondition(!oddNonHiDPI.needsEvenAlignment)
        precondition(oddNonHiDPI.effectivePixels.width == 2313)
        precondition(oddNonHiDPI.effectivePixels.height == 2505)

        let evenHiDPI = DeviceConfig(name: "vivo X Fold6", kind: .phone, width: 2312, height: 2504, hiDPI: true)
        precondition(!evenHiDPI.needsEvenAlignment)
        precondition(evenHiDPI.effectivePixels == (2312, 2504))

        // 2. 常见误输提示与设备预设匹配
        let typo1 = Presets.typoSuggestion(width: 1980, height: 1080)
        precondition(typo1?.width == 1920 && typo1?.height == 1080)
        let typo2 = Presets.typoSuggestion(width: 2560, height: 1400)
        precondition(typo2?.width == 2560 && typo2?.height == 1440)
        precondition(Presets.typoSuggestion(width: 1920, height: 1080) == nil)

        let foldPreset = Presets.suggestedPreset(for: "vivo X Fold6")
        precondition(foldPreset?.width == 2312 && foldPreset?.height == 2504 && foldPreset?.hiDPI == true)

        // 3. 按行独立保存：某一行正在输入半截数字（无效），另一行的合法修改仍能正常保存
        let prev = [
            DeviceConfig(name: "iPad", kind: .tablet, width: 2360, height: 1640, hiDPI: true),
            DeviceConfig(name: "Phone", kind: .phone, width: 2400, height: 1080, hiDPI: true),
        ]
        let edited = [
            DeviceConfig(name: "iPad", kind: .tablet, width: 19, height: 0, hiDPI: true),      // 半截输入，无效
            DeviceConfig(name: "Phone", kind: .phone, width: 2312, height: 2504, hiDPI: false), // 合法修改
        ]
        let merged = ConfigStore.mergeValidDevices(edited: edited, previous: prev)
        precondition(merged[0].width == 2360 && merged[0].height == 1640, "半截无效行应回退保留旧配置")
        precondition(merged[1].width == 2312 && merged[1].height == 2504 && merged[1].hiDPI == false, "另一行合法改动必须独立生效")

        // 4. FNV-1a 序列号稳定性
        let s1 = DeviceConfig.stableSerial(name: "vivo X Fold6", pixelWidth: 2312, pixelHeight: 2504, hiDPI: true)
        let s2 = DeviceConfig.stableSerial(name: "vivo X Fold6", pixelWidth: 2312, pixelHeight: 2504, hiDPI: true)
        let s3 = DeviceConfig.stableSerial(name: "vivo X Fold6", pixelWidth: 2504, pixelHeight: 2312, hiDPI: true)
        let s4 = DeviceConfig.stableSerial(name: "vivo X Fold6", pixelWidth: 2312, pixelHeight: 2504, hiDPI: false)
        let s5 = DeviceConfig.stableSerial(name: "vivo X Fold6", pixelWidth: 2312, pixelHeight: 2504, hiDPI: true, salt: 1)
        precondition(s1 == s2 && s1 != 0 && s1 != UInt32.max)
        precondition(s1 != s3 && s1 != s4 && s1 != s5)

        // 5. 逻辑像素摘要、方向文案、折叠屏多形态变体与预设匹配
        precondition(evenHiDPI.logicalSize == (1156, 1252))
        precondition(evenHiDPI.orientationLabel == "竖屏")
        precondition(evenHiDPI.renderSummary == "渲染 2312×2504 · 竖屏")
        precondition(evenHiDPI.detailSummary == "渲染 2312×2504 · 竖屏")
        precondition(evenHiDPI.displaySummary == "显示 1156×1252 · 2x 高清 (2312×2504)")

        let landscapeDev = DeviceConfig(name: "iPad Air", kind: .tablet, width: 2360, height: 1640, hiDPI: true)
        precondition(landscapeDev.logicalSize == (1180, 820))
        precondition(landscapeDev.orientationLabel == "横屏")

        let squareDev = DeviceConfig(name: "Square", kind: .tablet, width: 2000, height: 2000, hiDPI: false)
        precondition(squareDev.logicalSize == (2000, 2000))
        precondition(squareDev.orientationLabel == "方屏")
        precondition(squareDev.displaySummary == "显示 2000×2000 · 1x 标准")

        let foldVariants = Presets.variants(for: "vivo X Fold6")
        precondition(foldVariants.count == 4, "vivo X Fold6 应提供内外横竖 4 种预设形态")
        precondition(foldVariants.contains { $0.width == 1080 && $0.height == 2520 })
        precondition(Presets.variants(for: "OPPO Find N5").count == 2)

        precondition(Presets.typoSuggestion(width: 2560, height: 1660)?.height == 1664)
        precondition(Presets.typoSuggestion(width: 1920, height: 1280)?.height == 1200)
        precondition(Presets.suggestedPreset(for: "MacBook Pro 16")?.width == 3456)
        let winSuggested = Presets.suggestedPreset(for: "Desktop PC")
        precondition(winSuggested?.width == 3840 && winSuggested?.height == 2160 && winSuggested?.hiDPI == true,
                     "Desktop PC 默认应推荐 1080p 高清 · 2x HiDPI (3840×2160)，实际 \(String(describing: winSuggested))")
        precondition(Presets.suggestedPreset(for: "home win11")?.logicalSize.width == 1920 && Presets.suggestedPreset(for: "home win11")?.logicalSize.height == 1080)
        precondition(Presets.suggestedPreset(for: "Xiaomi Pad 7")?.width == 3200)

        // 6. 多盐值确定性序列号
        let saltedA = (UInt32(0)...4).map {
            DeviceConfig.stableSerial(name: "vivo X Fold6", pixelWidth: 2312, pixelHeight: 2504, hiDPI: true, salt: $0)
        }
        let saltedB = (UInt32(0)...4).map {
            DeviceConfig.stableSerial(name: "vivo X Fold6", pixelWidth: 2312, pixelHeight: 2504, hiDPI: true, salt: $0)
        }
        precondition(saltedA == saltedB && Set(saltedA).count == 5)

        // === v1.5.0 新增测试 ===
        // 7. 电脑组解锁 + 默认 0×0 不调整 + 显式禁用不调整
        let defaultPC = DeviceConfig(name: "Desktop PC", kind: .computer, width: 0, height: 0, uuComputer: true)
        precondition(!defaultPC.shouldApplyStaticResolution, "电脑默认 0×0 不调整")

        let configuredPC = DeviceConfig(name: "Desktop PC", kind: .computer, width: 2560, height: 1440, hiDPI: false, uuComputer: true)
        precondition(configuredPC.shouldApplyStaticResolution, "电脑一旦填了分辨率必须解除 kind!=.computer 硬拦截并生效")

        let explicitlyDisabledPC = DeviceConfig(name: "Desktop PC", kind: .computer, width: 2560, height: 1440, hiDPI: false, uuComputer: true, customEnabled: false)
        precondition(!explicitlyDisabledPC.shouldApplyStaticResolution, "显式切为「不指定」时不生效，保留历史宽高")

        // 8. 匹配优先级：当前会话显式操作 → lastUsedByDevice（开启记忆时）→ 静态配置 → 未知设备回退 → 不调整
        var appCfg = AppConfig()
        appCfg.devices = [
            DeviceConfig(name: "Desktop PC", kind: .computer, width: 1920, height: 1080, hiDPI: false, uuComputer: true),
            DeviceConfig(name: "iPad Air", kind: .tablet, width: 2360, height: 1640, hiDPI: true, uuComputer: false),
        ]
        appCfg.rememberLastResolution = true

        // 8a. 仅静态配置（电脑组已解锁！）
        let pStatic = DisplayResolutionResolver.resolve(controllerName: "Desktop PC", config: appCfg, sessionOverride: nil, sessionNoAdjust: false)
        if case .useConfig(let c, .staticDeviceConfig) = pStatic {
            precondition(c.width == 1920 && c.height == 1080)
        } else {
            preconditionFailure("已填分辨率的电脑应走静态配置，实际 \(pStatic)")
        }

        // 8b. 写入 lastUsedByDevice 后，记忆优先于静态配置（且支持不在静态列表中的未知电脑/手机）
        appCfg.recordChoice(.custom(width: 2560, height: 1440, hiDPI: true, label: "半屏", slotName: "半屏", updatedAt: Date(timeIntervalSince1970: 200)), for: "Desktop PC")
        appCfg.recordChoice(.custom(width: 2800, height: 1600, hiDPI: true, label: "外接窗口", updatedAt: Date(timeIntervalSince1970: 300)), for: "Unknown Laptop")

        let pMem = DisplayResolutionResolver.resolve(controllerName: "Desktop PC", config: appCfg, sessionOverride: nil, sessionNoAdjust: false)
        if case .useConfig(let c, .rememberedLastUsed) = pMem {
            precondition(c.width == 2560 && c.height == 1440 && c.hiDPI == true)
        } else {
            preconditionFailure("开启记忆时 lastUsedByDevice 应优先于静态配置")
        }

        let pUnknownRemembered = DisplayResolutionResolver.resolve(controllerName: "Unknown Laptop", config: appCfg, sessionOverride: nil, sessionNoAdjust: false)
        if case .useConfig(let c, .rememberedLastUsed) = pUnknownRemembered {
            precondition(c.width == 2800 && c.height == 1600)
        } else {
            preconditionFailure("不在静态列表但有记忆的设备应自动沿用记忆")
        }

        // 8c. 当前会话显式操作优先于记忆；sessionNoAdjust 最高优先
        let overrideCfg = DeviceConfig(name: "Desktop PC", kind: .computer, width: 1600, height: 900, hiDPI: false)
        let pSession = DisplayResolutionResolver.resolve(controllerName: "Desktop PC", config: appCfg, sessionOverride: overrideCfg, sessionNoAdjust: false)
        if case .useConfig(let c, .sessionOverride) = pSession {
            precondition(c.width == 1600 && c.height == 900)
        } else {
            preconditionFailure("当前会话显式操作必须最高优先")
        }
        let pSessionNoAdj = DisplayResolutionResolver.resolve(controllerName: "Desktop PC", config: appCfg, sessionOverride: overrideCfg, sessionNoAdjust: true)
        if case .noAdjust = pSessionNoAdj { } else { preconditionFailure("sessionNoAdjust 必须返回 noAdjust") }

        // 8d. 记为 .noAdjust 覆盖静态配置，避免下次强行切屏
        appCfg.recordChoice(.noAdjust(updatedAt: Date(timeIntervalSince1970: 400)), for: "iPad Air")
        let pMemNoAdj = DisplayResolutionResolver.resolve(controllerName: "iPad Air", config: appCfg, sessionOverride: nil, sessionNoAdjust: false)
        if case .noAdjust = pMemNoAdj { } else { preconditionFailure("记住 .noAdjust 时不应切屏，实际 \(pMemNoAdj)") }

        // 8e. 关闭 rememberLastResolution 后回落到静态配置
        appCfg.rememberLastResolution = false
        let pNoMem = DisplayResolutionResolver.resolve(controllerName: "iPad Air", config: appCfg, sessionOverride: nil, sessionNoAdjust: false)
        if case .useConfig(let c, .staticDeviceConfig) = pNoMem {
            precondition(c.width == 2360 && c.height == 1640)
        } else {
            preconditionFailure("关闭记忆后应回落到静态配置")
        }

        // 8f. 未知控制端容错回退最近一次自定义规格（fallbackToLastOnUnknown）
        appCfg.rememberLastResolution = true
        appCfg.fallbackToLastOnUnknown = true
        let pFallback = DisplayResolutionResolver.resolve(controllerName: nil, config: appCfg, sessionOverride: nil, sessionNoAdjust: false, allowUnknownFallback: true)
        if case .useConfig(let c, .fallbackMostRecent) = pFallback {
            precondition(c.name == "Unknown Laptop" && c.width == 2800 && c.height == 1600, "应回退最近一次有效 custom 规格（跳过 .noAdjust），实际 \(c)")
        } else {
            preconditionFailure("开启 fallbackToLastOnUnknown 后应回退最近一次规格")
        }

        // 9. 多槽位增改删
        appCfg.upsertSlot(NamedDisplaySlot(name: "半屏", width: 1441, height: 1601, hiDPI: true), for: "Desktop PC")
        appCfg.upsertSlot(NamedDisplaySlot(name: "全屏", width: 2560, height: 1440, hiDPI: false), for: "Desktop PC")
        precondition(appCfg.savedSlots(for: "Desktop PC").count == 2)
        precondition(appCfg.savedSlots(for: "Desktop PC")[0].width == 1440 && appCfg.savedSlots(for: "Desktop PC")[0].height == 1600, "槽位 HiDPI 应自动偶数对齐")
        appCfg.upsertSlot(NamedDisplaySlot(name: "半屏", width: 1600, height: 1600, hiDPI: true), for: "Desktop PC")
        precondition(appCfg.savedSlots(for: "Desktop PC").count == 2 && appCfg.savedSlots(for: "Desktop PC")[0].width == 1600)
        appCfg.removeSlot(named: "半屏", for: "Desktop PC")
        precondition(appCfg.savedSlots(for: "Desktop PC").count == 1)

        // 10. PortableProfile 导出与导入：严格排除单机硬件策略与服务开关
        var sourceMac = AppConfig()
        sourceMac.devices = [configuredPC, landscapeDev]
        sourceMac.recordChoice(.custom(width: 2560, height: 1440, hiDPI: true, label: "全屏"), for: "Desktop PC")
        sourceMac.upsertSlot(NamedDisplaySlot(name: "全屏", width: 2560, height: 1440, hiDPI: true), for: "Desktop PC")
        sourceMac.customQuickSpecs = [CustomQuickSpec(title: "自定义 3:2", width: 2400, height: 1600, hiDPI: true)]
        sourceMac.disablePhysical = true
        sourceMac.allowDisableBuiltIn = true
        sourceMac.dimBuiltInDisplay = true
        sourceMac.watchdogEnabled = true
        sourceMac.keepWarmDevice = "iPad Air"
        sourceMac.windowSyncEnabled = true
        sourceMac.windowSyncBindAll = true
        sourceMac.windowSyncPort = 19999

        let portable = sourceMac.exportPortableProfile()
        let encodedData = try! JSONEncoder().encode(portable)
        let encodedJSON = String(data: encodedData, encoding: .utf8)!
        precondition(!encodedJSON.contains("disablePhysical"))
        precondition(!encodedJSON.contains("allowDisableBuiltIn"))
        precondition(!encodedJSON.contains("dimBuiltInDisplay"))
        precondition(!encodedJSON.contains("watchdogEnabled"))
        precondition(!encodedJSON.contains("keepWarmDevice"))
        precondition(!encodedJSON.contains("windowSync"))

        var targetMac = AppConfig()
        targetMac.disablePhysical = false
        targetMac.allowDisableBuiltIn = false
        targetMac.dimBuiltInDisplay = false
        targetMac.watchdogEnabled = false
        targetMac.keepWarmDevice = nil
        targetMac.windowSyncEnabled = false
        targetMac.windowSyncBindAll = false
        targetMac.windowSyncPort = 18421

        let decodedPortable = try! JSONDecoder().decode(PortableProfile.self, from: encodedData)
        try! targetMac.applyPortableProfile(decodedPortable)
        precondition(targetMac.devices.count == 2)
        precondition(targetMac.rememberedChoice(for: "Desktop PC")?.width == 2560)
        precondition(targetMac.savedSlots(for: "Desktop PC").count == 1)
        precondition(targetMac.effectiveQuickSpecs.first?.title == "自定义 3:2")
        // 严格校验目标机单机硬件策略纹丝不动！
        precondition(targetMac.shouldDisablePhysical == false)
        precondition(targetMac.shouldAllowDisableBuiltIn == false)
        precondition(targetMac.shouldDimBuiltInDisplay == false)
        precondition(targetMac.shouldRunWatchdog == false)
        precondition(targetMac.keepWarmDevice == nil)
        precondition(targetMac.isWindowSyncEnabled == false)
        precondition(targetMac.shouldWindowSyncBindAll == false)
        precondition(targetMac.effectiveWindowSyncPort == 18421)

        // 10b. 回归测试：PortableProfile 重名设备/重名槽位/越界尺寸清洗 + schemaVersion 校验 + mergeValidDevices 重名防崩溃
        let badSchema = PortableProfile(schemaVersion: 99, devices: [], lastUsedByDevice: [:], savedSlotsByDevice: [:], customQuickSpecs: [])
        do {
            try targetMac.applyPortableProfile(badSchema)
            preconditionFailure("不支持的 schemaVersion=99 必须抛出错误")
        } catch let err as PortableProfileError {
            precondition(err == .unsupportedSchemaVersion(99))
        } catch {
            preconditionFailure("应抛出 PortableProfileError，实际 \(error)")
        }

        let dirtyProfile = PortableProfile(
            schemaVersion: 1,
            devices: [
                DeviceConfig(name: "DupPad", kind: .tablet, width: 100, height: 100, hiDPI: true),
                DeviceConfig(name: "DupPad", kind: .tablet, width: 2360, height: 1640, hiDPI: true),
                DeviceConfig(name: "BadSize", kind: .phone, width: 99999, height: 10, hiDPI: true),
            ],
            lastUsedByDevice: [
                "DupPad": .custom(width: 2360, height: 1640, hiDPI: true, label: "OK"),
                "BadMem": RememberedDisplayChoice(mode: .custom, width: 50, height: 50, hiDPI: true, label: "Invalid", slotName: nil, updatedAt: Date()),
            ],
            savedSlotsByDevice: [
                "DupPad": [
                    NamedDisplaySlot(name: "半屏", width: 1200, height: 1200, hiDPI: true),
                    NamedDisplaySlot(name: "半屏", width: 1440, height: 1600, hiDPI: true),
                    NamedDisplaySlot(name: "越界", width: 10, height: 10, hiDPI: true),
                ],
            ],
            customQuickSpecs: [
                CustomQuickSpec(title: "1080p", width: 1920, height: 1080, hiDPI: false),
                CustomQuickSpec(title: "1080p", width: 2560, height: 1440, hiDPI: false),
                CustomQuickSpec(title: "非法", width: 50, height: 50, hiDPI: false),
            ]
        )
        var sanitizedTarget = AppConfig()
        try! sanitizedTarget.applyPortableProfile(dirtyProfile)
        precondition(sanitizedTarget.devices.count == 2, "重名设备应去重为 2 条")
        precondition(sanitizedTarget.devices.first(where: { $0.name == "DupPad" })?.width == 2360)
        precondition(sanitizedTarget.devices.first(where: { $0.name == "BadSize" })?.width == 0, "越界非零尺寸应归零清洗")
        precondition(sanitizedTarget.rememberedChoice(for: "BadMem") == nil, "非法记忆尺寸应过滤")
        precondition(sanitizedTarget.savedSlots(for: "DupPad").count == 1 && sanitizedTarget.savedSlots(for: "DupPad")[0].width == 1440)
        precondition(sanitizedTarget.effectiveQuickSpecs.count == 1 && sanitizedTarget.effectiveQuickSpecs[0].width == 2560)

        // mergeValidDevices 在 previous / edited 存在重名设备时绝不崩溃
        let dupPrev = [
            DeviceConfig(name: "Same", kind: .tablet, width: 1920, height: 1080, hiDPI: false),
            DeviceConfig(name: "Same", kind: .tablet, width: 2560, height: 1440, hiDPI: true),
        ]
        let dupEdited = [
            DeviceConfig(name: "Same", kind: .tablet, width: 12, height: 0, hiDPI: true),
            DeviceConfig(name: "Same", kind: .tablet, width: 2360, height: 1640, hiDPI: true),
        ]
        let dedupMerged = ConfigStore.mergeValidDevices(edited: dupEdited, previous: dupPrev)
        precondition(dedupMerged.count == 1 && dedupMerged[0].width == 2360)

        // 11. 断线复用宽限期状态机测试（宽限内同规格复用 vs 不同规格切换 vs 超时销毁）
        var grace = DisconnectGraceState()
        let t0 = Date(timeIntervalSince1970: 5000)
        let activeCfg = DeviceConfig(name: "Desktop PC", kind: .computer, width: 2560, height: 1440, hiDPI: true)
        precondition(grace.begin(deviceName: "Desktop PC", config: activeCfg, graceSeconds: 8, now: t0) == true)
        precondition(grace.active && !grace.checkExpired(now: t0.addingTimeInterval(7.9)))

        // 宽限期内同规格重连 -> 直接复用
        let sameCfg = DeviceConfig(name: "Desktop PC", kind: .computer, width: 2560, height: 1440, hiDPI: true)
        precondition(grace.handleReconnect(resolvedConfig: sameCfg) == .reuseExisting(activeCfg))
        precondition(!grace.active)

        // 宽限期内不同规格重连 -> 取消宽限并切换
        precondition(grace.begin(deviceName: "Desktop PC", config: activeCfg, graceSeconds: 8, now: t0) == true)
        let otherCfg = DeviceConfig(name: "iPad Air", kind: .tablet, width: 2360, height: 1640, hiDPI: true)
        precondition(grace.handleReconnect(resolvedConfig: otherCfg) == .cancelAndSwitch)
        precondition(!grace.active)

        // 宽限期满未重连 -> 触发过期销毁
        precondition(grace.begin(deviceName: "Desktop PC", config: activeCfg, graceSeconds: 8, now: t0) == true)
        precondition(grace.checkExpired(now: t0.addingTimeInterval(8.1)) == true)
        precondition(!grace.active)

        // graceSeconds=0 时不进入宽限期
        precondition(grace.begin(deviceName: "Desktop PC", config: activeCfg, graceSeconds: 0, now: t0) == false)

        // === 配置并发安全、输入边界与历史兼容回归测试 ===
        // 12. ConfigStore 跨线程并发读写压测（无 CoW 数据竞争崩溃，落盘 JSON 可正常解码）
        let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent("uuyc-config-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let storeURL = storeDir.appendingPathComponent("config.json")
        let concurrentStore = ConfigStore(url: storeURL)
        let stressGroup = DispatchGroup()
        let errLock = NSLock()
        var stressError: String?

        for writerID in 0..<2 {
            stressGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { stressGroup.leave() }
                for i in 0..<60 {
                    let devName = "Dev-\(writerID)-\(i % 8)"
                    concurrentStore.update { cfg in
                        cfg.paused = (i % 2 == 0)
                        cfg.devices = [
                            DeviceConfig(name: devName, kind: .tablet, width: 1920 + (i % 4) * 2, height: 1080, hiDPI: true, customEnabled: true)
                        ]
                        cfg.recordChoice(
                            .custom(width: 1920, height: 1080, hiDPI: true, label: "压测-\(i)", slotName: "半屏", updatedAt: Date(timeIntervalSince1970: Double(1000 + i))),
                            for: devName
                        )
                        cfg.upsertSlot(NamedDisplaySlot(name: "半屏", width: 1920, height: 1080, hiDPI: true), for: devName)
                    }
                }
            }
        }
        for _ in 0..<6 {
            stressGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { stressGroup.leave() }
                for _ in 0..<200 {
                    let snap = concurrentStore.config
                    let _ = snap.devices.count
                    let _ = snap.lastUsedByDevice?.count ?? 0
                    let _ = snap.savedSlotsByDevice?.values.reduce(0) { $0 + $1.count } ?? 0
                    if let first = snap.devices.first, !DeviceConfig.validSize.contains(first.width) {
                        errLock.lock()
                        stressError = "并发读取到非法设备宽度：\(first.width)"
                        errLock.unlock()
                        return
                    }
                }
            }
        }
        precondition(stressGroup.wait(timeout: .now() + 20.0) == .success, "ConfigStore 并发读写压测超时")
        if let stressError { preconditionFailure(stressError) }
        let persistedData = try! Data(contentsOf: storeURL)
        let persistedConfig = try! JSONDecoder().decode(AppConfig.self, from: persistedData)
        precondition(!persistedConfig.devices.isEmpty, "并发写入完成后落盘 config.json 必须完整可解码")

        // 13. device / slotName 清洗、显式拒绝超长（绝不静默截断造成同前缀覆盖）、全链路读写查删一致与上限控制
        precondition(AppConfig.sanitizeDeviceName("  Windows PC\r\n\t ") == "Windows PC")
        precondition(AppConfig.sanitizeDeviceName("A\u{0000}B\nC\u{001B}D") == "ABCD")
        precondition(AppConfig.sanitizeDeviceName("   \r\n\t  ") == nil)
        let overlongDev = String(repeating: "中", count: AppConfig.maxDeviceNameLength + 1)
        precondition(AppConfig.validateDeviceName(overlongDev) == .failure(.tooLong(maxLength: AppConfig.maxDeviceNameLength)),
                     "超长 device 必须显式拒绝而非静默截断")
        precondition(AppConfig.sanitizeDeviceName(overlongDev) == nil)

        precondition(AppConfig.sanitizeSlotName("  半屏\r\n ") == "半屏")
        precondition(AppConfig.sanitizeSlotName("\u{0007}\r\n   ") == nil)
        let overlongSlot = String(repeating: "槽", count: AppConfig.maxSlotNameLength + 1)
        precondition(AppConfig.validateSlotName(overlongSlot) == .failure(.tooLong(maxLength: AppConfig.maxSlotNameLength)),
                     "超长 slotName 必须显式拒绝而非静默截断")
        precondition(AppConfig.sanitizeSlotName(overlongSlot) == nil)

        // 两个同前缀超长 device / slotName 绝不静默覆写既有键
        var prefixGuardCfg = AppConfig()
        let prefix64 = String(repeating: "D", count: AppConfig.maxDeviceNameLength)
        let slot32 = String(repeating: "S", count: AppConfig.maxSlotNameLength)
        precondition(prefixGuardCfg.recordChoice(.custom(width: 1920, height: 1080, hiDPI: false, label: "base"), for: prefix64))
        precondition(prefixGuardCfg.upsertSlot(NamedDisplaySlot(name: slot32, width: 1920, height: 1080, hiDPI: false), for: prefix64))
        precondition(!prefixGuardCfg.recordChoice(.custom(width: 2560, height: 1440, hiDPI: true, label: "evilA"), for: prefix64 + "A"),
                     "超长同前缀 device A 必须被拒绝")
        precondition(!prefixGuardCfg.recordChoice(.custom(width: 3840, height: 2160, hiDPI: true, label: "evilB"), for: prefix64 + "B"),
                     "超长同前缀 device B 必须被拒绝")
        precondition(!prefixGuardCfg.upsertSlot(NamedDisplaySlot(name: slot32 + "A", width: 2560, height: 1440, hiDPI: true), for: prefix64),
                     "超长同前缀 slotName A 必须被拒绝")
        precondition(!prefixGuardCfg.upsertSlot(NamedDisplaySlot(name: slot32 + "B", width: 3840, height: 2160, hiDPI: true), for: prefix64),
                     "超长同前缀 slotName B 必须被拒绝")
        precondition(prefixGuardCfg.rememberedChoice(for: prefix64)?.width == 1920, "既有 64 字符设备记忆绝不能被超长同前缀覆写")
        precondition(prefixGuardCfg.savedSlots(for: prefix64).first?.width == 1920 && prefixGuardCfg.savedSlots(for: prefix64).count == 1,
                     "既有 32 字符槽位绝不能被超长同前缀覆写")
        precondition(prefixGuardCfg.rememberedChoice(for: prefix64 + "A") == nil && prefixGuardCfg.savedSlots(for: prefix64 + "A").isEmpty)

        // 合法名称写/读/查/删全链路统一规范化 100% 一致
        var rwCfg = AppConfig()
        precondition(rwCfg.recordChoice(.custom(width: 2000, height: 1200, hiDPI: true, label: "半屏", slotName: "  半屏\n "), for: "  MyPC\r\n "))
        precondition(rwCfg.upsertSlot(NamedDisplaySlot(name: "  半屏\n ", width: 2000, height: 1200, hiDPI: true), for: "  MyPC\r\n "))
        precondition(rwCfg.rememberedChoice(for: "MyPC")?.width == 2000 && rwCfg.rememberedChoice(for: "  MyPC\r\n ")?.width == 2000)
        precondition(rwCfg.savedSlots(for: "MyPC").count == 1 && rwCfg.savedSlots(for: "  MyPC\r\n ").count == 1)
        precondition(rwCfg.removeSlot(named: "  半屏\n ", for: "  MyPC\r\n ") == true)
        precondition(rwCfg.savedSlots(for: "MyPC").isEmpty, "带空白/换行的 removeSlot 必须能删掉规范化后的槽位")
        precondition(rwCfg.forgetRememberedChoice(for: "  MyPC\r\n ") == true)
        precondition(rwCfg.rememberedChoice(for: "MyPC") == nil, "带空白/换行的 forgetRememberedChoice 必须能删掉规范化后的记忆")

        var boundedCfg = AppConfig()
        for i in 1...AppConfig.maxSlotsPerDevice {
            let ok = boundedCfg.upsertSlot(NamedDisplaySlot(name: "槽位\(i)", width: 1920, height: 1080, hiDPI: true), for: "  MyPC\r\n ")
            precondition(ok, "第 \(i) 个槽位在上限内应允许写入")
        }
        precondition(boundedCfg.savedSlots(for: "MyPC").count == AppConfig.maxSlotsPerDevice)
        // 超过每设备槽位上限的新槽位被拒绝，但更新既有槽位仍放行
        precondition(!boundedCfg.upsertSlot(NamedDisplaySlot(name: "超限槽位", width: 1920, height: 1080, hiDPI: true), for: "MyPC"),
                     "超过 maxSlotsPerDevice 的新槽位必须拒绝")
        precondition(boundedCfg.upsertSlot(NamedDisplaySlot(name: "槽位1", width: 2560, height: 1440, hiDPI: false), for: "MyPC"),
                     "更新已有槽位应允许成功")
        precondition(boundedCfg.savedSlots(for: "MyPC").first(where: { $0.name == "槽位1" })?.width == 2560)

        // 14. 第 17 个新槽位被上限拒绝时 applyWindowFitPersistence 必须返回 ok=false, saved=false 且不污染记忆；关闭记忆时 remembered=false
        boundedCfg.rememberLastResolution = true
        precondition(boundedCfg.recordChoice(.custom(width: 2560, height: 1440, hiDPI: false, label: "槽位1", slotName: "槽位1"), for: "MyPC"))
        let slot17Outcome = boundedCfg.applyWindowFitPersistence(
            device: "MyPC",
            fallbackController: nil,
            width: 2400,
            height: 1500,
            hiDPI: true,
            save: true,
            slotName: "槽位17"
        )
        precondition(!slot17Outcome.ok && !slot17Outcome.saved && !slot17Outcome.remembered && slot17Outcome.errorCode == .slotLimitReached,
                     "第 17 个新槽位被拒绝时绝不能返回 saved=true，实际 \(slot17Outcome)")
        precondition(boundedCfg.savedSlots(for: "MyPC").count == AppConfig.maxSlotsPerDevice)
        precondition(boundedCfg.rememberedChoice(for: "MyPC")?.slotName == "槽位1",
                     "第 17 个槽位失败时绝不能将不存在的槽位名写入 lastUsedByDevice")

        // 更新已有 16 槽之一应返回 ok=true, saved=true, remembered=true
        let updateSlot1Outcome = boundedCfg.applyWindowFitPersistence(
            device: "MyPC",
            fallbackController: nil,
            width: 2400,
            height: 1500,
            hiDPI: true,
            save: true,
            slotName: "槽位1"
        )
        precondition(updateSlot1Outcome.ok && updateSlot1Outcome.saved && updateSlot1Outcome.remembered && updateSlot1Outcome.slotName == "槽位1")

        // 关闭「记住最近选择」时保存命名槽位，必须返回 saved=true 且 remembered=false（绝不宣称已设为当前记忆）
        var noRememberCfg = AppConfig()
        noRememberCfg.rememberLastResolution = false
        let noRememberSlot = noRememberCfg.applyWindowFitPersistence(
            device: "MyPC",
            fallbackController: nil,
            width: 2000,
            height: 1200,
            hiDPI: true,
            save: true,
            slotName: "半屏"
        )
        precondition(noRememberSlot.ok && noRememberSlot.saved && !noRememberSlot.remembered && noRememberSlot.slotName == "半屏",
                     "关闭自动记忆时保存槽位必须标记 remembered=false，实际 \(noRememberSlot)")
        precondition(noRememberCfg.rememberedChoice(for: "MyPC") == nil)

        // 超长 slotName 调用 applyWindowFitPersistence 必须返回 ok=false, saved=false, slotNameTooLong
        let overlongSlotOutcome = boundedCfg.applyWindowFitPersistence(
            device: "MyPC",
            fallbackController: nil,
            width: 1920,
            height: 1080,
            hiDPI: true,
            save: true,
            slotName: overlongSlot
        )
        precondition(!overlongSlotOutcome.ok && !overlongSlotOutcome.saved && overlongSlotOutcome.errorCode == .slotNameTooLong)

        // 设备槽位映射总数上限 maxTrackedDevices
        var manySlotDevices = AppConfig()
        for i in 1...AppConfig.maxTrackedDevices {
            precondition(manySlotDevices.upsertSlot(NamedDisplaySlot(name: "半屏", width: 1920, height: 1080, hiDPI: true), for: "Dev-\(i)"))
        }
        precondition((manySlotDevices.savedSlotsByDevice?.count ?? 0) == AppConfig.maxTrackedDevices)
        precondition(!manySlotDevices.upsertSlot(NamedDisplaySlot(name: "半屏", width: 1920, height: 1080, hiDPI: true), for: "Dev-Overflow"),
                     "超过 maxTrackedDevices 的新设备槽位必须拒绝")

        // lastUsedByDevice 总数上限 maxTrackedDevices（按最旧 updatedAt 淘汰）
        var manyRemembered = AppConfig()
        for i in 1...(AppConfig.maxTrackedDevices + 5) {
            precondition(manyRemembered.recordChoice(
                .custom(width: 1920, height: 1080, hiDPI: true, label: "L\(i)", slotName: "  半屏\n", updatedAt: Date(timeIntervalSince1970: Double(10_000 + i))),
                for: "  Host-\(i)\r\n "
            ))
        }
        precondition((manyRemembered.lastUsedByDevice?.count ?? 0) == AppConfig.maxTrackedDevices,
                     "lastUsedByDevice 必须严格受限于 maxTrackedDevices")
        precondition(manyRemembered.rememberedChoice(for: "Host-1") == nil, "最旧记录应被淘汰")
        precondition(manyRemembered.rememberedChoice(for: "Host-\(AppConfig.maxTrackedDevices + 5)")?.slotName == "半屏",
                     "最新记录应保留且清洗 slotName 与 device key")

        // 15. ConfigStore.update 原子读改写多线程并发写入 40 个不同设备零丢更新
        let atomicURL = storeDir.appendingPathComponent("atomic-config.json")
        let atomicStore = ConfigStore(url: atomicURL)
        let atomicGroup = DispatchGroup()
        for t in 0..<4 {
            atomicGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { atomicGroup.leave() }
                for i in 0..<10 {
                    let dev = "AtomicDev-\(t)-\(i)"
                    atomicStore.update { cfg in
                        _ = cfg.recordChoice(
                            .custom(width: 1920, height: 1080, hiDPI: true, label: dev, slotName: "半屏"),
                            for: dev
                        )
                        _ = cfg.upsertSlot(NamedDisplaySlot(name: "半屏", width: 1920, height: 1080, hiDPI: true), for: dev)
                    }
                }
            }
        }
        precondition(atomicGroup.wait(timeout: .now() + 20.0) == .success, "ConfigStore.update 并发压测超时")
        let atomicFinal = atomicStore.config
        precondition((atomicFinal.lastUsedByDevice?.count ?? 0) == 40,
                     "原子 update 并发写入 40 台设备不得丢失任何更新，实际 \(atomicFinal.lastUsedByDevice?.count ?? 0)")
        precondition((atomicFinal.savedSlotsByDevice?.count ?? 0) == 40,
                     "原子 update 并发写入 40 台槽位不得丢失任何更新，实际 \(atomicFinal.savedSlotsByDevice?.count ?? 0)")
        let atomicDisk = try! JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: atomicURL))
        precondition((atomicDisk.lastUsedByDevice?.count ?? 0) == 40 && (atomicDisk.savedSlotsByDevice?.count ?? 0) == 40,
                     "落盘 JSON 必须完整包含全部 40 台原子更新设备")

        // 16. v1 遗留旧配置加载无损兼容：含超长同前缀设备/记忆/槽位的旧磁盘文件不得被静默清零，且可读可删
        let legacyLongDevA = String(repeating: "L", count: 70) + "-A"
        let legacyLongDevB = String(repeating: "L", count: 70) + "-B"
        let legacyLongSlotA = String(repeating: "S", count: 40) + "-1"
        let legacyLongSlotB = String(repeating: "S", count: 40) + "-2"
        let legacyLongSlotC = String(repeating: "S", count: 40) + "-3"
        var legacyDiskCfg = AppConfig()
        legacyDiskCfg.devices = [
            DeviceConfig(name: legacyLongDevA, kind: .tablet, width: 2360, height: 1640, hiDPI: true),
            DeviceConfig(name: legacyLongDevB, kind: .computer, width: 2560, height: 1440, hiDPI: false),
        ]
        legacyDiskCfg.lastUsedByDevice = [
            legacyLongDevA: .custom(width: 2360, height: 1640, hiDPI: true, label: "legacyA"),
            legacyLongDevB: .custom(width: 2560, height: 1440, hiDPI: false, label: "legacyB"),
        ]
        legacyDiskCfg.savedSlotsByDevice = [
            legacyLongDevA: [
                NamedDisplaySlot(name: legacyLongSlotA, width: 1920, height: 1080, hiDPI: true),
                NamedDisplaySlot(name: legacyLongSlotB, width: 2000, height: 1200, hiDPI: true),
            ],
            legacyLongDevB: [
                NamedDisplaySlot(name: legacyLongSlotC, width: 2560, height: 1440, hiDPI: false),
            ],
        ]
        let legacyURL = storeDir.appendingPathComponent("legacy-v1-config.json")
        try! JSONEncoder().encode(legacyDiskCfg).write(to: legacyURL)
        let loadedLegacyStore = ConfigStore(url: legacyURL)
        var loadedLegacy = loadedLegacyStore.config
        let loadedSlotCount = (loadedLegacy.savedSlotsByDevice ?? [:]).values.reduce(0) { $0 + $1.count }
        precondition(loadedLegacy.devices.count == 2 && (loadedLegacy.lastUsedByDevice?.count ?? 0) == 2 && loadedSlotCount == 3,
                     "v1 含超长键旧配置加载绝不能静默清零，实际 devices=\(loadedLegacy.devices.count), mem=\(loadedLegacy.lastUsedByDevice?.count ?? 0), slots=\(loadedSlotCount)")
        precondition(loadedLegacy.rememberedChoice(for: legacyLongDevA)?.width == 2360)
        precondition(loadedLegacy.savedSlots(for: legacyLongDevA).count == 2)
        precondition(loadedLegacy.removeSlot(named: legacyLongSlotA, for: legacyLongDevA) == true)
        precondition(loadedLegacy.savedSlots(for: legacyLongDevA).count == 1)
        precondition(loadedLegacy.forgetRememberedChoice(for: legacyLongDevA) == true)
        precondition(loadedLegacy.rememberedChoice(for: legacyLongDevA) == nil)

        // 17. 便携配置导入先校验再提交：含超长同前缀或规范化碰撞键必须显式拒绝报错且原内存与磁盘配置 100% 完好
        let importURL = storeDir.appendingPathComponent("import-guard-config.json")
        let importStore = ConfigStore(url: importURL)
        importStore.update { cfg in
            cfg.devices = [DeviceConfig(name: "ExistingMac", kind: .computer, width: 2048, height: 1280, hiDPI: true)]
            _ = cfg.recordChoice(.custom(width: 2048, height: 1280, hiDPI: true, label: "orig"), for: "ExistingMac")
            _ = cfg.upsertSlot(NamedDisplaySlot(name: "原槽位", width: 2048, height: 1280, hiDPI: true), for: "ExistingMac")
        }
        let baselineBeforeImport = importStore.config

        let overlongPortable = PortableProfile(
            schemaVersion: 1,
            devices: [
                DeviceConfig(name: legacyLongDevA, kind: .tablet, width: 2360, height: 1640, hiDPI: true),
                DeviceConfig(name: legacyLongDevB, kind: .tablet, width: 2560, height: 1440, hiDPI: true),
            ],
            lastUsedByDevice: [legacyLongDevA: .custom(width: 2360, height: 1640, hiDPI: true, label: "A")],
            savedSlotsByDevice: [legacyLongDevA: [NamedDisplaySlot(name: legacyLongSlotA, width: 1920, height: 1080, hiDPI: true)]],
            customQuickSpecs: []
        )
        var overlongImportRejected = false
        do {
            try importStore.tryUpdate { try $0.applyPortableProfile(overlongPortable) }
        } catch let err as PortableProfileError {
            if case .invalidDeviceName(_, .tooLong) = err { overlongImportRejected = true }
        } catch {
            preconditionFailure("应抛出 PortableProfileError，实际 \(error)")
        }
        precondition(overlongImportRejected, "含超长键的便携配置导入必须显式拒绝")
        precondition(importStore.config == baselineBeforeImport, "便携配置被拒绝后内存配置必须 100% 完好未被覆盖")

        let collidingPortable = PortableProfile(
            schemaVersion: 1,
            devices: [
                DeviceConfig(name: " PC ", kind: .computer, width: 1920, height: 1080, hiDPI: false),
                DeviceConfig(name: "PC", kind: .computer, width: 2560, height: 1440, hiDPI: false),
            ],
            lastUsedByDevice: [:],
            savedSlotsByDevice: [:],
            customQuickSpecs: []
        )
        var collidingImportRejected = false
        do {
            try importStore.tryUpdate { try $0.applyPortableProfile(collidingPortable) }
        } catch let err as PortableProfileError {
            if case .duplicateNormalizedKey = err { collidingImportRejected = true }
        } catch {
            preconditionFailure("应抛出 PortableProfileError，实际 \(error)")
        }
        precondition(collidingImportRejected, "含规范化后碰撞键的便携配置导入必须显式拒绝")
        precondition(importStore.config == baselineBeforeImport, "碰撞导入被拒绝后内存与磁盘配置必须 100% 完好")

        // 无效尺寸搭配超长(33字符)或纯控制符 slotName 的便携导入必须先校验拒绝，绝不覆盖清零既有 1/1/1 配置
        let invalidSizeLongSlotPortable = PortableProfile(
            schemaVersion: 1,
            devices: [],
            lastUsedByDevice: [
                "BadClient": RememberedDisplayChoice(
                    mode: .custom,
                    width: 100,
                    height: 100,
                    hiDPI: true,
                    label: "invalid",
                    slotName: String(repeating: "槽", count: AppConfig.maxSlotNameLength + 1),
                    updatedAt: Date()
                )
            ],
            savedSlotsByDevice: [:],
            customQuickSpecs: []
        )
        var badSizeLongSlotRejected = false
        do {
            try importStore.tryUpdate { try $0.applyPortableProfile(invalidSizeLongSlotPortable) }
        } catch let err as PortableProfileError {
            if case .invalidSlotName(_, _, .tooLong) = err { badSizeLongSlotRejected = true }
        } catch {
            preconditionFailure("应抛出 PortableProfileError.invalidSlotName(.tooLong)，实际 \(error)")
        }
        precondition(badSizeLongSlotRejected && importStore.config == baselineBeforeImport,
                     "无效尺寸搭配 33 字符 slotName 导入必须被拒绝且原 1/1/1 配置纹丝不动")

        let invalidSizeControlSlotPortable = PortableProfile(
            schemaVersion: 1,
            devices: [],
            lastUsedByDevice: [
                "BadClient": RememberedDisplayChoice(
                    mode: .custom,
                    width: 100,
                    height: 100,
                    hiDPI: true,
                    label: "invalid",
                    slotName: "\r\n\u{0007}",
                    updatedAt: Date()
                )
            ],
            savedSlotsByDevice: [:],
            customQuickSpecs: []
        )
        var badSizeControlSlotRejected = false
        do {
            try importStore.tryUpdate { try $0.applyPortableProfile(invalidSizeControlSlotPortable) }
        } catch let err as PortableProfileError {
            if case .invalidSlotName(_, _, .empty) = err { badSizeControlSlotRejected = true }
        } catch {
            preconditionFailure("应抛出 PortableProfileError.invalidSlotName(.empty)，实际 \(error)")
        }
        precondition(badSizeControlSlotRejected && importStore.config == baselineBeforeImport,
                     "无效尺寸搭配纯控制符 slotName 导入必须被拒绝且原 1/1/1 配置纹丝不动")

        // 含 17 个槽位的便携导入必须显式拒绝报错，绝不静默丢弃第 17 槽
        let seventeenSlots = (1...(AppConfig.maxSlotsPerDevice + 1)).map {
            NamedDisplaySlot(name: "槽位\($0)", width: 1920, height: 1080, hiDPI: true)
        }
        let seventeenSlotPortable = PortableProfile(
            schemaVersion: 1,
            devices: [DeviceConfig(name: "FullPC", kind: .computer, width: 1920, height: 1080, hiDPI: false)],
            lastUsedByDevice: [:],
            savedSlotsByDevice: ["FullPC": seventeenSlots],
            customQuickSpecs: []
        )
        var slot17ImportRejected = false
        do {
            try importStore.tryUpdate { try $0.applyPortableProfile(seventeenSlotPortable) }
        } catch let err as PortableProfileError {
            if case .slotLimitExceeded = err { slot17ImportRejected = true }
        } catch {
            preconditionFailure("应抛出 PortableProfileError.slotLimitExceeded，实际 \(error)")
        }
        precondition(slot17ImportRejected && importStore.config == baselineBeforeImport,
                     "17 槽便携导入必须显式拒绝且不覆盖原配置")

        let diskAfterRejectedImport = try! JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: importURL))
        precondition(diskAfterRejectedImport == baselineBeforeImport)

        // 旧配置 devices 同时存在 `" PC "` 与 `"PC"` 时，迁移与 mergeValidDevices 保存绝不因改写重名丢行，
        // 且所有查表路径（deviceConfig / ConfigStore.device / DisplayResolutionResolver / rememberedChoice / savedSlots）一律优先精确原始键
        var dualNameDevicesCfg = AppConfig()
        dualNameDevicesCfg.devices = [
            DeviceConfig(name: " PC ", kind: .computer, width: 1920, height: 1080, hiDPI: false),
            DeviceConfig(name: "PC", kind: .computer, width: 2560, height: 1440, hiDPI: true),
        ]
        let migratedDual = dualNameDevicesCfg.migratedLegacyKeys()
        precondition(migratedDual.devices.count == 2 && migratedDual.devices[0].name == " PC " && migratedDual.devices[1].name == "PC",
                     "devices 同时存在规范化等价的两个不同原始名时不得改写碰撞")
        let savedDual = ConfigStore.mergeValidDevices(edited: migratedDual.devices, previous: migratedDual.devices)
        precondition(savedDual.count == 2 && savedDual[0].width == 1920 && savedDual[1].width == 2560,
                     "后续 mergeValidDevices 保存不得丢失任一设备行")
        // 精确键优先：查 `"PC"` 必须命中精确键的 2560，绝不能先命中排在前面的规范化别名 `" PC "` (1920)
        precondition(migratedDual.deviceConfig(named: "PC")?.width == 2560,
                     "deviceConfig(named: \"PC\") 必须优先精确键返回 2560")
        precondition(migratedDual.deviceConfig(named: " PC ")?.width == 1920,
                     "deviceConfig(named: \" PC \") 必须优先精确键返回 1920")
        let resolvedExactPC = DisplayResolutionResolver.resolve(
            controllerName: "PC",
            config: migratedDual,
            sessionOverride: nil,
            sessionNoAdjust: false
        )
        if case .useConfig(let resolvedCfg, .staticDeviceConfig) = resolvedExactPC {
            precondition(resolvedCfg.width == 2560 && resolvedCfg.name == "PC",
                         "DisplayResolutionResolver 查 \"PC\" 必须命中精确键 2560，实际 \(resolvedCfg)")
        } else {
            preconditionFailure("DisplayResolutionResolver 应命中精确静态配置 2560，实际 \(resolvedExactPC)")
        }
        let dualStoreURL = storeDir.appendingPathComponent("dual-exact-lookup.json")
        let dualStore = ConfigStore(url: dualStoreURL)
        precondition(dualStore.update { $0.devices = migratedDual.devices })
        precondition(dualStore.device(named: "PC")?.width == 2560,
                     "ConfigStore.device(named: \"PC\") 必须优先精确键返回 2560")
        precondition(dualStore.device(named: " PC ")?.width == 1920,
                     "ConfigStore.device(named: \" PC \") 必须优先精确键返回 1920")
        // 槽位查表精确键优先：`" PC "` 与 `"PC"` 同名槽位并存时查 `"PC"` 返回 `"PC"` 的 2560，查 `" PC "` 返回 `" PC "` 的 1920
        var dualSlotsCfg = AppConfig()
        dualSlotsCfg.savedSlotsByDevice = [
            " PC ": [NamedDisplaySlot(name: "半屏", width: 1920, height: 1080, hiDPI: false)],
            "PC": [NamedDisplaySlot(name: "半屏", width: 2560, height: 1440, hiDPI: true)],
        ]
        precondition(dualSlotsCfg.savedSlots(for: "PC").first?.width == 2560,
                     "savedSlots(for: \"PC\") 必须优先精确键返回 2560")
        precondition(dualSlotsCfg.savedSlots(for: " PC ").first?.width == 1920,
                     "savedSlots(for: \" PC \") 必须优先精确键返回 1920")

        // 18. 遗留未规范化键 `" PC "` / `"PC"` 读写删统一，且满 16 槽更新含空白的旧槽位不会误触发 16 槽上限
        var splitKeyCfg = AppConfig()
        splitKeyCfg.lastUsedByDevice = [
            " PC ": .custom(width: 1920, height: 1080, hiDPI: false, label: "old", updatedAt: Date(timeIntervalSince1970: 100)),
            "PC": .custom(width: 2560, height: 1440, hiDPI: true, label: "new", updatedAt: Date(timeIntervalSince1970: 200)),
        ]
        var legacy16Slots: [NamedDisplaySlot] = [
            NamedDisplaySlot(name: " 槽位1\n", width: 1920, height: 1080, hiDPI: false)
        ]
        for i in 2...AppConfig.maxSlotsPerDevice {
            legacy16Slots.append(NamedDisplaySlot(name: "槽位\(i)", width: 1920, height: 1080, hiDPI: false))
        }
        splitKeyCfg.savedSlotsByDevice = [
            " PC ": Array(legacy16Slots.prefix(8)),
            "PC": Array(legacy16Slots.suffix(8)),
        ]
        precondition(splitKeyCfg.savedSlots(for: "PC").count == AppConfig.maxSlotsPerDevice)
        precondition(splitKeyCfg.savedSlots(for: " PC ").count == AppConfig.maxSlotsPerDevice)
        // 满 16 槽时更新 `" 槽位1\n"` 的规范名 `"槽位1"`，必须原地更新成功而非误报 slotLimitReached
        let legacyUpdateRes = splitKeyCfg.upsertSlotWithResult(
            NamedDisplaySlot(name: "槽位1", width: 2880, height: 1800, hiDPI: true),
            for: "PC"
        )
        if case .success(let updatedSlot) = legacyUpdateRes {
            precondition(updatedSlot.name == "槽位1" && updatedSlot.width == 2880)
        } else {
            preconditionFailure("满 16 槽更新遗留未规范化槽位绝不能误报上限，实际 \(legacyUpdateRes)")
        }
        precondition(splitKeyCfg.savedSlotsByDevice?.keys.count == 1 && splitKeyCfg.savedSlots(for: "PC").count == AppConfig.maxSlotsPerDevice)
        precondition(splitKeyCfg.removeSlot(named: " 槽位1 ", for: " PC ") == true)
        precondition(splitKeyCfg.savedSlots(for: "PC").count == AppConfig.maxSlotsPerDevice - 1)
        precondition(splitKeyCfg.forgetRememberedChoice(for: "PC") == true)
        precondition(splitKeyCfg.rememberedChoice(for: " PC ") == nil && splitKeyCfg.rememberedChoice(for: "PC") == nil)

        // 19. ConfigStore 只读目录写盘失败回滚：内存与磁盘状态保持一致（绝不静默分裂）
        let roStoreDir = storeDir.appendingPathComponent("ro-config-dir")
        try! FileManager.default.createDirectory(at: roStoreDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: roStoreDir.path) }
        let roConfigURL = roStoreDir.appendingPathComponent("config.json")
        let roStore = ConfigStore(url: roConfigURL)
        try! roStore.tryUpdate { cfg in
            cfg.devices = [DeviceConfig(name: "PersistTest", kind: .tablet, width: 2048, height: 1280, hiDPI: true)]
        }
        precondition(roStore.config.devices.first?.width == 2048)

        try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: roStoreDir.path)
        var persistThrew = false
        do {
            try roStore.tryUpdate { cfg in
                cfg.devices[0].width = 2560
            }
        } catch let err as ConfigStoreError {
            if case .persistFailed = err { persistThrew = true }
        } catch {
            preconditionFailure("应抛出 ConfigStoreError.persistFailed，实际 \(error)")
        }
        precondition(persistThrew, "只读目录落盘失败必须抛出 ConfigStoreError.persistFailed")
        precondition(roStore.config.devices.first?.width == 2048, "落盘失败后内存状态必须回滚为 2048，绝不与磁盘分裂")
        precondition(roStore.lastSaveError != nil)
        // 非抛出 update / updateIf 在只读目录写盘失败回滚时也必须明确返回 false，绝不误报成功
        let updateReturnedOK = roStore.update { cfg in cfg.devices[0].width = 2560 }
        precondition(!updateReturnedOK && roStore.config.devices.first?.width == 2048,
                     "update 写盘失败回滚时必须返回 false")
        let updateIfReturnedOK = roStore.updateIf { cfg in
            cfg.devices[0].width = 2560
            return true
        }
        precondition(!updateIfReturnedOK && roStore.config.devices.first?.width == 2048,
                     "updateIf 写盘失败回滚时必须返回 false 而绝不返回闭包中的 true")
        // saveCurrentSpec 在只读目录写盘失败回滚时同样返回 false，且不污染内存设备列表与记忆
        let saveSpecReturnedOK = roStore.updateIf { cfg in
            cfg.saveCurrentSpec(width: 2880, height: 1800, hiDPI: true, for: "PersistTest")
        }
        precondition(!saveSpecReturnedOK && roStore.config.devices.first?.width == 2048 && roStore.config.rememberedChoice(for: "PersistTest") == nil,
                     "saveCurrentSpec 写盘失败回滚时必须返回 false 且保持内存与磁盘一致")
        let roDiskCfg = try! JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: roConfigURL))
        precondition(roDiskCfg.devices.first?.width == 2048, "磁盘文件应仍保持 2048")

        // 20. 增量脏行合并（mergeEditedDeviceRows）保护并发新增设备 B，且严格拦截 customEnabled == nil 旧电脑行的非法尺寸
        let combinedURL = storeDir.appendingPathComponent("combined-edit-quickspec.json")
        let combinedStore = ConfigStore(url: combinedURL)
        precondition(combinedStore.update { cfg in
            cfg.devices = [DeviceConfig(name: "DeviceA", kind: .computer, width: 1920, height: 1080, hiDPI: false, customEnabled: true)]
            cfg.keepWarmDevice = "DeviceA"
            _ = cfg.recordChoice(.custom(width: 1920, height: 1080, hiDPI: false, label: "DeviceA"), for: "DeviceA")
        })
        // 模拟设置窗仅载入 [DeviceA] 后，后台 Coordinator.saveCurrentSpec 并发写入新设备 DeviceB（磁盘变为 [DeviceA, DeviceB]）
        precondition(combinedStore.updateIf { cfg in
            cfg.saveCurrentSpec(width: 2560, height: 1440, hiDPI: true, for: "DeviceB")
        })
        precondition(combinedStore.config.devices.map(\.name) == ["DeviceA", "DeviceB"])

        // 20a. 场景 1~4：无脏行编辑时执行「增/删/重置快捷规格」与「忘记 DeviceA」，均绝不覆盖并发写入的 DeviceB
        let addedSpec = CustomQuickSpec(title: "自定义3:2", width: 2160, height: 1440, hiDPI: true)
        precondition(combinedStore.update { cfg in
            cfg.mergeEditedDeviceRows([])
            var list = cfg.effectiveQuickSpecs
            list.append(addedSpec)
            cfg.customQuickSpecs = list
        })
        precondition(combinedStore.config.devices.map(\.name) == ["DeviceA", "DeviceB"], "新增快捷规格绝不能清掉并发设备 DeviceB")

        precondition(combinedStore.update { cfg in
            cfg.mergeEditedDeviceRows([])
            var list = cfg.effectiveQuickSpecs
            list.removeAll { $0.id == addedSpec.id }
            cfg.customQuickSpecs = list.isEmpty ? nil : list
        })
        precondition(combinedStore.config.devices.map(\.name) == ["DeviceA", "DeviceB"], "删除快捷规格绝不能清掉并发设备 DeviceB")

        precondition(combinedStore.update { cfg in
            cfg.mergeEditedDeviceRows([])
            cfg.customQuickSpecs = nil
        })
        precondition(combinedStore.config.devices.map(\.name) == ["DeviceA", "DeviceB"], "重置快捷规格绝不能清掉并发设备 DeviceB")

        precondition(combinedStore.update { cfg in
            cfg.mergeEditedDeviceRows([])
            _ = cfg.forgetRememberedChoice(for: "DeviceA")
        })
        precondition(combinedStore.config.devices.map(\.name) == ["DeviceA", "DeviceB"] && combinedStore.config.rememberedChoice(for: "DeviceA") == nil,
                     "忘记 DeviceA 记忆绝不能清掉并发设备 DeviceB")

        // 20b. 场景 5：编辑 DeviceA 为 2160 后 0.8s 内新增快捷规格 -> 仅增量合并脏行 DeviceA(2160)，同时完整保留 DeviceB
        let dirtyRowA = DeviceConfig(name: "DeviceA", kind: .computer, width: 2160, height: 1440, hiDPI: true, customEnabled: true)
        precondition(combinedStore.update { cfg in
            cfg.mergeEditedDeviceRows([dirtyRowA])
            var list = cfg.effectiveQuickSpecs
            list.append(addedSpec)
            cfg.customQuickSpecs = list
        })
        let combinedDisk = try! JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: combinedURL))
        precondition(combinedDisk.devices.map(\.name) == ["DeviceA", "DeviceB"],
                     "编辑 DeviceA 并添加快捷规格后必须同时保留 DeviceA 与并发设备 DeviceB，实际 \(combinedDisk.devices.map(\.name))")
        precondition(combinedDisk.deviceConfig(named: "DeviceA")?.width == 2160 && combinedDisk.deviceConfig(named: "DeviceB")?.width == 2560,
                     "DeviceA 应落盘为 2160 且 DeviceB 保持 2560")
        precondition(combinedDisk.keepWarmDevice == "DeviceA")
        precondition(combinedDisk.effectiveQuickSpecs.contains(where: { $0.title == "自定义3:2" && $0.width == 2160 }))

        // 20c. 将 keepWarmDevice 对应设备改为显式不指定时，mergeEditedDeviceRows 在同一次原子写盘内清理失效的 keepWarmDevice
        let disableWarmA = DeviceConfig(name: "DeviceA", kind: .computer, width: 2160, height: 1440, hiDPI: true, customEnabled: false)
        precondition(combinedStore.update { cfg in
            _ = cfg.mergeEditedDeviceRows([disableWarmA])
        })
        let prunedDisk = try! JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: combinedURL))
        precondition(prunedDisk.keepWarmDevice == nil && prunedDisk.devices.map(\.name) == ["DeviceA", "DeviceB"],
                     "失效的 keepWarmDevice 应被原子清空且保留并发设备 DeviceB")

        // 20d. customEnabled == nil 的旧电脑行（1920×1080）改宽为非法值 150 / 0 / 20000 后提交：绝不写入非法宽，绝不清空 keepWarmDevice
        let legacyRowURL = storeDir.appendingPathComponent("legacy-nil-custom-enabled.json")
        let legacyRowStore = ConfigStore(url: legacyRowURL)
        precondition(legacyRowStore.update { cfg in
            cfg.devices = [DeviceConfig(name: "LegacyPC", kind: .computer, width: 1920, height: 1080, hiDPI: false, customEnabled: nil)]
            cfg.keepWarmDevice = "LegacyPC"
        })
        for illegalWidth in [150, 0, 20000] {
            let badRow = DeviceConfig(name: "LegacyPC", kind: .computer, width: illegalWidth, height: 1080, hiDPI: false, customEnabled: nil)
            precondition(!badRow.isRowValidForSave, "customEnabled==nil 旧电脑行非法宽 \(illegalWidth)×1080 必须被 isRowValidForSave 拦截")
            precondition(legacyRowStore.update { cfg in
                cfg.mergeEditedDeviceRows([badRow])
                var list = cfg.effectiveQuickSpecs
                list.removeAll { $0.title == "Quick-\(illegalWidth)" }
                list.append(CustomQuickSpec(title: "Quick-\(illegalWidth)", width: 2048, height: 1280, hiDPI: true))
                cfg.customQuickSpecs = list
            })
            let diskAfterBad = try! JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: legacyRowURL))
            precondition(diskAfterBad.deviceConfig(named: "LegacyPC")?.width == 1920 && diskAfterBad.deviceConfig(named: "LegacyPC")?.height == 1080,
                         "旧电脑行非法宽 \(illegalWidth) 绝不能写入磁盘，必须保留 1920×1080，实际 \(String(describing: diskAfterBad.deviceConfig(named: "LegacyPC")))")
            precondition(diskAfterBad.keepWarmDevice == "LegacyPC",
                         "旧电脑行非法宽 \(illegalWidth) 绝不能清空 keepWarmDevice，实际 \(String(describing: diskAfterBad.keepWarmDevice))")
        }

        // 21. 损坏 config.json 绝不静默清空覆写：自动备份为 config.json.corrupt.* 并记录 loadError
        let corruptDir = storeDir.appendingPathComponent("corrupt-backup")
        try! FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let corruptURL = corruptDir.appendingPathComponent("config.json")
        let corruptRaw = Data("{ broken json !!!".utf8)
        try! corruptRaw.write(to: corruptURL)
        let corruptStore = ConfigStore(url: corruptURL)
        precondition(corruptStore.loadError != nil, "损坏 config.json 必须记录 loadError")
        precondition(corruptStore.corruptBackupURL != nil, "损坏 config.json 必须创建备份文件")
        if let backupURL = corruptStore.corruptBackupURL {
            precondition((try? Data(contentsOf: backupURL)) == corruptRaw, "备份文件必须完整保留原始损坏内容")
        }
        // 即使后续写入 tourShown，原始损坏配置仍安全保留在 .corrupt.* 备份中
        precondition(corruptStore.update { $0.tourShown = true })
        precondition(corruptStore.corruptBackupURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)

        // 22. migratedLegacyKeys 同步规范化 keepWarmDevice，且 PortableProfile.sanitized 强制校验 devices<=64、对齐 HiDPI、清空 noAdjust 脏尺寸并裁剪失效 keepWarmDevice
        var warmMigrateCfg = AppConfig()
        warmMigrateCfg.devices = [DeviceConfig(name: "  iPad Pro  ", kind: .tablet, width: 2420, height: 1668, hiDPI: true, customEnabled: true)]
        warmMigrateCfg.keepWarmDevice = "  iPad Pro  "
        let migratedWarm = warmMigrateCfg.migratedLegacyKeys()
        precondition(migratedWarm.devices.first?.name == "iPad Pro" && migratedWarm.keepWarmDevice == "iPad Pro",
                     "migratedLegacyKeys 必须同步规范化 keepWarmDevice，实际 \(String(describing: migratedWarm.keepWarmDevice))")

        let tooManyDevices = (1...65).map { DeviceConfig(name: "Dev-\($0)", kind: .tablet, width: 1920, height: 1080, hiDPI: true, customEnabled: true) }
        let overDeviceProfile = PortableProfile(schemaVersion: 1, exportedAt: Date(), devices: tooManyDevices, lastUsedByDevice: [:], savedSlotsByDevice: [:], customQuickSpecs: [])
        do {
            _ = try overDeviceProfile.sanitized()
            preconditionFailure("devices 超过 64 台必须拒绝导入")
        } catch PortableProfileError.deviceLimitExceeded(let section, let count, let max) {
            precondition(section == "devices" && count == 65 && max == AppConfig.maxTrackedDevices)
        } catch {
            preconditionFailure("应抛出 deviceLimitExceeded，实际 \(error)")
        }

        // applyPortableProfile 自身清理失效 keepWarmDevice，并校验 HiDPI 偶数对齐与 noAdjust 脏字段归零
        var targetHost = AppConfig()
        targetHost.keepWarmDevice = "OldKeepWarm"
        let dirtySanitizeProfile = PortableProfile(
            schemaVersion: 1,
            exportedAt: Date(),
            devices: [DeviceConfig(name: "NewPad", kind: .tablet, width: 2360, height: 1640, hiDPI: true, customEnabled: true)],
            lastUsedByDevice: [
                "NewPad": RememberedDisplayChoice(mode: .custom, width: 2361, height: 1641, hiDPI: true, label: "Pad", slotName: nil, updatedAt: Date()),
                "NoAdjPC": RememberedDisplayChoice(mode: .noAdjust, width: 9999, height: 8888, hiDPI: false, label: "PC", slotName: "Leftover", updatedAt: Date())
            ],
            savedSlotsByDevice: [:],
            customQuickSpecs: [CustomQuickSpec(title: "Clean\r\nSpec", width: 1921, height: 1081, hiDPI: true)]
        )
        try! targetHost.applyPortableProfile(dirtySanitizeProfile)
        precondition(targetHost.keepWarmDevice == nil, "applyPortableProfile 必须自行清理失效 keepWarmDevice")
        precondition(targetHost.rememberedChoice(for: "NewPad")?.width == 2360 && targetHost.rememberedChoice(for: "NewPad")?.height == 1640,
                     "PortableProfile.sanitized 必须对 HiDPI 记忆像素偶数对齐")
        let cleanNoAdj = targetHost.rememberedChoice(for: "NoAdjPC")
        precondition(cleanNoAdj?.width == 0 && cleanNoAdj?.height == 0 && cleanNoAdj?.slotName == nil,
                     "PortableProfile.sanitized 必须归零 noAdjust 脏尺寸与槽位")
        precondition(targetHost.effectiveQuickSpecs.first?.title == "CleanSpec" && targetHost.effectiveQuickSpecs.first?.width == 1920,
                     "PortableProfile.sanitized 必须清洗快捷规格控制字符并偶数对齐")

        // 23. applyWindowFitPersistence 必须在偶数对齐前校验原始像素范围（拒绝 16385）
        var rangeCfg = AppConfig()
        let overMaxOutcome = rangeCfg.applyWindowFitPersistence(device: "WinPC", fallbackController: nil, width: 16385, height: 1080, hiDPI: true, save: true, slotName: nil)
        precondition(!overMaxOutcome.ok && overMaxOutcome.errorCode == .invalidSize,
                     "16385 超过 validSize 上界 16384 必须被拒绝，不能先对齐为 16384 绕过，实际 \(overMaxOutcome)")

        // 24. _lastSaveError 在后续无变更 updateIf 返回 false 时必须已清空，绝不回显过期磁盘写错
        let staleErrDir = storeDir.appendingPathComponent("stale-err-dir")
        try! FileManager.default.createDirectory(at: staleErrDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: staleErrDir.path) }
        let staleErrURL = staleErrDir.appendingPathComponent("config.json")
        let staleErrStore = ConfigStore(url: staleErrURL)
        precondition(staleErrStore.update { $0.paused = false })
        try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o500)], ofItemAtPath: staleErrDir.path)
        precondition(!staleErrStore.update { $0.paused = true } && staleErrStore.lastSaveError != nil)
        try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: staleErrDir.path)
        let noopRes = staleErrStore.updateIf { _ in false }
        precondition(!noopRes && staleErrStore.lastSaveError == nil,
                     "后续无写错的 updateIf 返回 false 后 lastSaveError 必须清空，实际 \(String(describing: staleErrStore.lastSaveError))")

        // 25. DisconnectGraceState 显式状态机转换表校验（禁止直接 awaitingReconnect -> awaitingReconnect）
        precondition(DisconnectGraceState.canTransition(from: .idle, to: .awaitingReconnect))
        precondition(DisconnectGraceState.canTransition(from: .awaitingReconnect, to: .idle))
        precondition(DisconnectGraceState.canTransition(from: .idle, to: .idle))
        precondition(!DisconnectGraceState.canTransition(from: .awaitingReconnect, to: .awaitingReconnect))

        // 26. P0-1 回归：逻辑↔物理转换、锁定逻辑显示大小切换 1x↔2x HiDPI、边界夹紧与物理像素误填护栏
        precondition(DeviceConfig.physicalDimension(fromLogical: 0, hiDPI: true) == 0)
        precondition(DeviceConfig.physicalDimension(fromLogical: 1920, hiDPI: true) == 3840)
        precondition(DeviceConfig.physicalDimension(fromLogical: 1920, hiDPI: false) == 1920)
        precondition(DeviceConfig.logicalDimension(fromPhysical: 3840, hiDPI: true) == 1920)
        precondition(DeviceConfig.logicalDimension(fromPhysical: 2313, hiDPI: true) == 1156)
        let p160 = DeviceConfig.physicalPixels(fromLogicalWidth: 160, logicalHeight: 160, hiDPI: true)
        precondition(p160?.width == 320 && p160?.height == 320)
        precondition(DeviceConfig.physicalPixels(fromLogicalWidth: 159, logicalHeight: 160, hiDPI: true) == nil)
        let p8192 = DeviceConfig.physicalPixels(fromLogicalWidth: 8192, logicalHeight: 4320, hiDPI: true)
        precondition(p8192?.width == 16384 && p8192?.height == 8640)
        precondition(DeviceConfig.physicalPixels(fromLogicalWidth: 8193, logicalHeight: 1080, hiDPI: true) == nil)

        var toggleDev = DeviceConfig(name: "home win11", kind: .computer, width: 1920, height: 1080, hiDPI: false, customEnabled: true)
        let clampedUp = toggleDev.setHiDPILockingLogical(true)
        precondition(!clampedUp && toggleDev.hiDPI == true && toggleDev.width == 3840 && toggleDev.height == 2160 && toggleDev.logicalSize == (1920, 1080),
                     "1080p 1x 切 2x 高清必须锁定逻辑 1920×1080 并将物理倍增为 3840×2160，实际 \(toggleDev)")
        let clampedDown = toggleDev.setHiDPILockingLogical(false)
        precondition(!clampedDown && toggleDev.hiDPI == false && toggleDev.width == 1920 && toggleDev.height == 1080 && toggleDev.logicalSize == (1920, 1080),
                     "4K 2x 切 1x 标准必须锁定逻辑 1920×1080 并将物理折半为 1920×1080，实际 \(toggleDev)")

        // 2x 奇数逻辑（如 MBP 16" 3456×2234 → 逻辑 1728×1117）切 1x 时偶数对齐
        let oddLogical2x = DeviceConfig(name: "MBP16", kind: .computer, width: 3456, height: 2234, hiDPI: true, customEnabled: true)
        let as1x = oddLogical2x.togglingHiDPILockingLogical(false)
        precondition(!as1x.hiDPI && as1x.width == 1728 && as1x.height == 1116 && as1x.width % 2 == 0 && as1x.height % 2 == 0)

        // 超界夹紧：9000×5000 (1x) → 2x 夹紧至 16384×10000；320×320 (2x) → 1x 夹紧至 320×320
        let hugeTo2x = DeviceConfig.pixelsTogglingHiDPI(physicalWidth: 9000, physicalHeight: 5000, from: false, to: true)
        precondition(hugeTo2x.clamped && hugeTo2x.width == 16384 && hugeTo2x.height == 10000)
        let tinyTo1x = DeviceConfig.pixelsTogglingHiDPI(physicalWidth: 320, physicalHeight: 320, from: true, to: false)
        precondition(tinyTo1x.clamped && tinyTo1x.width == 320 && tinyTo1x.height == 320)
        let zeroToggle = DeviceConfig.pixelsTogglingHiDPI(physicalWidth: 0, physicalHeight: 0, from: false, to: true)
        precondition(!zeroToggle.clamped && zeroToggle.width == 0 && zeroToggle.height == 0)

        // 物理像素误填护栏：2x 模式下在逻辑输入框填 3840×2160（底层存 7680×4320）或 10000×6000（20000×12000）应触发建议
        let mistaken4K = DeviceConfig(name: "Win", kind: .computer, width: 7680, height: 4320, hiDPI: true, customEnabled: true)
        let suspect4K = mistaken4K.suspectedPhysicalInputAsLogical
        precondition(suspect4K?.logicalWidth == 1920 && suspect4K?.logicalHeight == 1080 && suspect4K?.physicalWidth == 3840 && suspect4K?.physicalHeight == 2160)
        let mistakenOver = DeviceConfig(name: "Win", kind: .computer, width: 20000, height: 12000, hiDPI: true, customEnabled: true)
        let suspectOver = mistakenOver.suspectedPhysicalInputAsLogical
        precondition(suspectOver?.logicalWidth == 5000 && suspectOver?.logicalHeight == 3000 && suspectOver?.physicalWidth == 10000 && suspectOver?.physicalHeight == 6000)
        let legit2KHiDPI = DeviceConfig(name: "Win", kind: .computer, width: 5120, height: 2880, hiDPI: true, customEnabled: true)
        precondition(legit2KHiDPI.suspectedPhysicalInputAsLogical == nil, "合法的 2K 高清 (逻辑 2560×1440 / 渲染 5120×2880) 不应误触发物理像素护栏")

        // 27. P0-3 回归：桌面预设与默认快捷规格优先提供 1080p / 2K 2x HiDPI
        let desktopPresets = Presets.all.filter { $0.category == "桌面" }
        precondition(desktopPresets.first?.title.contains("1080p 高清") == true && desktopPresets.first?.width == 3840 && desktopPresets.first?.hiDPI == true)
        precondition(desktopPresets.contains { $0.width == 5120 && $0.height == 2880 && $0.hiDPI == true }, "桌面预设应包含 2K 高清 2x HiDPI")
        precondition(desktopPresets.contains { $0.width == 3200 && $0.height == 1800 && $0.hiDPI == true }, "桌面预设应包含 1600×900 高清 2x HiDPI")
        precondition(desktopPresets.contains { $0.width == 1920 && $0.height == 1080 && $0.hiDPI == false }, "桌面预设应保留 1080p 标准 1x")
        precondition(CustomQuickSpec.defaults.count >= 4)
        precondition(CustomQuickSpec.defaults[0].width == 3840 && CustomQuickSpec.defaults[0].height == 2160 && CustomQuickSpec.defaults[0].hiDPI == true)
        precondition(CustomQuickSpec.defaults[1].width == 5120 && CustomQuickSpec.defaults[1].height == 2880 && CustomQuickSpec.defaults[1].hiDPI == true)

        // 28. P0-4 回归：编辑静态行时清除对应设备旧记忆、冲突判定与将记忆写回默认
        var p04Cfg = AppConfig()
        p04Cfg.devices = [
            DeviceConfig(name: "WinA", kind: .computer, width: 1920, height: 1080, hiDPI: false, customEnabled: true),
            DeviceConfig(name: "WinB", kind: .computer, width: 2560, height: 1440, hiDPI: false, customEnabled: true),
        ]
        p04Cfg.recordChoice(.custom(width: 2560, height: 1440, hiDPI: true, label: "旧记忆A"), for: "WinA")
        p04Cfg.recordChoice(.custom(width: 3840, height: 2160, hiDPI: true, label: "旧记忆B"), for: "WinB")
        precondition(p04Cfg.rememberedChoice(for: "WinA")!.conflictsWithStatic(p04Cfg.devices[0]) == true)
        precondition(RememberedDisplayChoice.custom(width: 1920, height: 1080, hiDPI: false, label: "同规格").conflictsWithStatic(p04Cfg.devices[0]) == false)

        // 半截非法编辑不清除记忆
        let badEditWinA = DeviceConfig(name: "WinA", kind: .computer, width: 100, height: 1080, hiDPI: false, customEnabled: true)
        let badChanged = p04Cfg.mergeEditedDeviceRows([badEditWinA], clearRememberedForEdited: true)
        precondition(badChanged.isEmpty && p04Cfg.rememberedChoice(for: "WinA") != nil, "非法编辑回退旧值时绝不能清除记忆")

        // 有效修改 WinA 同步清除 WinA 记忆但保留 WinB 记忆
        let editedWinA = DeviceConfig(name: "WinA", kind: .computer, width: 3840, height: 2160, hiDPI: true, customEnabled: true)
        let okChanged = p04Cfg.mergeEditedDeviceRows([editedWinA], clearRememberedForEdited: true)
        precondition(okChanged == ["WinA"] && p04Cfg.rememberedChoice(for: "WinA") == nil && p04Cfg.rememberedChoice(for: "WinB") != nil,
                     "有效编辑静态配置必须同步清除该设备旧记忆并保留其他设备记忆")

        // 将 WinB 记忆写回默认：写入 3840×2160 2x 且清除记忆条目
        precondition(p04Cfg.applyRememberedAsStaticDefault(for: "WinB"))
        precondition(p04Cfg.deviceConfig(named: "WinB")?.width == 3840 && p04Cfg.deviceConfig(named: "WinB")?.hiDPI == true && p04Cfg.rememberedChoice(for: "WinB") == nil)

        // 将 .noAdjust 记忆写回默认：置 customEnabled = false 并清除记忆
        p04Cfg.recordChoice(.noAdjust(), for: "WinB")
        precondition(p04Cfg.rememberedChoice(for: "WinB")!.conflictsWithStatic(p04Cfg.deviceConfig(named: "WinB")!) == true)
        precondition(p04Cfg.applyRememberedAsStaticDefault(for: "WinB"))
        precondition(p04Cfg.deviceConfig(named: "WinB")?.customEnabled == false && p04Cfg.rememberedChoice(for: "WinB") == nil)

        // 29. P1-1 回归：设备别名映射、防自指/防循环、旧归属自动清理、记忆/槽位归并、已知设备回写默认与旧 JSON 向后兼容
        do {
            // 29a. 旧版 config.json 不含 aliases / keepWarmSpec / unknownDeviceFallbackSpec / showCompactSpecInMenuBar 零错误解码
            let legacyJSON = Data(#"{"devices":[{"name":"vivoV2545A","kind":"phone","width":2312,"height":2504,"hiDPI":true}],"paused":false}"#.utf8)
            let decodedLegacy = try! JSONDecoder().decode(AppConfig.self, from: legacyJSON)
            precondition(decodedLegacy.devices.count == 1 && decodedLegacy.devices[0].aliases == nil)
            precondition(decodedLegacy.keepWarmSpec == nil && decodedLegacy.unknownDeviceFallbackSpec == nil && !decodedLegacy.shouldShowCompactSpecInMenuBar)

            var aliasCfg = decodedLegacy
            aliasCfg.devices.append(DeviceConfig(name: "FoldBackup", kind: .phone, width: 2504, height: 2312, hiDPI: true, customEnabled: true))

            // 绑定别名 vivo X Fold6 -> vivoV2545A
            precondition(aliasCfg.bindAlias("  vivo X Fold6  ", toDeviceNamed: "vivoV2545A"))
            precondition(aliasCfg.devices[0].normalizedAliases == ["vivo X Fold6"])
            // 精确/大小写/多余空格均能命中主设备
            precondition(aliasCfg.deviceConfig(named: "vivo X Fold6")?.name == "vivoV2545A")
            precondition(aliasCfg.deviceConfig(named: "  VIVO   x fold6 ")?.name == "vivoV2545A")
            precondition(aliasCfg.canonicalDeviceName(for: "vivo X Fold6") == "vivoV2545A")

            // DisplayResolutionResolver 通过别名直接命中主设备静态规格
            let resolvedAlias = DisplayResolutionResolver.resolve(
                controllerName: "vivo X Fold6",
                config: aliasCfg,
                sessionOverride: nil,
                sessionNoAdjust: false
            )
            if case .useConfig(let matched, .staticDeviceConfig) = resolvedAlias {
                precondition(matched.name == "vivoV2545A" && matched.width == 2312 && matched.height == 2504)
            } else {
                preconditionFailure("别名 vivo X Fold6 应命中 vivoV2545A 静态配置，实际 \(resolvedAlias)")
            }

            // 记忆与槽位经别名读写删统一归并到主设备
            precondition(aliasCfg.recordChoice(.custom(width: 2504, height: 2312, hiDPI: true, label: "内屏横"), for: "vivo X Fold6"))
            precondition(aliasCfg.lastUsedByDevice?.keys.contains("vivoV2545A") == true)
            precondition(aliasCfg.rememberedChoice(for: "vivo X Fold6")?.width == 2504)
            precondition(aliasCfg.rememberedChoice(for: "vivoV2545A")?.width == 2504)
            precondition(aliasCfg.upsertSlot(NamedDisplaySlot(name: "横屏槽位", width: 2504, height: 2312, hiDPI: true), for: "vivo X Fold6"))
            precondition(aliasCfg.savedSlots(for: "vivoV2545A").count == 1 && aliasCfg.savedSlots(for: "vivo X Fold6").count == 1)
            precondition(aliasCfg.removeSlot(named: "横屏槽位", for: "vivoV2545A") && aliasCfg.savedSlots(for: "vivo X Fold6").isEmpty)

            // 防自指与防循环：禁止把主设备自身或其他已有主设备名绑成别名
            precondition(!aliasCfg.bindAlias("vivoV2545A", toDeviceNamed: "vivoV2545A"))
            precondition(!aliasCfg.bindAlias("FoldBackup", toDeviceNamed: "vivoV2545A"))
            precondition(!aliasCfg.bindAlias("   ", toDeviceNamed: "vivoV2545A"))

            // 重复绑定大小写变体去重；改绑到 FoldBackup 自动清理原 vivoV2545A 归属
            precondition(aliasCfg.bindAlias("VIVO X FOLD6", toDeviceNamed: "vivoV2545A"))
            precondition(aliasCfg.devices[0].normalizedAliases.count == 1)
            precondition(aliasCfg.bindAlias("vivo X Fold6", toDeviceNamed: "FoldBackup"))
            precondition(aliasCfg.devices[0].aliases == nil, "改绑别名后必须自动清理旧主设备上的归属")
            precondition(aliasCfg.devices[1].normalizedAliases == ["vivo X Fold6"])
            precondition(aliasCfg.deviceConfig(named: "vivo X Fold6")?.name == "FoldBackup")

            // 已知设备通过别名回写当前规格为静态默认并清除冲突记忆
            precondition(aliasCfg.recordChoice(.custom(width: 2520, height: 1080, hiDPI: true, label: "外屏"), for: "vivo X Fold6"))
            precondition(aliasCfg.updateStaticSpecToCurrent(width: 2520, height: 1080, hiDPI: true, for: "vivo X Fold6"))
            precondition(aliasCfg.deviceConfig(named: "FoldBackup")?.width == 2520 && aliasCfg.deviceConfig(named: "FoldBackup")?.height == 1080)
            precondition(aliasCfg.rememberedChoice(for: "FoldBackup") == nil && aliasCfg.rememberedChoice(for: "vivo X Fold6") == nil)

            // 单条移除别名
            precondition(aliasCfg.removeAlias("VIVO X FOLD6", fromDeviceNamed: "FoldBackup"))
            precondition(aliasCfg.devices[1].aliases == nil && aliasCfg.deviceConfig(named: "vivo X Fold6") == nil)
        }

        // 30. P1-2 回归：无头 Mac keepWarmSpec 独立高清常驻决策、与 keepWarmDevice 优先级及便携配置排除策略
        do {
            var warmCfg = AppConfig()
            warmCfg.keepWarmSpec = .recommended1080p2x
            let resolvedSpec = warmCfg.resolvedKeepWarmConfig()
            precondition(resolvedSpec?.width == 3840 && resolvedSpec?.height == 2160 && resolvedSpec?.hiDPI == true,
                         "无头 Mac 仅配 keepWarmSpec 时应解析为 1080p 高清 2x (3840×2160)，实际 \(String(describing: resolvedSpec))")
            precondition(warmCfg.keepWarmSummary?.contains("1080p") == true)

            // 同时配置有效 keepWarmDevice 时优先 keepWarmDevice；设备被设为不指定时回退 keepWarmSpec
            warmCfg.devices = [DeviceConfig(name: "DeskWin", kind: .computer, width: 5120, height: 2880, hiDPI: true, customEnabled: true)]
            warmCfg.keepWarmDevice = "DeskWin"
            precondition(warmCfg.resolvedKeepWarmConfig()?.width == 5120)
            warmCfg.devices[0].customEnabled = false
            precondition(warmCfg.resolvedKeepWarmConfig()?.width == 3840, "keepWarmDevice 失效时应无缝回退 keepWarmSpec")

            // 非法越界 keepWarmSpec 绝不生效
            warmCfg.keepWarmDevice = nil
            warmCfg.keepWarmSpec = VirtualDisplaySpec(title: "Bad", width: 100, height: 100, hiDPI: true)
            precondition(warmCfg.resolvedKeepWarmConfig() == nil)
        }

        // 31. P1-4 回归：unknownDeviceFallbackSpec 独立安全桌面兜底（绝不串用上次竖屏手机）与旧行为向后兼容
        do {
            var fbCfg = AppConfig()
            fbCfg.fallbackToLastOnUnknown = true
            fbCfg.unknownDeviceFallbackSpec = .recommended1080p2x
            _ = fbCfg.recordChoice(.custom(width: 1206, height: 2622, hiDPI: true, label: "iPhone 竖屏"), for: "iPhone 17")

            let planConfigured = DisplayResolutionResolver.resolve(
                controllerName: nil,
                config: fbCfg,
                sessionOverride: nil,
                sessionNoAdjust: false,
                allowUnknownFallback: true
            )
            if case .useConfig(let cfg, .fallbackConfiguredSpec) = planConfigured {
                precondition(cfg.width == 3840 && cfg.height == 2160 && cfg.hiDPI == true,
                             "配置 unknownDeviceFallbackSpec 后必须优先采用桌面 1080p 2x，绝不串用竖屏手机，实际 \(cfg)")
            } else {
                preconditionFailure("应命中 .fallbackConfiguredSpec，实际 \(planConfigured)")
            }

            // 未配置 unknownDeviceFallbackSpec 时向后兼容回退 mostRecentCustomChoice
            fbCfg.unknownDeviceFallbackSpec = nil
            let planLegacy = DisplayResolutionResolver.resolve(
                controllerName: nil,
                config: fbCfg,
                sessionOverride: nil,
                sessionNoAdjust: false,
                allowUnknownFallback: true
            )
            if case .useConfig(let cfg, .fallbackMostRecent) = planLegacy {
                precondition(cfg.width == 1206 && cfg.height == 2622)
            } else {
                preconditionFailure("未配置独立兜底规格时应向后兼容 .fallbackMostRecent，实际 \(planLegacy)")
            }
        }

        // 32. P1-5 回归：菜单栏紧凑规格标签格式化与默认关闭
        precondition(AppConfig().shouldShowCompactSpecInMenuBar == false)
        precondition(DeviceConfig.compactLabel(logicalWidth: 1920, logicalHeight: 1080, hiDPI: true) == "1080p 2x")
        precondition(DeviceConfig.compactLabel(logicalWidth: 1920, logicalHeight: 1080, hiDPI: false) == "1080p 1x")
        precondition(DeviceConfig.compactLabel(logicalWidth: 2560, logicalHeight: 1440, hiDPI: true) == "2K 2x")
        precondition(DeviceConfig.compactLabel(logicalWidth: 3840, logicalHeight: 2160, hiDPI: true) == "4K 2x")
        precondition(DeviceConfig.compactLabel(logicalWidth: 1600, logicalHeight: 900, hiDPI: true) == "1600×900 2x")

        print("PASS: Config presets, computer unlock, P0 logical/HiDPI conversion & guardrails, P1 aliases/keepWarmSpec/unknownFallbackSpec/compactLabel, resolution memory/noAdjust/slots/static-override sync, PortableProfile strict validation, legacy v1 lossless load, corrupt backup, DisconnectGraceState explicit Phase, ConfigStore atomic update/IO rollback, no-truncation prefix guard & slot-17 failure semantics")
    }
}
