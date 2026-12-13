# macOS 控制端窗口尺寸同步模式（`--sync-window-to`）

当你从另一台 Mac 用 **UU远程** 窗口模式远程操控被控 Mac 时，可直接复用 `UUyc companion.app` 内置的 `--sync-window-to` CLI 子命令，自动采集本机 `UURemote` 远控窗口几何尺寸与所在显示器的 `backingScaleFactor`，自动上报至被控 Mac。

## 前置准备（在被控 Mac 上）

1. 打开 **UU远程伴侣 › 设置… › 设置被控端**
2. 开启 **「启用窗口尺寸同步服务」** 与 **「允许局域网 / Tailscale 访问」**
3. 点击 **「复制 Token」**

## 用法示例（在控制端 Mac 终端执行）

推荐通过环境变量或权限为 `0600` 的文件传递 Token（不走命令行明文参数，避免在进程列表中泄露）：

```bash
export UUYC_SYNC_TOKEN="<粘贴被控 Mac 上复制的 Token>"
```

### 1. 单次同步当前窗口

```bash
"/Applications/UUyc companion.app/Contents/MacOS/UUDisplay" \
  --sync-window-to "http://<被控Mac局域网或Tailscale-IP>:18421" \
  --token-env UUYC_SYNC_TOKEN \
  --device "MacBook Pro" \
  --save
```

### 2. 持续监听窗口拖拽变化（`--watch`，停稳 500ms 自动上报）

```bash
"/Applications/UUyc companion.app/Contents/MacOS/UUDisplay" \
  --sync-window-to "http://<被控Mac-IP>:18421" \
  --token-env UUYC_SYNC_TOKEN \
  --device "MacBook Pro" \
  --slot "半屏" \
  --save \
  --watch
```

### 3. 从文件读取 Token 并扣除顶部工具栏像素

```bash
"/Applications/UUyc companion.app/Contents/MacOS/UUDisplay" \
  --sync-window-to "http://<被控Mac-IP>:18421" \
  --token-file ~/.config/uuyc-sync-token \
  --inset-top 40 \
  --watch
```

## 参数说明

| 参数 | 说明 | 默认值 |
| --- | --- | --- |
| `--sync-window-to <url>` | 被控 Mac 地址（如 `http://100.x.y.z:18421`） | 必填 |
| `--token-env <VAR>` | 读取 Bearer Token 的环境变量名 | `UUYC_SYNC_TOKEN` |
| `--token-file <path>` | 从文件读取 Bearer Token（优先于 `--token-env`） | 无 |
| `--device <name>` | 写入被控 Mac 记忆/槽位的设备名 | 本机名称 |
| `--slot <name>` | 可选命名槽位（如 `半屏`、`全屏`） | 无 |
| `--inset-top <px>` / `--inset-bottom <px>` | 扣除顶部/底部物理像素（标准窗口标题栏会自动扣除，全屏时不扣） | `0` |
| `--save` | 保存为该设备上次记忆（带 `--slot` 时自动保存） | 关 |
| `--watch` | 持续监听窗口大小变化，停稳 500ms 自动上报 | 关（默认单次） |
