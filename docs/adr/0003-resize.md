# ADR-0003　虚拟屏优先原地变更规格，核验失败再重建

## 状态

已采用

## 背景

在虚拟屏上直接用 `CGConfigureDisplayWithDisplayMode` 可能导致屏幕无法释放。项目在 macOS 27.2.1 上验证了同一虚拟屏可通过 `apply(settings)` 切换 HiDPI 模式并正常释放。

## 决策

目标尺寸在现有描述符上限内时，优先对原屏应用设置，再读回实际模式。超限、调用失败或模式不符时，交回拓扑执行器重建。

## 后果

成功时保留原显示器 ID。执行器记录失败规格，避免持续尝试同一变更。内部变更期间暂时忽略重配置通知，以免把自己的调整记成用户偏好。

## 依据

- 文件　[DisplayManager.swift](../../Sources/UUDisplay/DisplayManager.swift)、[Coordinator.swift](../../Sources/UUDisplay/Coordinator.swift)
- 提交　[9ba47dc](https://github.com/oldwinter/UUyc-companion/commit/9ba47dc10d0835ad437e31c447c8cd2521664c41) 引入原地变焦和回退、[c2e88d1](https://github.com/oldwinter/UUyc-companion/commit/c2e88d1f3afa1a2487fccdfda9e0c1a96638c9e6) 延长内部重配置保护期
