<#
.SYNOPSIS
    UUyc-companion Windows 控制端窗口尺寸同步脚本（LAN / Tailscale）
.DESCRIPTION
    自动定位本机正在运行的 UURemote 远控窗口，读取客户区物理像素（Per-Monitor DPI Aware V2），
    通过 Bearer Token 上报至被控 Mac 的 UUyc-companion 内置 HTTP 服务（POST /v1/fit-window）。
.EXAMPLE
    $env:UUYC_SYNC_TOKEN = "<在被控 Mac 设置页复制的 Token>"
    .\uuyc-window-sync.ps1 -TargetUrl "http://100.x.y.z:18421" -Device "Windows PC" -Save -Once
.EXAMPLE
    .\uuyc-window-sync.ps1 -TargetUrl "http://100.x.y.z:18421" -Device "Windows PC" -SlotName "半屏" -Save -Watch
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$TargetUrl,

    [string]$Token = $env:UUYC_SYNC_TOKEN,

    [string]$Device = $env:COMPUTERNAME,

    [string]$SlotName = "",

    [switch]$Save,

    [ValidateSet("Auto", "Force2x", "Off")]
    [string]$HiDPI = "Auto",

    [int]$InsetTop = 0,

    [int]$InsetBottom = 0,

    [string]$WindowTitleContains = "",

    [switch]$Once,

    [switch]$Watch,

    [int]$DebounceMs = 500,

    [int]$PollMs = 200
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Token)) {
    Write-Error "缺少 Bearer Token：请通过 -Token 参数或 `$env:UUYC_SYNC_TOKEN 环境变量提供（可在被控 Mac 设置页一键复制）。" -ErrorAction Continue
    exit 2
}
$Token = $Token.Trim()
$TargetUrl = $TargetUrl.Trim()

if (-not $Once -and -not $Watch) {
    $Once = $true
}

if ($InsetTop -lt 0) {
    Write-Warning ("InsetTop={0} 小于 0，已自动规整为 0。" -f $InsetTop)
    $InsetTop = 0
}
if ($InsetBottom -lt 0) {
    Write-Warning ("InsetBottom={0} 小于 0，已自动规整为 0。" -f $InsetBottom)
    $InsetBottom = 0
}
if ($PollMs -lt 50) {
    Write-Warning ("PollMs={0} 过小，已自动规整为 50ms。" -f $PollMs)
    $PollMs = 50
}
if ($DebounceMs -lt 0) {
    Write-Warning ("DebounceMs={0} 小于 0，已自动规整为 0。" -f $DebounceMs)
    $DebounceMs = 0
}

[System.Net.ServicePointManager]::Expect100Continue = $false

if (-not ("UURemoteWindowHelper" -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class UURemoteWindowHelper
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll")]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    [DllImport("user32.dll")]
    private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr dpiContext);

    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern bool GetClientRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hWnd);

    public sealed class WindowSnapshot
    {
        public IntPtr Handle;
        public string ProcessName;
        public string Title;
        public int ClientWidth;
        public int ClientHeight;
        public uint Dpi;
    }

    public static string EnablePerMonitorDpiV2()
    {
        try
        {
            // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (IntPtr)(-4)
            if (SetProcessDpiAwarenessContext(new IntPtr(-4)))
            {
                return "per-monitor-v2";
            }
        }
        catch { }

        try
        {
            IntPtr prev = SetThreadDpiAwarenessContext(new IntPtr(-4));
            if (prev != IntPtr.Zero)
            {
                SetThreadDpiAwarenessContext(prev);
                return "thread-per-monitor-v2";
            }
        }
        catch { }

        try
        {
            if (SetProcessDPIAware())
            {
                return "system-dpi-fallback";
            }
        }
        catch { }

        return "failed";
    }

    public static WindowSnapshot FindBestUURemoteWindow(string titleFilter)
    {
        WindowSnapshot best = null;
        long bestArea = 0;

        IntPtr prevDpiCtx = IntPtr.Zero;
        try
        {
            prevDpiCtx = SetThreadDpiAwarenessContext(new IntPtr(-4));
        }
        catch { }

        try
        {
            EnumWindows((hWnd, lParam) =>
            {
                if (!IsWindowVisible(hWnd)) return true;

                RECT rc;
                if (!GetClientRect(hWnd, out rc)) return true;
                int w = rc.Right - rc.Left;
                int h = rc.Bottom - rc.Top;
                if (w < 320 || h < 240) return true;

                uint pid;
                GetWindowThreadProcessId(hWnd, out pid);
                if (pid == 0) return true;

                string procName = "";
                try
                {
                    using (var p = Process.GetProcessById((int)pid))
                    {
                        procName = p.ProcessName ?? "";
                    }
                }
                catch
                {
                    return true;
                }

                if (procName.IndexOf("UURemote", StringComparison.OrdinalIgnoreCase) < 0 ||
                    procName.IndexOf("Server", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    procName.IndexOf("Helper", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    procName.IndexOf("Daemon", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    procName.IndexOf("Service", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    return true;
                }

                var sb = new StringBuilder(512);
                GetWindowText(hWnd, sb, sb.Capacity);
                string title = sb.ToString();
                if (!string.IsNullOrEmpty(titleFilter) &&
                    title.IndexOf(titleFilter, StringComparison.OrdinalIgnoreCase) < 0)
                {
                    return true;
                }

                long area = (long)w * (long)h;
                if (area > bestArea)
                {
                    uint dpi = 96;
                    try
                    {
                        uint d = GetDpiForWindow(hWnd);
                        if (d > 0) dpi = d;
                    }
                    catch { }

                    bestArea = area;
                    best = new WindowSnapshot
                    {
                        Handle = hWnd,
                        ProcessName = procName,
                        Title = title,
                        ClientWidth = w,
                        ClientHeight = h,
                        Dpi = dpi
                    };
                }
                return true;
            }, IntPtr.Zero);
        }
        finally
        {
            if (prevDpiCtx != IntPtr.Zero)
            {
                try { SetThreadDpiAwarenessContext(prevDpiCtx); } catch { }
            }
        }

        return best;
    }
}
"@
}

$dpiMode = [UURemoteWindowHelper]::EnablePerMonitorDpiV2()
if ($dpiMode -eq "system-dpi-fallback") {
    Write-Warning "SetProcessDpiAwarenessContext(-4) 与线程级 DPI 切换失败，已退化为系统级 DPI 感知；多屏不同缩放比例下客户区像素可能存在轻微偏差。"
}
elseif ($dpiMode -ne "per-monitor-v2" -and $dpiMode -ne "thread-per-monitor-v2") {
    Write-Warning "DPI 感知初始化失败（SetProcessDpiAwarenessContext、SetThreadDpiAwarenessContext 与 SetProcessDPIAware 均返回失败），上报像素可能受 Windows 宿主 DPI 缩放影响。"
}

$endpoint = $TargetUrl.TrimEnd("/")
if (-not $endpoint.EndsWith("/v1/fit-window")) {
    $endpoint = "$endpoint/v1/fit-window"
}

function Get-CurrentTargetSize {
    $snap = [UURemoteWindowHelper]::FindBestUURemoteWindow($WindowTitleContains)
    if ($null -eq $snap) { return $null }

    $rawPhysW = [int]$snap.ClientWidth
    $rawPhysH = [int]($snap.ClientHeight - $InsetTop - $InsetBottom)
    if ($rawPhysW -lt 320 -or $rawPhysH -lt 240) {
        return $null
    }

    $scale = [Math]::Max(1.0, [Math]::Round($snap.Dpi / 96.0, 2))
    $physW = [int]($rawPhysW -band -2)
    $physH = [int]($rawPhysH -band -2)
    $logicalW = ([int][Math]::Round($rawPhysW / $scale)) -band -2
    $logicalH = ([int][Math]::Round($rawPhysH / $scale)) -band -2

    $useLogicalMode = $false
    $useHiDPI = $false
    $sendW = $physW
    $sendH = $physH

    if ($HiDPI -eq "Off") {
        $useLogicalMode = $false
        $useHiDPI = $false
        $sendW = $physW
        $sendH = $physH
    }
    elseif ($HiDPI -eq "Force2x") {
        $useLogicalMode = $true
        $useHiDPI = $true
        $sendW = $logicalW
        $sendH = $logicalH
    }
    else {
        # Auto：对标准桌面逻辑窗口（<= 2560x1600，覆盖 1080p@100%/125%/150%、2K@100%/125%/150%、4K@150%/200%）
        # 以及任何 >= 150% DPI 缩放屏幕，统一按 Windows 逻辑客户区大小上报 logicalMode=true + hiDPI=true，
        # 由被控 Mac 自动 x2 渲染高清虚拟屏，彻底消除 1080p 糊屏与 150% DPI 误缩成 960x540 问题。
        if (($logicalW -le 2560 -and $logicalH -le 1600) -or ($scale -ge 1.5)) {
            $useLogicalMode = $true
            $useHiDPI = $true
            $sendW = $logicalW
            $sendH = $logicalH
        }
        else {
            $useLogicalMode = $false
            $useHiDPI = $false
            $sendW = $physW
            $sendH = $physH
        }
    }

    if ($useLogicalMode -and $useHiDPI) {
        if ($sendW -lt 160 -or $sendH -lt 160 -or $sendW -gt 16384 -or $sendH -gt 16384) {
            return $null
        }
    }
    else {
        if ($sendW -lt 320 -or $sendH -lt 320 -or $sendW -gt 16384 -or $sendH -gt 16384) {
            return $null
        }
    }

    return [PSCustomObject]@{
        Width       = $sendW
        Height      = $sendH
        LogicalW    = $logicalW
        LogicalH    = $logicalH
        PhysicalW   = $physW
        PhysicalH   = $physH
        Scale       = $scale
        HiDPI       = $useHiDPI
        LogicalMode = $useLogicalMode
        Title       = $snap.Title
    }
}

function Send-FitWindow {
    param($Size)

    $bodyObj = [ordered]@{
        device      = $Device
        width       = $Size.Width
        height      = $Size.Height
        scale       = $Size.Scale
        hiDPI       = $Size.HiDPI
        logicalMode = [bool]$Size.LogicalMode
        save        = [bool]($Save -or -not [string]::IsNullOrWhiteSpace($SlotName))
    }
    if (-not [string]::IsNullOrWhiteSpace($SlotName)) {
        $bodyObj.slotName = $SlotName
    }

    $json = $bodyObj | ConvertTo-Json -Compress
    $headers = @{
        "Authorization" = "Bearer $Token"
    }

    try {
        $resp = Invoke-RestMethod -Uri $endpoint -Method Post -Headers $headers -ContentType "application/json; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec 5
        if ($null -eq $resp -or -not ($resp.PSObject.Properties.Name -contains "ok") -or -not [bool]$resp.ok) {
            $errCode = if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains "error") { [string]$resp.error } else { "ok=false" }
            $errDetail = if ($null -ne $resp -and $resp.PSObject.Properties.Name -contains "detail" -and -not [string]::IsNullOrWhiteSpace([string]$resp.detail)) { " ($($resp.detail))" } else { "" }
            Write-Warning ("同步被拒绝：{0}{1}" -f $errCode, $errDetail)
            return $false
        }
        $savedVal = if ($resp.PSObject.Properties.Name -contains "saved") { [bool]$resp.saved } else { $false }
        $appliedPhys = if ($resp.PSObject.Properties.Name -contains "width" -and $resp.PSObject.Properties.Name -contains "height") { "{0}x{1}" -f $resp.width, $resp.height } else { "{0}x{1}" -f $Size.Width, $Size.Height }
        $appliedLog = if ($resp.PSObject.Properties.Name -contains "logicalWidth" -and $resp.PSObject.Properties.Name -contains "logicalHeight") { "{0}x{1}" -f $resp.logicalWidth, $resp.logicalHeight } else { "{0}x{1}" -f $Size.LogicalW, $Size.LogicalH }
        Write-Host ("[{0}] 已同步 显示 {1} / 渲染 {2} (winScale={3}, hiDPI={4}, logicalMode={5}) -> ok={6} saved={7}" -f (Get-Date -Format "HH:mm:ss"), $appliedLog, $appliedPhys, $Size.Scale, $Size.HiDPI, $Size.LogicalMode, $resp.ok, $savedVal) -ForegroundColor Green
        return $true
    }
    catch {
        $serverDetail = ""
        try {
            $errBody = ""
            if ($_.ErrorDetails -and -not [string]::IsNullOrWhiteSpace($_.ErrorDetails.Message)) {
                $errBody = $_.ErrorDetails.Message
            }
            elseif ($_.Exception.Response) {
                $stream = $_.Exception.Response.GetResponseStream()
                if ($null -ne $stream) {
                    $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                    $errBody = $reader.ReadToEnd()
                    $reader.Dispose()
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($errBody)) {
                $parsedErr = $errBody | ConvertFrom-Json
                if ($null -ne $parsedErr -and $parsedErr.PSObject.Properties.Name -contains "error") {
                    $d = if ($parsedErr.PSObject.Properties.Name -contains "detail" -and -not [string]::IsNullOrWhiteSpace([string]$parsedErr.detail)) { " ($($parsedErr.detail))" } else { "" }
                    $serverDetail = " -> $($parsedErr.error)$d"
                }
            }
        }
        catch { }
        Write-Warning ("同步失败：{0}{1}" -f $_.Exception.Message, $serverDetail)
        return $false
    }
}

if ($Once -and -not $Watch) {
    $current = Get-CurrentTargetSize
    if ($null -eq $current) {
        Write-Error "未检测到可见的 UURemote 远控窗口，请先打开远控画面再重试。" -ErrorAction Continue
        exit 1
    }
    if (Send-FitWindow -Size $current) { exit 0 } else { exit 1 }
}

Write-Host ("正在监听 UURemote 窗口大小变化（停稳 {0}ms 自动同步到 {1}，按 Ctrl+C 退出）..." -f $DebounceMs, $endpoint) -ForegroundColor Cyan

$watchClock = [System.Diagnostics.Stopwatch]::StartNew()
$lastSentKey = ""
$pendingKey = ""
$pendingSize = $null
$pendingSinceMs = 0L

while ($true) {
    $cur = Get-CurrentTargetSize
    if ($null -ne $cur) {
        $nowMs = $watchClock.ElapsedMilliseconds
        $key = "{0}x{1}:{2}:{3}" -f $cur.Width, $cur.Height, $cur.HiDPI, $cur.LogicalMode
        if ($key -ne $pendingKey) {
            $pendingKey = $key
            $pendingSize = $cur
            $pendingSinceMs = $nowMs
        }
        elseif ($key -ne $lastSentKey -and ($nowMs - $pendingSinceMs) -ge $DebounceMs) {
            if (Send-FitWindow -Size $pendingSize) {
                $lastSentKey = $key
            }
            else {
                $pendingSinceMs = $watchClock.ElapsedMilliseconds + 1500
            }
        }
    }
    else {
        $pendingKey = ""
        $pendingSize = $null
    }
    Start-Sleep -Milliseconds $PollMs
}
