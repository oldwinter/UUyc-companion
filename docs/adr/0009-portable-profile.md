# ADR-0009　只迁移设备偏好，保留目标 Mac 的本机策略

## 状态

已采用

## 背景

设备尺寸和常用槽位可以跨 Mac 使用，本机配置还包含内建屏保护、守护助手和网络服务开关。

## 决策

为避免覆盖本机策略，通过独立的 `PortableProfile` 导入导出设备列表、按设备记忆、命名槽位和快捷规格。导入前校验版本、按名称去重并过滤越界尺寸。

## 后果

导入会替换目标机的设备列表、记忆和槽位，空的快捷规格列表则不会清空本机快捷规格。硬件保护和服务开关保持原值，导出文件不能用作整机配置备份。

## 依据

- 文件　[Config.swift](../../Sources/UUDisplay/Config.swift)、[config-main.swift](../../tests/config-main.swift)
- 提交　[9ba47dc](https://github.com/oldwinter/UUyc-companion/commit/9ba47dc10d0835ad437e31c447c8cd2521664c41) 划定可迁移字段、[c2e88d1](https://github.com/oldwinter/UUyc-companion/commit/c2e88d1f3afa1a2487fccdfda9e0c1a96638c9e6) 增加版本校验和数据清洗
