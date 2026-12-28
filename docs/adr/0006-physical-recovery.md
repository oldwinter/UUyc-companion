# ADR-0006　按屏幕身份处理恢复失败

## 状态

已采用

## 背景

软关闭的屏幕会从在线列表消失，进程退出后也不会自动恢复。无头占位屏消失和内建屏无法重新启用都可能返回 `CGError 1001`。

## 决策

排除无头占位屏，默认只软关闭外接物理屏。关闭前将身份写入 `disabled-displays.json`。内建屏可改用独立的背光归零模式，原亮度另存于 `dimmed-builtin.json`。

## 后果

恢复遇到 1001 时，已确认非内建的失效记录可以清理。内建屏和旧记录中身份不明的离线屏保留告警并停止自动重试。因此即使自动重试已停止，仍可能有屏幕需要人工恢复。

## 依据

- 文件　[PhysicalDisplays.swift](../../Sources/UUDisplay/PhysicalDisplays.swift)、[BuiltInBrightness.swift](../../Sources/UUDisplay/BuiltInBrightness.swift)、[DisplayManager.swift](../../Sources/UUDisplay/DisplayManager.swift)、[physical-main.swift](../../tests/physical-main.swift)
- 提交　[f840ad5](https://github.com/oldwinter/UUyc-companion/commit/f840ad5512ec3262466db575c357363cb87e15c4) 排除无头占位屏、[9ba47dc](https://github.com/oldwinter/UUyc-companion/commit/9ba47dc10d0835ad437e31c447c8cd2521664c41) 分离背光恢复与软关闭、[c2e88d1](https://github.com/oldwinter/UUyc-companion/commit/c2e88d1f3afa1a2487fccdfda9e0c1a96638c9e6) 保护旧版离线记录
