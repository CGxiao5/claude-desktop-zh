# update_zh_package.ps1 —— 重新安装本地已构建的 claude-zh.msix 并验证启动日志
param(
  [string]$OutMsix = (Join-Path $env:TEMP 'claude-zh.msix')
)
$ErrorActionPreference = 'Stop'
$NAME = 'ClaudeZhDesktop'
if (-not (Test-Path $OutMsix)) { throw "未找到安装包: $OutMsix（请先运行 refresh_zh_package.ps1）" }

Write-Host '[1] 关闭应用...'
Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^claude' } | ForEach-Object { try { Stop-Process -Id $_.Id -Force } catch { } }
Start-Sleep -Seconds 2

Write-Host '[2] 卸载旧包...'
$old = Get-AppxPackage -Name $NAME -ErrorAction SilentlyContinue
if ($old) { Remove-AppxPackage -Package $old.PackageFullName; Start-Sleep -Seconds 1 }

Write-Host '[3] 安装新包...'
Add-AppxPackage -Path $OutMsix
$inst = Get-AppxPackage -Name $NAME -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $inst) { throw '安装失败' }
Write-Host "  $($inst.PackageFullName) [$($inst.Status)]"

Write-Host '[4] 启动验证...'
$logPath = Join-Path $env:LOCALAPPDATA 'Claude-3p\logs\main.log'
$len0 = 0
if (Test-Path $logPath) { $len0 = (Get-Item $logPath).Length }
$aumid = "$($inst.PackageFamilyName)!Claude"
Start-Process explorer.exe -ArgumentList "shell:appsFolder\$aumid"
$verdict = 'TIMEOUT'
$deadline = (Get-Date).AddSeconds(90)
while ((Get-Date) -lt $deadline) {
  Start-Sleep -Seconds 4
  if (-not (Test-Path $logPath)) { continue }
  try {
    $f = [System.IO.File]::Open($logPath, 'Open', 'Read', 'ReadWrite')
    $m = New-Object System.IO.MemoryStream; $f.CopyTo($m); $f.Close()
    $t = [System.Text.Encoding]::UTF8.GetString($m.ToArray())
    $new = $t.Substring([Math]::Min($len0, $t.Length))
  } catch { continue }
  if ($new -match 'Loaded app://localhost') { $verdict = 'PASS'; break }
  if ($new -match 'render process gone|Native crash') {
    $verdict = 'CRASH'
    ($new -split "`n" | Select-String 'gone|crash' | Select-Object -First 3) | ForEach-Object { Write-Host "  $_" }
    break
  }
}
Write-Host "VERDICT: $verdict"
