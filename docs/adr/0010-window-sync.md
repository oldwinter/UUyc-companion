# ADR-0010　让远端窗口同步与本机校准共用尺寸调整逻辑

## 状态

已采用

## 背景

Windows 和 macOS 控制端可以报告 UU 窗口尺寸，被控 Mac 也能通过本地校准器指定尺寸。

## 决策

可选 HTTP 服务验证 Bearer Token 并规范化输入，再将 `POST /v1/fit-window` 交给本地校准器保存时使用的 `Coordinator.applyWindowFit`。选择明文 HTTP 的原因未知（rationale unknown）。

## 后果

两种入口共用会话覆盖和按需保存规则。响应中的 `ok: true` 表示已提交尺寸请求，无法保证系统已经切换到目标模式。服务默认关闭，启用后默认只监听回环地址，跨机使用需另行配置监听范围。

## 依据

- 文件　[WindowSyncServer.swift](../../Sources/UUDisplay/WindowSyncServer.swift)、[main.swift](../../Sources/UUDisplay/main.swift)、[WindowCalibrator.swift](../../Sources/UUDisplay/WindowCalibrator.swift)、[Coordinator.swift](../../Sources/UUDisplay/Coordinator.swift)、[DisplayManager.swift](../../Sources/UUDisplay/DisplayManager.swift)、[Config.swift](../../Sources/UUDisplay/Config.swift)、[SettingsWindow.swift](../../Sources/UUDisplay/SettingsWindow.swift)
- 提交　[9ba47dc](https://github.com/oldwinter/UUyc-companion/commit/9ba47dc10d0835ad437e31c447c8cd2521664c41) 引入校准器和同步服务、[c2e88d1](https://github.com/oldwinter/UUyc-companion/commit/c2e88d1f3afa1a2487fccdfda9e0c1a96638c9e6) 加固令牌写入与请求处理
