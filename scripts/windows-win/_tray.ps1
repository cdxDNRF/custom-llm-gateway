# ============================================================
# dsh-llm-gateway — Windows 系统托盘图标（NotifyIcon）
#
# 功能：
#   • 单实例运行（Mutex: Local\dsh-llm-gateway-tray）
#   • 右键菜单：打开 Web 控制台 / 重启网关 / 启动或停止网关 / 查看日志 / 关闭网关并退出
#   • 左键双击图标：直接打开 Web 控制台 http://127.0.0.1:<port>/
#   • 状态指示：绿点 = Win 端运行中；蓝点 = WSL/外部运行中；红点 = 已停止；橙点 = 操作中
# ============================================================

param([switch]$SelfCheck)

$scriptsDir = Split-Path -Parent $PSCommandPath
$projRoot   = Split-Path -Parent (Split-Path -Parent $scriptsDir)
. (Join-Path $scriptsDir '_gateway-lib.ps1')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 高分屏 DPI 感知 & GDI Icon 句柄释放
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class GatewayTrayNative {
    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool DestroyIcon(IntPtr hIcon);
}
'@ -ErrorAction SilentlyContinue

try { [GatewayTrayNative]::SetProcessDPIAware() | Out-Null } catch {}
[System.Windows.Forms.Application]::EnableVisualStyles()

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\dsh-llm-gateway-tray', [ref]$createdNew)
if (-not $SelfCheck -and -not $createdNew) {
    $mutex.Dispose()
    exit 0
}

$cfg = Get-GatewayConfig $projRoot
$consoleUrl = "http://127.0.0.1:$($cfg.Port)/"

# ── 绘制托盘图标（32x32 ARGB + 右下角状态灯）──
$script:iconHandles = New-Object System.Collections.Generic.List[IntPtr]
function New-GatewayStatusIcon([System.Drawing.Color]$dotColor) {
    $size = 32
    $bmp = New-Object System.Drawing.Bitmap($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g.Clear([System.Drawing.Color]::Transparent)

        # 圆角深靛蓝底座
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $r = 7; $w = 29; $h = 29; $x = 1; $y = 1
        $path.AddArc($x, $y, $r * 2, $r * 2, 180, 90)
        $path.AddArc($x + $w - $r * 2, $y, $r * 2, $r * 2, 270, 90)
        $path.AddArc($x + $w - $r * 2, $y + $h - $r * 2, $r * 2, $r * 2, 0, 90)
        $path.AddArc($x, $y + $h - $r * 2, $r * 2, $r * 2, 90, 90)
        $path.CloseFigure()

        $bgBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
            ([System.Drawing.Point]::new(0, 0)),
            ([System.Drawing.Point]::new(32, 32)),
            ([System.Drawing.Color]::FromArgb(255, 37, 47, 89)),
            ([System.Drawing.Color]::FromArgb(255, 17, 24, 48))
        )
        $borderPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(220, 99, 102, 241), 1.4)
        $g.FillPath($bgBrush, $path)
        $g.DrawPath($borderPen, $path)
        $bgBrush.Dispose()
        $borderPen.Dispose()
        $path.Dispose()

        # 网关中继弧线与中心节点（高对比青白）
        $arcPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 224, 242, 254), 2.4)
        $arcPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
        $arcPen.EndCap   = [System.Drawing.Drawing2D.LineCap]::Round
        $g.DrawArc($arcPen, 7, 7, 17, 17, 35, 275)
        $arcPen.Dispose()

        $barBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 56, 189, 248))
        $g.FillEllipse($barBrush, 13, 13, 6, 6)
        $g.FillRectangle($barBrush, 16, 15, 7, 2.5)
        $barBrush.Dispose()

        # 右下角状态圆点 + 深色描边
        $ringBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 15, 23, 42))
        $g.FillEllipse($ringBrush, 20, 20, 11, 11)
        $ringBrush.Dispose()

        $dotBrush = New-Object System.Drawing.SolidBrush($dotColor)
        $g.FillEllipse($dotBrush, 22, 22, 7, 7)
        $dotBrush.Dispose()
    } finally {
        $g.Dispose()
    }

    $hIcon = $bmp.GetHicon()
    $script:iconHandles.Add($hIcon) | Out-Null
    $icon = [System.Drawing.Icon]::FromHandle($hIcon)
    $bmp.Dispose()
    return $icon
}

$icons = @{
    win      = New-GatewayStatusIcon ([System.Drawing.Color]::FromArgb(255, 16, 185, 129))
    external = New-GatewayStatusIcon ([System.Drawing.Color]::FromArgb(255, 56, 189, 248))
    busy     = New-GatewayStatusIcon ([System.Drawing.Color]::FromArgb(255, 245, 158, 11))
    stopped  = New-GatewayStatusIcon ([System.Drawing.Color]::FromArgb(255, 239, 68, 68))
}

# ── 构建托盘图标与右键菜单 ──
$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Icon = $icons.stopped
$notify.Text = 'dsh-llm-gateway'

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$menu.ShowImageMargin = $false
$menu.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

$itemStatus  = New-Object System.Windows.Forms.ToolStripMenuItem('状态：检测中…')
$itemStatus.Enabled = $false

$itemOpen    = New-Object System.Windows.Forms.ToolStripMenuItem("打开 Web 控制台 (:$($cfg.Port))")
$itemOpen.Font = New-Object System.Drawing.Font($menu.Font, [System.Drawing.FontStyle]::Bold)

$itemRestart = New-Object System.Windows.Forms.ToolStripMenuItem('重启网关')
$itemToggle  = New-Object System.Windows.Forms.ToolStripMenuItem('停止网关')
$itemLog     = New-Object System.Windows.Forms.ToolStripMenuItem('查看运行日志')
$itemErrLog  = New-Object System.Windows.Forms.ToolStripMenuItem('查看错误日志')
$itemQuitAll = New-Object System.Windows.Forms.ToolStripMenuItem('关闭网关并退出')
$itemQuitUi  = New-Object System.Windows.Forms.ToolStripMenuItem('仅退出托盘图标')

$menu.Items.AddRange(@(
    $itemStatus,
    $itemOpen,
    (New-Object System.Windows.Forms.ToolStripSeparator),
    $itemRestart,
    $itemToggle,
    $itemLog,
    $itemErrLog,
    (New-Object System.Windows.Forms.ToolStripSeparator),
    $itemQuitAll,
    $itemQuitUi
))
$notify.ContextMenuStrip = $menu

# ── 异步状态机（避免阻塞 WinForms 消息循环）──
$script:busyAction = $null     # $null | 'starting' | 'restarting' | 'stopping' | 'exiting'
$script:phase = ''
$script:phaseStart = [DateTime]::UtcNow
$script:spawnedProc = $null
$script:lastRuntime = $null

function Update-TrayView {
    $cfgLatest = Get-GatewayConfig $projRoot
    $state = Get-GatewayRuntimeState $projRoot $cfgLatest.Port
    $script:lastRuntime = $state

    if ($null -ne $script:busyAction) {
        $notify.Icon = $icons.busy
        $label = switch ($script:busyAction) {
            'restarting' { '正在重启网关…' }
            'starting'   { '正在启动网关…' }
            'stopping'   { '正在停止网关…' }
            'exiting'    { '正在关闭网关并退出…' }
        }
        $notify.Text = "dsh-llm-gateway · $label"
        $itemStatus.Text = "状态：$label"
        $itemRestart.Enabled = $false
        $itemToggle.Enabled  = $false
        $itemQuitAll.Enabled = $false
    } else {
        $itemQuitAll.Enabled = $true
        switch ($state.Status) {
            'win' {
                $notify.Icon = $icons.win
                $pidText = ($state.Pids -join ',')
                $notify.Text = "dsh-llm-gateway · 运行中 (端口 $($cfgLatest.Port))"
                $itemStatus.Text = "状态：运行中 · 端口 $($cfgLatest.Port) (PID $pidText)"
                $itemToggle.Text = '停止网关'
                $itemToggle.Enabled = $true
                $itemRestart.Enabled = $true
            }
            'external' {
                $notify.Icon = $icons.external
                $notify.Text = "dsh-llm-gateway · 外部/WSL 运行中 ($($cfgLatest.Port))"
                $itemStatus.Text = "状态：端口 $($cfgLatest.Port) 由 $($state.OwnerName) 占用"
                $itemToggle.Text = '停止网关（外部运行中）'
                $itemToggle.Enabled = $false
                $itemRestart.Enabled = $false
            }
            default {
                $notify.Icon = $icons.stopped
                $notify.Text = 'dsh-llm-gateway · 已停止'
                $itemStatus.Text = '状态：已停止'
                $itemToggle.Text = '启动网关'
                $itemToggle.Enabled = $true
                $itemRestart.Enabled = $true
            }
        }
    }

    $hasErr = (Test-Path $cfgLatest.ErrFile) -and ((Get-Item $cfgLatest.ErrFile).Length -gt 0)
    $itemErrLog.Visible = $hasErr
}

function Show-TrayError([string]$title, [string]$msg) {
    [System.Windows.Forms.MessageBox]::Show(
        $msg,
        $title,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
}

$actionTimer = New-Object System.Windows.Forms.Timer
$actionTimer.Interval = 250

$statusTimer = New-Object System.Windows.Forms.Timer
$statusTimer.Interval = 5000

function Start-GatewayAsync([string]$mode) {
    $cfgLatest = Get-GatewayConfig $projRoot
    $state = Get-GatewayRuntimeState $projRoot $cfgLatest.Port
    if ($state.Status -eq 'external') {
        Show-TrayError 'dsh-llm-gateway' "端口 $($cfgLatest.Port) 正被 $($state.OwnerName)（如 WSL 端网关）占用，Windows 托盘无法直接控制它。"
        return
    }
    $script:busyAction = $mode
    $script:spawnedProc = $null
    $script:phaseStart = [DateTime]::UtcNow
    if ($state.Status -eq 'win') {
        Stop-GatewayProcesses $projRoot | Out-Null
        $script:phase = 'wait-stop'
    } elseif ($mode -eq 'stopping') {
        $script:busyAction = $null
        Update-TrayView
        return
    } else {
        $script:phase = 'launch'
    }
    Update-TrayView
    $actionTimer.Start()
}

function Exit-TrayApp {
    $statusTimer.Stop()
    $actionTimer.Stop()
    $notify.Visible = $false
    $notify.Dispose()
    $menu.Dispose()
    foreach ($ic in $icons.Values) { $ic.Dispose() }
    foreach ($h in $script:iconHandles) {
        try { [GatewayTrayNative]::DestroyIcon($h) | Out-Null } catch {}
    }
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
    [System.Windows.Forms.Application]::Exit()
}

$actionTimer.Add_Tick({
    $cfgLatest = Get-GatewayConfig $projRoot
    $elapsed = ([DateTime]::UtcNow - $script:phaseStart).TotalSeconds

    if ($script:phase -eq 'wait-stop') {
        $stillWin = @(Get-GatewayNodeProcesses $projRoot)
        $bindable = Test-PortBindable $cfgLatest.Port
        if (($stillWin.Count -eq 0 -and $bindable) -or $elapsed -ge 8) {
            if ($script:busyAction -eq 'stopping') {
                $actionTimer.Stop()
                $script:busyAction = $null
                Update-TrayView
                $notify.ShowBalloonTip(2000, 'dsh-llm-gateway', 'Windows 端网关已停止。', [System.Windows.Forms.ToolTipIcon]::Info)
                return
            }
            if ($script:busyAction -eq 'exiting') {
                Exit-TrayApp
                return
            }
            $script:phase = 'launch'
        }
        return
    }

    if ($script:phase -eq 'launch') {
        if (-not (Test-PortBindable $cfgLatest.Port)) {
            $actionTimer.Stop()
            $script:busyAction = $null
            Update-TrayView
            Show-TrayError 'dsh-llm-gateway 启动失败' "端口 $($cfgLatest.Port) 未能释放，无法启动。"
            return
        }
        try {
            $script:spawnedProc = Start-GatewayNodeProcess $cfgLatest
            $script:phase = 'wait-ready'
            $script:phaseStart = [DateTime]::UtcNow
        } catch {
            $actionTimer.Stop()
            $script:busyAction = $null
            Update-TrayView
            Show-TrayError 'dsh-llm-gateway 启动失败' ($_.Exception.Message)
        }
        return
    }

    if ($script:phase -eq 'wait-ready') {
        if ($null -ne $script:spawnedProc -and $script:spawnedProc.HasExited) {
            $actionTimer.Stop()
            $code = $script:spawnedProc.ExitCode
            $script:busyAction = $null
            Update-TrayView
            $tail = ''
            if (Test-Path $cfgLatest.ErrFile) {
                $tail = (Get-Content $cfgLatest.ErrFile -Tail 8 -ErrorAction SilentlyContinue) -join "`n"
            }
            Show-TrayError 'dsh-llm-gateway 启动失败' "网关进程已退出（退出码 $code）。`n`n$tail"
            return
        }

        $listening = Get-NetTCPConnection -LocalPort $cfgLatest.Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($listening) {
            try {
                $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$($cfgLatest.Port)/" -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
                if ($resp.StatusCode -eq 200) {
                    $actionTimer.Stop()
                    $wasAction = $script:busyAction
                    $script:busyAction = $null
                    Update-TrayView
                    $msg = if ($wasAction -eq 'restarting') {
                        "网关已重启就绪（端口 $($cfgLatest.Port)）"
                    } else {
                        "网关已启动就绪（端口 $($cfgLatest.Port)）"
                    }
                    $notify.ShowBalloonTip(2000, 'dsh-llm-gateway', $msg, [System.Windows.Forms.ToolTipIcon]::Info)
                    return
                }
            } catch {
                # HTTP 服务刚监听尚未完全就绪，下一轮再测
            }
        }

        if ($elapsed -ge 20) {
            $actionTimer.Stop()
            $script:busyAction = $null
            Update-TrayView
            Show-TrayError 'dsh-llm-gateway 启动超时' "网关在 20 秒内未响应 HTTP，请查看日志：`n$($cfgLatest.ErrFile)"
        }
    }
})

$statusTimer.Add_Tick({
    if ($null -eq $script:busyAction) { Update-TrayView }
})

$menu.Add_Opening({ Update-TrayView })
$itemOpen.Add_Click({ Start-Process "http://127.0.0.1:$((Get-GatewayConfig $projRoot).Port)/" })
$notify.Add_MouseDoubleClick({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        Start-Process "http://127.0.0.1:$((Get-GatewayConfig $projRoot).Port)/"
    }
})

$itemRestart.Add_Click({ Start-GatewayAsync 'restarting' })
$itemToggle.Add_Click({
    $cfgLatest = Get-GatewayConfig $projRoot
    $state = Get-GatewayRuntimeState $projRoot $cfgLatest.Port
    if ($state.Status -eq 'win') { Start-GatewayAsync 'stopping' }
    else { Start-GatewayAsync 'starting' }
})

$itemLog.Add_Click({
    $f = (Get-GatewayConfig $projRoot).LogFile
    if (Test-Path $f) { Start-Process $f }
    else { Show-TrayError 'dsh-llm-gateway' "暂无运行日志：$f" }
})
$itemErrLog.Add_Click({
    $f = (Get-GatewayConfig $projRoot).ErrFile
    if (Test-Path $f) { Start-Process $f }
})

$itemQuitAll.Add_Click({
    $cfgLatest = Get-GatewayConfig $projRoot
    $state = Get-GatewayRuntimeState $projRoot $cfgLatest.Port
    if ($state.Status -eq 'win') {
        $script:busyAction = 'exiting'
        $script:phase = 'wait-stop'
        $script:phaseStart = [DateTime]::UtcNow
        Stop-GatewayProcesses $projRoot | Out-Null
        Update-TrayView
        $actionTimer.Start()
    } else {
        Exit-TrayApp
    }
})
$itemQuitUi.Add_Click({ Exit-TrayApp })

if ($SelfCheck) {
    Update-TrayView
    $out = [PSCustomObject]@{
        StatusText = $itemStatus.Text
        Tooltip    = $notify.Text
        MenuItems  = $menu.Items.Count
    } | ConvertTo-Json -Compress
    Write-Output $out
    $notify.Visible = $false
    $notify.Dispose()
    $menu.Dispose()
    foreach ($ic in $icons.Values) { $ic.Dispose() }
    foreach ($h in $script:iconHandles) {
        try { [GatewayTrayNative]::DestroyIcon($h) | Out-Null } catch {}
    }
    if ($createdNew) { try { $mutex.ReleaseMutex() } catch {} }
    $mutex.Dispose()
    exit 0
}

Update-TrayView
$notify.Visible = $true
$statusTimer.Start()
[System.Windows.Forms.Application]::Run()
