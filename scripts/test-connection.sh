#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

# 0. 历史 Bug 静态防回归门禁（CLT @State / Timer.scheduledTimer / SIGKILL / ConfigStore / Log / Quit / PS 5.1 / HTTP 溢出）
scripts/check-guardrails.sh

# 1. 连接防抖状态机测试
swiftc Sources/UUDisplay/UUConnectionState.swift tests/connection-main.swift -o "$TEST_DIR/connection-tests"
"$TEST_DIR/connection-tests"

# 2. UUMonitor 异步 AX、自适应轮询与防抖测试
swiftc Sources/UUDisplay/UUConnectionState.swift Sources/UUDisplay/UUMonitor.swift Sources/UUDisplay/PowerAssertion.swift tests/monitor-main.swift -o "$TEST_DIR/monitor-tests"
"$TEST_DIR/monitor-tests"

# 3. 物理屏保护、主机形态、1001 内建屏告警、背光隐私暗屏、DisplayManager 状态机与 DisplaySleepGuard 并发测试
swiftc \
  -import-objc-header Sources/CGVirtualDisplayBridge/include/CGVirtualDisplay.h \
  Sources/UUDisplay/PhysicalDisplays.swift \
  Sources/UUDisplay/BuiltInBrightness.swift \
  Sources/UUDisplay/DisplayManager.swift \
  Sources/UUDisplay/PowerAssertion.swift \
  Sources/UUDisplay/Log.swift \
  Sources/UUDisplay/Config.swift \
  tests/physical-main.swift \
  -o "$TEST_DIR/physical-tests"
"$TEST_DIR/physical-tests"

# 4. 配置、电脑组解锁、按设备记忆、多槽位、PortableProfile 隔离、损坏备份与断线宽限期测试
swiftc Sources/UUDisplay/Config.swift tests/config-main.swift -o "$TEST_DIR/config-tests"
"$TEST_DIR/config-tests"

# 5. UUReader AX 树权威表解析与防误触测试
swiftc Sources/UUDisplay/UUReader.swift tests/reader-main.swift -o "$TEST_DIR/reader-tests"
"$TEST_DIR/reader-tests"

# 6. Watchdog 抗误杀测试（心跳兼容、单调时钟、连续 2 次超时确认、休眠唤醒跳变宽限）
swiftc \
  Sources/UUDisplay/Watchdog.swift \
  Sources/UUDisplay/PhysicalDisplays.swift \
  Sources/UUDisplay/BuiltInBrightness.swift \
  Sources/UUDisplay/UUMonitor.swift \
  Sources/UUDisplay/UUConnectionState.swift \
  Sources/UUDisplay/PowerAssertion.swift \
  Sources/UUDisplay/UUReader.swift \
  Sources/UUDisplay/Log.swift \
  Sources/UUDisplay/Config.swift \
  tests/watchdog-main.swift \
  -o "$TEST_DIR/watchdog-tests"
"$TEST_DIR/watchdog-tests"

# 7. WindowSyncServer 真实 localhost HTTP 端到端测试（401/400/200/404/408/409/413/500/503/100-continue/0600 Token/16KB 上限）与 WindowSyncClient 测试
swiftc \
  Sources/UUDisplay/WindowSyncServer.swift \
  Sources/UUDisplay/WindowSyncClient.swift \
  Sources/UUDisplay/PhysicalDisplays.swift \
  Sources/UUDisplay/Log.swift \
  Sources/UUDisplay/Config.swift \
  tests/windowsync-main.swift \
  -o "$TEST_DIR/windowsync-tests"
"$TEST_DIR/windowsync-tests"

# 8. Coordinator 端到端编排状态机、WindowCalibratorModel 与 Log 轮转/折叠全隔离测试
swiftc \
  -import-objc-header Sources/CGVirtualDisplayBridge/include/CGVirtualDisplay.h \
  Sources/UUDisplay/Coordinator.swift \
  Sources/UUDisplay/DisplayManager.swift \
  Sources/UUDisplay/PhysicalDisplays.swift \
  Sources/UUDisplay/BuiltInBrightness.swift \
  Sources/UUDisplay/UUMonitor.swift \
  Sources/UUDisplay/UUConnectionState.swift \
  Sources/UUDisplay/PowerAssertion.swift \
  Sources/UUDisplay/UUReader.swift \
  Sources/UUDisplay/WindowCalibrator.swift \
  Sources/UUDisplay/Log.swift \
  Sources/UUDisplay/Config.swift \
  tests/coordinator-main.swift \
  -o "$TEST_DIR/coordinator-tests"
"$TEST_DIR/coordinator-tests"
