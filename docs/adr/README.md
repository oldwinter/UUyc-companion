# 架构决策记录（ADR）

以 [9ca3bf2](https://github.com/oldwinter/UUyc-companion/commit/9ca3bf217e6ef5b1a3df3b5586b1d0ed701dc6a9) 为核对基线。「已采用」表示该版本的代码仍执行这项决策。每份记录末尾列出相关文件和改变行为的提交。

## 会话与虚拟屏生命周期

- [ADR-0001　用多个信号判断本机是否被控](0001-session-signals.md)
- [ADR-0002　让显示拓扑分步收敛到目标状态](0002-display-transitions.md)
- [ADR-0003　虚拟屏优先原地变更规格，核验失败再重建](0003-resize.md)
- [ADR-0004　为重复创建的虚拟屏分配稳定序列号](0004-display-identity.md)
- [ADR-0005　将虚拟屏存活期与远控会话分开](0005-session-lifetime.md)

## 物理屏保护与恢复

- [ADR-0006　按屏幕身份处理恢复失败](0006-physical-recovery.md)
- [ADR-0007　由可选的独立 LaunchAgent 恢复屏幕](0007-watchdog.md)

## 设备偏好与窗口同步

- [ADR-0008　将「不调整」作为可记忆的设备选择](0008-resolution-policy.md)
- [ADR-0009　只迁移设备偏好，保留目标 Mac 的本机策略](0009-portable-profile.md)
- [ADR-0010　让远端窗口同步与本机校准共用尺寸调整逻辑](0010-window-sync.md)

## 构建与依赖

- [ADR-0011　用本地 Swift 包支持仅装命令行工具的构建环境](0011-local-dependencies.md)
