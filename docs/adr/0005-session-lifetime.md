# ADR-0005　将虚拟屏存活期与远控会话分开

## 状态

已采用

## 背景

短暂断线后重建虚拟屏可能引起闪屏。带屏 Mac 在待机时仍需使用本地主屏，无头 Mac 则可能只有虚拟屏可用。

## 决策

断线时优先采用已配置的待机保活，否则可在宽限期内保留当前虚拟屏。退出远控后恢复本地亮度和物理屏，只有无真实物理屏时才继续让虚拟屏担任主屏。

## 后果

匹配的重连可复用原屏。虚拟屏存在不再代表远控活跃，熄屏和长期防休眠必须另看会话状态。重连迟迟读不到设备名时，等待超时后也会退出宽限期。

## 依据

- 文件　[Coordinator.swift](../../Sources/UUDisplay/Coordinator.swift)、[Config.swift](../../Sources/UUDisplay/Config.swift)、[DisplayManager.swift](../../Sources/UUDisplay/DisplayManager.swift)、[config-main.swift](../../tests/config-main.swift)、[SettingsWindow.swift](../../Sources/UUDisplay/SettingsWindow.swift)
- 提交　[773f135](https://github.com/oldwinter/UUyc-companion/commit/773f13567f47b96e9fc6a70749a5ec9093f787f2) 引入待机保活、[9ba47dc](https://github.com/oldwinter/UUyc-companion/commit/9ba47dc10d0835ad437e31c447c8cd2521664c41) 区分保活与远控、[c2e88d1](https://github.com/oldwinter/UUyc-companion/commit/c2e88d1f3afa1a2487fccdfda9e0c1a96638c9e6) 修复未识别重连的宽限状态
