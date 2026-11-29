# ============================================================
# dsh-llm-gateway — Windows 静默启动（完全无窗口）
#
# ★ 桌面快捷方式指向本文件。双击后什么都不出现，网关在后台跑。
#   状态：Status-Gateway-Win.bat / 控制台 http://127.0.0.1:8790/
#   停止：Stop-Gateway-Win.bat
#
# 为什么用它而不用 bat / VBS（都实测踩过坑）：
#   - bat 的 start /min 只是最小化，任务栏仍有一个常驻黑窗口；
#   - VBS(wscript) 在部分环境报「内存资源不足」误报，不可靠；
#   - PowerShell 的 Start-Process -WindowStyle Hidden 是真·无窗口，
#     且由本脚本自己处理端口检测，行为可预期。
#
# 行为：
#   端口 8790 可绑定   → 隐藏启动网关（无窗口、不弹浏览器）
#   端口 8790 不可绑定 → 判断是「Win 端已在跑」还是「WSL 端占着」，分别提示
#   启动后校验       → 起不来就弹窗报原因（不再静默"一闪而过"）
# ============================================================

# -NoGui：把失败原因打到控制台而不弹窗。
#   给「从 cmd/bat 手动运行」和自动化测试用（弹窗是模态的，会阻塞脚本）。
#
# ⚠️ param 必须是脚本第一条语句 —— 放在 $proj 赋值之后会在运行时直接报错
#（PowerShell 语法解析器不检查这一点，只有真跑才发现）。
param([switch]$NoGui, [switch]$NoTray, [switch]$NoOpenOnRunning)

$scriptsDir = Split-Path -Parent $PSCommandPath
$proj       = Split-Path -Parent (Split-Path -Parent $scriptsDir)
. (Join-Path $scriptsDir '_gateway-lib.ps1')

$cfg   = Get-GatewayConfig $proj
$home_ = $cfg.HomeDir
$log   = $cfg.LogFile
$err   = $cfg.ErrFile
$port  = $cfg.Port
if (-not (Test-Path $home_)) { New-Item -ItemType Directory -Path $home_ | Out-Null }

# ── 弹窗（失败时用；Add-Type WinForms 在 PS 5.1 自带，不依赖 wscript）──
function Show-ErrorBox([string]$message) {
    if ($NoGui) {
        Write-Host $message
        return
    }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [System.Windows.Forms.MessageBox]::Show(
            $message, 'dsh-llm-gateway 启动失败',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } catch {
        # 弹窗失败也要留下痕迹（用户可能从 bat 里跑，有控制台就能看到）。
        Write-Host $message
    }
}

# ── 首次运行：装依赖（隐藏窗口执行，等它完成）──
if (-not (Test-Path (Join-Path $proj 'node_modules\tsx\dist\cli.mjs'))) {
    Start-Process -WindowStyle Hidden -FilePath 'cmd.exe' `
        -ArgumentList "/c cd /d `"$proj`" && pnpm install --ignore-scripts >> `"$log`" 2>&1" `
        -WorkingDirectory $proj -Wait
}

# ── 判断 Web 端口：若 Windows 端自己已在跑，秒速拉起托盘并退出（无需等 WSL2 端口回收重试）──
$state = Get-GatewayRuntimeState $proj $port
if ($state.Status -eq 'win') {
    if (-not $NoTray) { Start-GatewayTray $scriptsDir }
    if (-not $NoOpenOnRunning -and -not $NoGui) {
        Start-Process "http://127.0.0.1:$port/"
    }
    exit 0
}

# ── 端口占用重试（处理刚停掉 WSL 端时 WSL2 端口延迟归还的问题）──
$bindable = Test-PortBindable $port
$attempt = 0
while (-not $bindable -and $attempt -lt 10) {
    $attempt++
    Start-Sleep -Milliseconds 800
    $bindable = Test-PortBindable $port
}

if (-not $bindable) {
    Show-ErrorBox @"
$port 端口被占用，但不是 Windows 端网关（很可能是 WSL 端的网关在运行，
或刚停掉 WSL 端、其转发端点尚未回收）。

两端共用同一组端口，同时只能跑一个。请选择：

  ① 用 WSL 端（现在就能用）
     直接访问控制台：http://127.0.0.1:$port/

  ② 改用 Windows 端（推荐日常使用，可关掉 WSL 省内存）
     先在 WSL 里停止：cd ~/dsh-llm-gateway && bash scripts/stop.sh
     等 10 秒后再双击本快捷方式（WSL2 释放端口需要几秒）。

提示：判断哪一端在跑 —— 桌面「状态(Win)」脚本，或 WSL 里 bash scripts/status.sh。
"@
    exit 1
}

# ── 隐藏启动网关（复用 _gateway-lib.ps1）──
$proc = Start-GatewayNodeProcess $cfg

# ── 启动后校验（最多等 20 秒）──
$ready = $false
for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 500
    if ($proc.HasExited) { break }
    try {
        $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$port/" -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
        if ($resp.StatusCode -eq 200) { $ready = $true; break }
    } catch {
        # 还没起来，继续等。
    }
}

if ($ready) {
    if (-not $NoTray) { Start-GatewayTray $scriptsDir }
    exit 0
}

# ── 失败：从 err.log 提取关键错误并弹窗 ──
$detail = ''
if (Test-Path $err) {
    # 只保留有价值的行：错误行 + EADDRINUSE 之类的 code 行。
    $lines = Get-Content $err -ErrorAction SilentlyContinue |
        Where-Object { $_ -match 'ERROR|错误|失败|EADDRINUSE|Cannot find|Error:' } |
        Select-Object -Last 8
    $detail = ($lines -join "`n").Trim()
}
if ([string]::IsNullOrWhiteSpace($detail)) { $detail = '（err.log 无明确错误行，请查看上方日志文件）' }

$reason = if ($proc.HasExited) { "网关进程已退出（退出码 $($proc.ExitCode)）。" } else { '网关进程仍在运行但 20 秒内未响应 HTTP。' }

Show-ErrorBox @"
$reason

错误摘要：
$detail

完整日志：
  $err
  $log

常见原因：
  • 端口被占用（WSL 端网关在跑 / 另一个 Win 端实例）
  • node_modules 不完整 —— 在项目目录执行 pnpm install
  • 查看上面的错误摘要可确认具体原因
"@
exit 1