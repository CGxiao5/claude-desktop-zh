# refresh_zh_package.ps1 —— 以最新 Store 包为基线构建/刷新 ClaudeZhDesktop 自签汉化包
# 用法：管理员 PowerShell 运行。全程不修改 Store 原包；每步幂等。
param([switch]$KeepTemp)
$ErrorActionPreference = 'Stop'

$PKG    = Split-Path $PSScriptRoot -Parent
$TOOLS  = $PSScriptRoot
$SRC    = Join-Path $env:TEMP 'claude-zh-pkg-src'
$OUT    = Join-Path $env:TEMP 'claude-zh.msix'
$T      = Join-Path $env:TEMP 'claude-zh-slot'

$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if (-not $nodeCmd) { throw '未找到 Node.js (node)，Store 槽位汉化需要 Node.js。' }
$nodeExe = $nodeCmd.Source

Write-Host '[1/7] 定位最新 Store 包（或本地原版基线）...'
$pbc = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -eq 'AnthropicPBC.Claude' } |
  Sort-Object { [version]$_.Version } -Descending |
  Select-Object -First 1
if (-not $pbc) {
  $pbc = Get-AppxPackage -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -eq 'AnthropicPBC.Claude' } |
    Sort-Object { [version]$_.Version } -Descending |
    Select-Object -First 1
}
$srcDir = $null
if ($pbc -and $pbc.InstallLocation -and (Test-Path $pbc.InstallLocation)) {
  $srcDir = $pbc.InstallLocation
  Write-Host "  $($pbc.Name) $($pbc.Version) -> $srcDir"
} else {
  $baseRoot = Join-Path $env:USERPROFILE '.claude\zh\store-source'
  if (Test-Path $baseRoot) {
    $cand = Get-ChildItem $baseRoot -Directory -ErrorAction SilentlyContinue |
      Where-Object { Test-Path (Join-Path $_.FullName 'app\resources\ion-dist.asar') } |
      Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } -Descending |
      Select-Object -First 1
    if ($cand) {
      $srcDir = $cand.FullName
      Write-Host "  使用本地 Store 基线 $($cand.Name) -> $srcDir"
    }
  }
}
if (-not $srcDir) { throw '未找到官方 Store 版 Claude (AnthropicPBC.Claude) 或本地 store-source 基线' }

Write-Host '[2/7] 本地镜像官方包到临时构建目录（多线程，纯离线）...'
if (Test-Path $SRC) { Remove-Item $SRC -Recurse -Force -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force -Path $SRC | Out-Null
$prevEA = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& robocopy $srcDir $SRC /MIR /MT:16 /NFL /NDL /NJH /NJS /NP /R:2 /W:1 /XD 'microsoft.system.package.metadata' /XF 'AppxBlockMap.xml' 'AppxSignature.p7x' 'CodeIntegrity.cat' '*.slotbak.json' | Out-Null
$rc = $LASTEXITCODE
$ErrorActionPreference = $prevEA
if ($rc -ge 8) { throw "robocopy 镜像官方包失败，退出码 $rc" }

function Invoke-Step([string]$exe, [string[]]$stepArgs, [switch]$Quiet) {
  if ($Quiet) { & $exe @stepArgs | Out-Null }
  else { & $exe @stepArgs }
  if ($LASTEXITCODE -ne 0) { throw "$exe 失败 (退出码 $LASTEXITCODE): $($stepArgs -join ' ')" }
}

Write-Host '[3/7] 提取英文词表并构建中文词表...'
if (Test-Path $T) { Remove-Item $T -Recurse -Force -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force -Path $T | Out-Null
$ionAsar = Join-Path $SRC 'app\resources\ion-dist.asar'
$appAsar = Join-Path $SRC 'app\resources\app.asar'
Invoke-Step $nodeExe @((Join-Path $TOOLS 'asar_tool.js'), 'extract', $ionAsar, 'i18n/en-US.json', (Join-Path $T 'en-US.json')) -Quiet
Invoke-Step $nodeExe @((Join-Path $TOOLS 'asar_tool.js'), 'extract', $ionAsar, 'i18n/dynamic/en-US.json', (Join-Path $T 'dyn-en.json')) -Quiet
Invoke-Step $nodeExe @((Join-Path $TOOLS 'build_zh_dict.js'), (Join-Path $T 'en-US.json'), (Join-Path $T 'dyn-en.json'), (Join-Path $T 'zh-main.json'), (Join-Path $T 'zh-dyn.json'))
Invoke-Step $nodeExe @((Join-Path $TOOLS 'asar_tool.js'), 'extract', $appAsar, 'resources/i18n/zh-Hans.json', (Join-Path $T 'shell-zh-Hans.json')) -Quiet

$claudeExe = Join-Path $SRC 'app\Claude.exe'
Write-Host '[4/7] 槽位注入 ion-dist.asar（词表 + 语言名/日期字面量 + integrity 同步）...'
Invoke-Step $nodeExe @((Join-Path $TOOLS 'make_slot_manifest.js'), $ionAsar, $T)
Invoke-Step $nodeExe @((Join-Path $TOOLS 'asar_slot_inject.js'), 'inject', $ionAsar, (Join-Path $T 'manifest-full.json'), $claudeExe)

Write-Host '[5/7] 槽位注入 app.asar（shell / frame-shell / 技能描述 + integrity 同步）...'
Invoke-Step $nodeExe @((Join-Path $TOOLS 'make_manifest_app.js'), $appAsar, $T)
Invoke-Step $nodeExe @((Join-Path $TOOLS 'asar_slot_inject.js'), 'inject', $appAsar, (Join-Path $T 'manifest-app.json'), $claudeExe)

Write-Host '[6/7] 本地重打包 + 自签 + 安装 ClaudeZhDesktop（不联网下载）...'
& (Join-Path $TOOLS 'create_zh_package.ps1') -SrcDir $SRC -OutMsix $OUT
if ($LASTEXITCODE -ne 0) { throw "create_zh_package.ps1 失败 (退出码 $LASTEXITCODE)" }

Write-Host '[7/7] 清理构建缓存...'
if (-not $KeepTemp) {
  Remove-Item $SRC -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item $OUT -Force -ErrorAction SilentlyContinue
  Remove-Item $T -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host 'REFRESH_DONE'
