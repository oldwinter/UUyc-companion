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
    Write-Error "缺少 Bearer Token：请通过 -Token 参数或 `$env:UUYC_SYNC_TOKEN 环境变量提供（可在被控 Mac 设置页一键复制）。"
    exit 2
}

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

        EnumWindows((hWnd, lParam) =>
        {
            if (!IsWindowVisible(hWnd)) return true;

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

            if (procName.IndexOf("UURemote", StringComparison.OrdinalIgnoreCase) < 0)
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

            RECT rc;
            if (!GetClientRect(hWnd, out rc)) return true;
            int w = rc.Right - rc.Left;
            int h = rc.Bottom - rc.Top;
            if (w < 320 || h < 240) return true;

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

        return best;
    }
}
"@

$dpiMode = [UURemoteWindowHelper]::EnablePerMonitorDpiV2()
if ($dpiMode -eq "system-dpi-fallback") {
    Write-Warning "SetProcessDpiAwarenessContext(-4) 失败，已退化为系统级 DPI 感知；多屏不同缩放比例下客户区像素可能存在轻微偏差。"
}
elseif ($dpiMode -ne "per-monitor-v2") {
    Write-Warning "DPI 感知初始化失败（SetProcessDpiAwarenessContext 与 SetProcessDPIAware 均返回 false），上报像素可能受 Windows 宿主 DPI 缩放影响。"
}

$endpoint = $TargetUrl.TrimEnd("/")
if (-not $endpoint.EndsWith("/v1/fit-window")) {
    $endpoint = "$endpoint/v1/fit-window"
}

function Get-CurrentTargetSize {
    $snap = [UURemoteWindowHelper]::FindBestUURemoteWindow($WindowTitleContains)
    if ($null -eq $snap) { return $null }

    $w = [int]($snap.ClientWidth -band -2)
    $h = [int](($snap.ClientHeight - $InsetTop - $InsetBottom) -band -2)
    if ($w -lt 320 -or $h -lt 320 -or $w -gt 16384 -or $h -gt 16384) {
        return $null
    }
    $scale = [Math]::Round($snap.Dpi / 96.0, 2)
    return [PSCustomObject]@{
        Width  = $w
        Height = $h
        Scale  = $scale
        HiDPI  = ($scale -ge 1.5)
        Title  = $snap.Title
    }
}

function Send-FitWindow {
    param($Size)

    $bodyObj = [ordered]@{
        device = $Device
        width  = $Size.Width
        height = $Size.Height
        scale  = $Size.Scale
        hiDPI  = $Size.HiDPI
        save   = [bool]($Save -or -not [string]::IsNullOrWhiteSpace($SlotName))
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
        Write-Host ("[{0}] 已同步 {1}x{2} (scale={3}, hiDPI={4}) -> ok={5} saved={6}" -f (Get-Date -Format "HH:mm:ss"), $Size.Width, $Size.Height, $Size.Scale, $Size.HiDPI, $resp.ok, $resp.saved) -ForegroundColor Green
        return $true
    }
    catch {
        Write-Warning ("同步失败：{0}" -f $_.Exception.Message)
        return $false
    }
}

if ($Once -and -not $Watch) {
    $current = Get-CurrentTargetSize
    if ($null -eq $current) {
        Write-Error "未检测到可见的 UURemote 远控窗口，请先打开远控画面再重试。"
        exit 1
    }
    if (Send-FitWindow -Size $current) { exit 0 } else { exit 1 }
}

Write-Host ("正在监听 UURemote 窗口大小变化（停稳 {0}ms 自动同步到 {1}，按 Ctrl+C 退出）..." -f $DebounceMs, $endpoint) -ForegroundColor Cyan

$lastSentKey = ""
$pendingKey = ""
$pendingSize = $null
$pendingSince = [DateTime]::MinValue

while ($true) {
    $cur = Get-CurrentTargetSize
    if ($null -ne $cur) {
        $key = "{0}x{1}:{2}" -f $cur.Width, $cur.Height, $cur.HiDPI
        if ($key -ne $pendingKey) {
            $pendingKey = $key
            $pendingSize = $cur
            $pendingSince = [DateTime]::UtcNow
        }
        elseif ($key -ne $lastSentKey -and ([DateTime]::UtcNow - $pendingSince).TotalMilliseconds -ge $DebounceMs) {
            if (Send-FitWindow -Size $pendingSize) {
                $lastSentKey = $key
            }
            else {
                $pendingSince = [DateTime]::UtcNow.AddMilliseconds(1500)
            }
        }
    }
    Start-Sleep -Milliseconds $PollMs
}
