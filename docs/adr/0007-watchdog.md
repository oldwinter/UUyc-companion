# ADR-0007　由可选的独立 LaunchAgent 恢复屏幕

## 状态

已采用

## 背景

主进程退出或卡死后，软关闭的物理屏仍需其他进程启用。早期自签名构建通过 `SMAppService.agent` 注册时，系统生成空的签名约束，导致助手反复启动失败。

## 决策

将同一可执行文件另行打包为 `UUDisplayWatchdog`，以 `--watchdog` 运行。开启守护后由应用写入用户级 LaunchAgent，并通过 `launchctl` 加载。守护进程根据待恢复记录和主程序心跳决定是否介入。

## 后果

关闭守护仍可软关闭屏幕，但失去独立的自动恢复途径。为减少误杀，助手在唤醒后给予宽限，连续确认心跳超时，并在终止进程前复核可执行路径和心跳中可用的启动时间。

## 依据

- 文件　[build-app.sh](../../scripts/build-app.sh)、[main.swift](../../Sources/UUDisplay/main.swift)、[Watchdog.swift](../../Sources/UUDisplay/Watchdog.swift)、[PhysicalDisplays.swift](../../Sources/UUDisplay/PhysicalDisplays.swift)、[watchdog-main.swift](../../tests/watchdog-main.swift)
- 提交　[34ab7fb](https://github.com/oldwinter/UUyc-companion/commit/34ab7fba9c7dc8812ee2e946249926c2f9b61d45) 改用 launchctl、[53a7b9f](https://github.com/oldwinter/UUyc-companion/commit/53a7b9f877d94f392e56b2f54f1fd7ff31d41588) 守护改为可选、[9ba47dc](https://github.com/oldwinter/UUyc-companion/commit/9ba47dc10d0835ad437e31c447c8cd2521664c41) 引入唤醒宽限和连续确认、[c2e88d1](https://github.com/oldwinter/UUyc-companion/commit/c2e88d1f3afa1a2487fccdfda9e0c1a96638c9e6) 校验进程身份
