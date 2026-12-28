# ADR-0002　让显示拓扑分步收敛到目标状态

## 状态

已采用

## 背景

物理屏恢复尚未完成就建屏，曾导致 WindowServer 崩溃。GUI 主线程同步提交显示配置，也曾与自身重配置通知死锁。

## 决策

调用方只更新建屏或撤屏目标。`DisplayManager.step()` 根据当前状态推进一步，等待显示系统稳定后重新判断。涉及同步提交的布局和物理屏事务交给串行后台队列 `cgQueue`。

## 后果

切换请求返回时，屏幕可能仍在变化。启动时先处理残留恢复记录，事务超时后暂停常规拓扑变更，优先恢复亮度和物理屏。

## 依据

- 文件　[Coordinator.swift](../../Sources/UUDisplay/Coordinator.swift)、[DisplayManager.swift](../../Sources/UUDisplay/DisplayManager.swift)、[PhysicalDisplays.swift](../../Sources/UUDisplay/PhysicalDisplays.swift)
- 提交　[00e103f](https://github.com/oldwinter/UUyc-companion/commit/00e103f5b02013b2985fc6b18bb3287dd1468bd3) 记录主线程死锁、[93353a1](https://github.com/oldwinter/UUyc-companion/commit/93353a12890997b5e6996001f5c92517dad290c7) 引入分步执行和超时保护、[c2e88d1](https://github.com/oldwinter/UUyc-companion/commit/c2e88d1f3afa1a2487fccdfda9e0c1a96638c9e6) 将启动恢复核验移出主线程
