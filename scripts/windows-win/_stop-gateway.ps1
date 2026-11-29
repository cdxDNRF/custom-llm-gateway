# 停止 Windows 端网关（node ... src\main.ts 及托管子进程），返回被停的 pid 列表。
$scriptsDir = Split-Path -Parent $PSCommandPath
$projRoot   = Split-Path -Parent (Split-Path -Parent $scriptsDir)
. (Join-Path $scriptsDir '_gateway-lib.ps1')

$cfg = Get-GatewayConfig $projRoot
$stopped = @(Stop-GatewayProcesses $projRoot)
foreach ($pidVal in $stopped) {
    Write-Output ("STOP " + $pidVal)
}
if ($stopped.Count -eq 0) { Write-Output "NONE" }
# webPort 仍被谁占着？
$conn = Get-NetTCPConnection -LocalPort $cfg.Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
if ($conn) {
    $op = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
    Write-Output ("OCCUPY " + $op.ProcessName)
} else {
    Write-Output "FREE"
}
