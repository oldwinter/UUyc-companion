# Windows 控制端窗口尺寸同步脚本（`uuyc-window-sync.ps1`）

当你在 Windows 电脑上用 **UU远程** 窗口模式（例如半屏、三分之二屏或任意拖放大小）远程操控 Mac 时，运行此轻量 PowerShell 脚本即可自动读取 UU远程 窗口的精确物理客户区像素，并通过局域网或 Tailscale 自动告知被控 Mac 的 **UU远程伴侣（v1.5.0+）** 调整虚拟屏尺寸，实现零黑边铺满。

## 前置准备（在被控 Mac 上）

1. 打开 **UU远程伴侣 › 设置… › 设置被控端**
2. 开启 **「启用窗口尺寸同步服务」**
3. 若从另一台设备（局域网 / Tailscale）上报，勾选 **「允许局域网 / Tailscale 访问」**
4. 点击 **「复制 Token」**

## 用法示例（Windows PowerShell）

建议把 Token 放到环境变量中（避免明文留在命令行历史里）：

```powershell
$env:UUYC_SYNC_TOKEN = "<粘贴被控 Mac 上复制的 Token>"
```

### 1. 单次同步当前窗口（`-Once`）

```powershell
powershell -ExecutionPolicy Bypass -File .\uuyc-window-sync.ps1 `
  -TargetUrl "http://<被控Mac局域网或Tailscale-IP>:18421" `
  -Device "Windows PC" `
  -Save `
  -Once
```

### 2. 持续监听窗口变化（`-Watch`，停稳 500ms 自动同步）

拖动 UU远程 窗口边缘或贴边半屏后，松手停稳约 0.5 秒即自动上报，Mac 虚拟屏原地平滑变焦贴满窗口：

```powershell
powershell -ExecutionPolicy Bypass -File .\uuyc-window-sync.ps1 `
  -TargetUrl "http://<被控Mac局域网或Tailscale-IP>:18421" `
  -Device "Windows PC" `
  -SlotName "半屏" `
  -Save `
  -Watch
```

### 3. 扣除顶部/底部工具栏像素

如果 UU远程 窗口内部顶部有固定工具栏（例如 36px），可通过 `-InsetTop` / `-InsetBottom` 精确扣除：

```powershell
powershell -ExecutionPolicy Bypass -File .\uuyc-window-sync.ps1 `
  -TargetUrl "http://<被控Mac-IP>:18421" `
  -InsetTop 36 `
  -Save `
  -Watch
```

## 参数说明

| 参数 | 说明 | 默认值 |
| --- | --- | --- |
| `-TargetUrl` | 被控 Mac 地址（如 `http://100.x.y.z:18421`） | 必填 |
| `-Token` | Bearer Token（推荐改为设置 `$env:UUYC_SYNC_TOKEN`） | `$env:UUYC_SYNC_TOKEN` |
| `-Device` | 写入被控 Mac 记忆/槽位的设备名（建议与 UU 设备名一致） | 本机 `$env:COMPUTERNAME` |
| `-SlotName` | 可选命名槽位（如 `半屏`、`全屏`） | 空 |
| `-Save` | 是否保存到被控 Mac 的按设备记忆中 | 关 |
| `-HiDPI` | 高清策略：`Auto`（标准桌面逻辑尺寸 ≤ 2560×1600 或缩放 ≥ 150% 时自动按逻辑客户区开启 2x HiDPI，兼顾 1080p@100%/125%/150%）、`Force2x`（强制按逻辑客户区 2x 高清）、`Off`（1x 原始物理像素） | `Auto` |
| `-InsetTop` / `-InsetBottom` | 扣除窗口内顶部/底部物理像素 | `0` |
| `-WindowTitleContains` | 多窗口场景按标题关键字过滤 | 空（自动选面积最大的 UURemote 窗口） |
| `-Once` / `-Watch` | 单次同步或持续监听变化 | `-Once` |
| `-DebounceMs` | `-Watch` 模式下窗口停稳等待毫秒数 | `500` |
