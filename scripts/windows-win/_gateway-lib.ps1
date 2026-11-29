# ============================================================
# dsh-llm-gateway — Windows 端共享进程/端口控制函数库
# 由 Start-Gateway-Win-Silent.ps1 / _stop-gateway.ps1 / _tray.ps1 共用
# ============================================================

function Get-GatewayConfig([string]$ProjRoot) {
    $homeDir = if ($env:GATEWAY_HOME -and $env:GATEWAY_HOME.Trim().Length -gt 0) {
        $env:GATEWAY_HOME.Trim()
    } else {
        Join-Path $env:USERPROFILE '.dsh-llm-gateway-win'
    }
    $port = 8790
    $cfgPath = Join-Path $homeDir 'config.json'
    if (Test-Path $cfgPath) {
        try {
            $cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($cfg.webPort -is [int] -or $cfg.webPort -is [long]) {
                if ([int]$cfg.webPort -gt 0 -and [int]$cfg.webPort -le 65535) {
                    $port = [int]$cfg.webPort
                }
            }
        } catch {
            # 配置解析失败时回退默认端口 8790
        }
    }
    return [PSCustomObject]@{
        ProjRoot = $ProjRoot
        HomeDir  = $homeDir
        Port     = $port
        LogFile  = Join-Path $homeDir 'gateway.log'
        ErrFile  = Join-Path $homeDir 'gateway.err.log'
    }
}

# 真实尝试 bind（Any + Loopback），覆盖 0.0.0.0 监听与 WSL2 localhost 转发占用的端口
function Test-PortBindable([int]$Port) {
    foreach ($ip in @([System.Net.IPAddress]::Any, [System.Net.IPAddress]::Loopback)) {
        $listener = $null
        try {
            $listener = [System.Net.Sockets.TcpListener]::new($ip, $Port)
            $listener.Start()
        } catch {
            return $false
        } finally {
            if ($null -ne $listener) {
                try { $listener.Stop() } catch {}
            }
        }
    }
    return $true
}

function Get-GatewayNodeProcesses([string]$ProjRoot) {
    $escapedRoot = [Regex]::Escape($ProjRoot)
    return @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue | Where-Object {
        $_.CommandLine -match 'src[\\/]main' -and (
            $_.CommandLine -match 'dsh-llm-gateway' -or $_.CommandLine -match $escapedRoot
        )
    })
}

# 返回当前网关状态：'win' | 'external' | 'stopped'
function Get-GatewayRuntimeState([string]$ProjRoot, [int]$Port = 8790) {
    $winProcs = @(Get-GatewayNodeProcesses $ProjRoot)
    if ($winProcs.Count -gt 0) {
        return [PSCustomObject]@{
            Status    = 'win'
            Pids      = @($winProcs | ForEach-Object { [int]$_.ProcessId })
            OwnerName = 'node'
        }
    }
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($conn) {
        $op = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
        return [PSCustomObject]@{
            Status    = 'external'
            Pids      = @([int]$conn.OwningProcess)
            OwnerName = if ($op) { $op.ProcessName } else { 'unknown' }
        }
    }
    if (-not (Test-PortBindable $Port)) {
        return [PSCustomObject]@{
            Status    = 'external'
            Pids      = @()
            OwnerName = 'wslrelay'
        }
    }
    return [PSCustomObject]@{
        Status    = 'stopped'
        Pids      = @()
        OwnerName = ''
    }
}

# 停止 Windows 端网关主进程及其托管子进程（如 gemini-web2api-go.exe），返回停止的 PID 列表
function Stop-GatewayProcesses([string]$ProjRoot) {
    $stopped = @()
    $winProcs = @(Get-GatewayNodeProcesses $ProjRoot)
    $parentPids = @($winProcs | ForEach-Object { [int]$_.ProcessId })

    # 先清理托管的子进程（如 gemini-web2api-go.exe），避免强杀 node 时子进程残留占端口
    $geminiBinDir = Join-Path $ProjRoot 'data\gemini-web'
    $childProcs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        ($parentPids -contains [int]$_.ParentProcessId) -or (
            $_.Name -eq 'gemini-web2api-go.exe' -and $_.ExecutablePath -and $_.ExecutablePath.StartsWith($geminiBinDir, [System.StringComparison]::OrdinalIgnoreCase)
        )
    })
    foreach ($cp in $childProcs) {
        Stop-Process -Id ([int]$cp.ProcessId) -Force -ErrorAction SilentlyContinue
    }

    foreach ($p in $winProcs) {
        $pidVal = [int]$p.ProcessId
        Stop-Process -Id $pidVal -Force -ErrorAction SilentlyContinue
        $stopped += $pidVal
    }
    return $stopped
}

# 启动 Windows 端网关（隐藏窗口），返回 ChildProcess（不做阻塞轮询，方便托盘或脚本各自等待）
function Start-GatewayNodeProcess($Cfg) {
    if (-not (Test-Path $Cfg.HomeDir)) {
        New-Item -ItemType Directory -Path $Cfg.HomeDir -Force | Out-Null
    }
    Remove-Item $Cfg.ErrFile -ErrorAction SilentlyContinue

    $prevHome = $env:GATEWAY_HOME
    $env:GATEWAY_HOME = $Cfg.HomeDir
    try {
        return Start-Process -WindowStyle Hidden -FilePath 'node.exe' `
            -ArgumentList 'node_modules\tsx\dist\cli.mjs', 'src\main.ts' `
            -WorkingDirectory $Cfg.ProjRoot `
            -RedirectStandardOutput $Cfg.LogFile `
            -RedirectStandardError $Cfg.ErrFile `
            -PassThru
    } finally {
        $env:GATEWAY_HOME = $prevHome
    }
}

# 启动系统托盘图标（单实例互斥锁保护；已存在时不重复拉起 powershell）
function Start-GatewayTray([string]$ScriptsDir) {
    $existing = $null
    try {
        if ([System.Threading.Mutex]::TryOpenExisting('Local\dsh-llm-gateway-tray', [ref]$existing)) {
            $existing.Dispose()
            return
        }
    } catch {
        # TryOpenExisting 失败时直接交由目标脚本内的 Mutex 兜底
    }
    $trayScript = Join-Path $ScriptsDir '_tray.ps1'
    if (-not (Test-Path $trayScript)) { return }
    Start-Process -WindowStyle Hidden -FilePath 'powershell.exe' `
        -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', $trayScript `
        -WorkingDirectory $ScriptsDir | Out-Null
}
