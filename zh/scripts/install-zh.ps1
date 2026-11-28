# Claude Desktop 简体中文汉化 - 安装脚本 (Windows)
# 原理（实测验证）：
#   1. 前端词表部署到 ion-dist\i18n\zh-Hans.json（在 app.asar 之外，不受完整性校验约束）
#   2. dynamic\zh-Hans.json 必须存在，否则前端 JSON.parse 失败会丢弃整份词表
#   3. 前端语言白名单（在 bundle JS 中）加入 zh-Hans，否则渲染进程匹配不到中文会主动回写 en-US
#   4. config.json 的 locale 设为 zh-Hans
#   5. shell 层：resources\zh-Hans.json 合入 shell-overlay-zh.json（标题栏/管理配置窗口/菜单对话框）
$ErrorActionPreference = 'Stop'
$script:FailCount = 0
# ---------- 0a-2. 对齐 Python 输出编码（消除中文乱码） ----------
# 现象：内核汉化 / 源码汉化步骤的中文输出显示成「宸叉洿鏂?」之类乱码。
# 原因：内置运行时为 Python 3.15，自 3.15 起默认启用 UTF-8 模式（PEP 686），
#       经管道输出的是 UTF-8 字节；而 PowerShell 捕获外部程序输出时按
#       [Console]::OutputEncoding（中文 Windows 为 GBK/936）解码，两者不一致
#       即成乱码。（未捕获、直连控制台的调用走 WriteConsoleW，故不受影响。）
# 处理：显式把 Python 的 std 流对齐到当前控制台代码页，再供 PowerShell 解码。
try {
  $script:ConsoleCP = [Console]::OutputEncoding.CodePage
  if ($script:ConsoleCP -eq 65001) { $env:PYTHONIOENCODING = 'utf-8' }
  else                             { $env:PYTHONIOENCODING = 'cp' + $script:ConsoleCP }
} catch {
  $env:PYTHONIOENCODING = 'gbk'
}

# ---------- 0a-1. 环境变量大小写去重 ----------
# 实测（2026-10-15）：进程环境同时存在 HTTPS_PROXY 与 https_proxy（仅大小写不同）时，
# .NET Start-Process 构建环境块会抛「已添加项。字典中的关键字:HTTPS_PROXY」，导致
# 带输出重定向的守护进程启动静默失败、stderr 丢失。保留大写、删除小写副本（仅影响
# 本安装进程，不改动用户/注册表环境变量）。
foreach ($v in @('http_proxy','https_proxy','no_proxy','all_proxy','ftp_proxy')) {
  $lower = [Environment]::GetEnvironmentVariable($v, 'Process')
  $upper = [Environment]::GetEnvironmentVariable($v.ToUpperInvariant(), 'Process')
  if ($lower -and $upper) {
    try { Remove-Item ('Env:' + $v) -ErrorAction Stop } catch { }
  }
}

$script:lastT = Get-Date
function Write-Step($msg) {
  $d = (Get-Date) - $script:lastT
  $script:lastT = Get-Date
  Write-Host ("{0,4}s  {1}" -f ([int]$d.TotalSeconds), $msg) -ForegroundColor Cyan
}
function Write-Ok($msg)   { Write-Host ("  [OK] " + $msg) -ForegroundColor Green }
function Write-Warn2($msg){ Write-Host ("  [警告] " + $msg) -ForegroundColor Yellow }
function Write-Bad($msg)  { Write-Host ("  [失败] " + $msg) -ForegroundColor Red; $script:FailCount++ }

# 通用原生程序调用器（takeown/icacls/node/python 统一走这里）。
# 关键：本脚本 $ErrorActionPreference='Stop'，而 PS 5.1 下 `native 2>&1` 会把
# 原生程序的 stderr 包成「终止性 ErrorRecord」——任何一句警告/进度输出都会让
# 调用直接抛错。这里临时把 EAP 降为 Continue 再合并 stderr，完整收集输出与退出码，
# 调用方据 .Code/.Text 判断成败，杜绝「静默吞错」与「stderr 误杀」两类问题。
function Invoke-Native([string]$exe, [string[]]$toolArgs) {
  $prevEA = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $code = 0; $out = @()
  try {
    $out = & $exe @toolArgs 2>&1
    $code = $LASTEXITCODE
  } catch {
    $out = @($_.Exception.Message)
    $code = -1
  } finally {
    $ErrorActionPreference = $prevEA
  }
  $text = (($out | ForEach-Object {
    if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
  }) -join "`n")
  return [pscustomobject]@{ Code = $code; Text = $text }
}

# ---------- 0a. 安装日志 ----------
# 控制台输出在部分环境下会被截断，日志同时落到
# %USERPROFILE%\.claude\zh\install.log，便于排障与回溯。
# 统一路径约定（v2.7）：所有运行时汉化文件（日志/备份/守护进程/payload/基线）
# 一律存放于用户目录 %USERPROFILE%\.claude\zh\，不再散落 %LOCALAPPDATA%。
$zhLogHome = Join-Path $env:USERPROFILE '.claude\zh'
if (-not (Test-Path $zhLogHome)) { New-Item -ItemType Directory -Path $zhLogHome -Force | Out-Null }
try {
  Start-Transcript -Path (Join-Path $zhLogHome 'install.log') -Force -ErrorAction Stop | Out-Null
} catch { }

# ---------- 0. 管理员检查 ----------
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = [Security.Principal.WindowsPrincipal]::new($id).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
if (-not $isAdmin) {
  Write-Host '需要管理员权限（修改 WindowsApps 下的应用资源）。请右键以管理员身份运行 安装.cmd。' -ForegroundColor Red
  Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 2
}

Write-Host ''
Write-Host '============================================' -ForegroundColor Cyan
Write-Host '  Claude Desktop 简体中文汉化 - 安装' -ForegroundColor Cyan
Write-Host '============================================' -ForegroundColor Cyan
Write-Host ''

# ---------- 1. 定位 Claude 安装包（用户真正会启动的那一个） ----------
# 取值优先级：正在运行的进程 > AppX 已安装给某个用户的包 > 当前用户 AppX > 目录扫描。
# 实测坑（本机三包共存，汉化长期表现为「装了但没生效」）：WindowsApps 下可同时有
#   Claude_<ver>_x64__<pub>            只对 SYSTEM Staged，未安装给任何用户，没人启动
#   AnthropicPBC.Claude_<ver>_x64__... 官方实际安装给用户、桌面图标启动的那份
#   ClaudeZhDesktop_<ver>_x64__...     汉化自签包
# 旧实现只按目录名 'Claude_*' 找、并用 Get-AppxPackage -Name Claude（真实包名带发布商
# 前缀，查不到）取版本，结果选中 Staged 包：词表、JS 白名单、integrity 链全打在错误
# 目录上，用户重启后界面照旧英文。提权到 Administrator 账户运行时还会连用户 profile
# 一起取错（见 [7/8] locale）。
Write-Step '[1/8] 检测 Claude Desktop 安装...'
$winApps   = Join-Path $env:ProgramFiles 'WindowsApps'
$pkgNameRe = '(?:^|\.)(?:Claude|ClaudeZhDesktop)$'          # AppX 包名（含发布商前缀）
$dirNameRe = '^(?:Claude|ClaudeZhDesktop|[A-Za-z0-9._-]+\.Claude)_(\d+\.\d+\.\d+\.\d+)_'

function Ver-Of-ClaudeDir($path) {
  $n = Split-Path $path -Leaf
  if ($n -match $dirNameRe) { return [version]$Matches[1] }
  return [version]'0.0'
}
function Test-ClaudeStruct($path) {
  # 结构判定：解包目录需含 ion-dist\i18n\en-US.json；asar 打包需含 ion-dist.asar
  $resD = Join-Path $path 'app\resources'
  if (-not (Test-Path $resD)) { return $false }
  return (Test-Path (Join-Path $resD 'ion-dist\i18n\en-US.json')) -or (Test-Path (Join-Path $resD 'ion-dist.asar'))
}

# rank 越小越可信：正在运行 > 注册为已安装给用户 > 当前用户注册 > 仅存在于磁盘
$rank = @{}
function Add-PkgCand($path, $r) {
  if (-not $path) { return }
  $full = (Resolve-Path $path -ErrorAction SilentlyContinue).Path
  if (-not $full) { $full = $path }
  $full = $full.TrimEnd('\')
  if (-not (Test-Path $full)) { return }
  if (-not $rank.ContainsKey($full) -or $rank[$full] -gt $r) { $rank[$full] = $r }
}

foreach ($p in @(Get-Process -ErrorAction SilentlyContinue |
                 Where-Object { $_.ProcessName -match '^claude' } | ForEach-Object {
                   try { if ($_.Path) { Split-Path (Split-Path $_.Path -Parent) -Parent } } catch { } })) {
  if ($p -and (Split-Path $p -Parent) -ieq $winApps) { Add-PkgCand $p 0 }
}

$apxAll = @()
try {
  $apxAll = @(Get-AppxPackage -AllUsers -ErrorAction Stop | Where-Object { $_.Name -match $pkgNameRe })
} catch {
  Write-Warn2 ('Get-AppxPackage -AllUsers 不可用（需管理员权限），仅用当前用户注册信息')
}
foreach ($x in $apxAll) {
  if (-not $x.InstallLocation) { continue }
  $installedToUser = $false
  foreach ($ui in @($x.PackageUserInformation)) {
    $txt = if ($ui -is [string]) { $ui } else { "$($ui.UserSid) $($ui.Status)" }
    if ($txt -match 'Installed') { $installedToUser = $true; break }
  }
  # Staged-only 的包（只对 SYSTEM 存在）排到最后：它不可能是用户启动的那一个
  if ($installedToUser) { Add-PkgCand $x.InstallLocation 1 } else { Add-PkgCand $x.InstallLocation 3 }
}
try {
  foreach ($x in @(Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $pkgNameRe })) {
    Add-PkgCand $x.InstallLocation 2
  }
} catch { }
foreach ($d in @(Get-ChildItem $winApps -Directory -Force -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -match $dirNameRe })) { Add-PkgCand $d.FullName 4 }

$pkgs = @($rank.Keys | Where-Object { Test-ClaudeStruct $_ } |
          Sort-Object @{ Expression = { $rank[$_] } },
                      @{ Expression = { Ver-Of-ClaudeDir $_ }; Descending = $true })
$allPkgs = @($pkgs | ForEach-Object { Get-Item $_ } | Where-Object { $_ })
$storeSrcRoot = Join-Path $env:USERPROFILE '.claude\zh\store-source'
$localStoreSrc = $null
if (Test-Path $storeSrcRoot) {
  $localStoreSrc = Get-ChildItem $storeSrcRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { Test-ClaudeStruct $_.FullName } |
    Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } -Descending |
    Select-Object -First 1
}
if ($pkgs.Count -eq 0 -and -not $localStoreSrc) { Write-Bad '未在 WindowsApps 下找到可用的 Claude 安装（需含 ion-dist\i18n\en-US.json 或 ion-dist.asar）。'; Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
$storePkg = $apxAll | Where-Object { $_.Name -eq 'AnthropicPBC.Claude' -or $_.SignatureKind -eq 'Store' } |
  Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending | Select-Object -First 1
$pkg = if ($pkgs.Count -gt 0) { Get-Item $pkgs[0] } else { $localStoreSrc }
$version = if ($pkgs.Count -gt 0) { [string](Ver-Of-ClaudeDir $pkg.FullName) } else { [string]$localStoreSrc.Name }
$storeMsixMode = (($null -ne $storePkg) -and (
  $pkg.FullName -ieq $storePkg.InstallLocation -or $pkg.Name -like 'ClaudeZhDesktop_*'
)) -or (($null -ne $localStoreSrc) -and ($pkg.Name -like 'ClaudeZhDesktop_*' -or $pkg.FullName -ieq $localStoreSrc.FullName))
if ($storeMsixMode) {
  if ($storePkg -and $storePkg.InstallLocation -and (Test-Path $storePkg.InstallLocation)) {
    $pkg = Get-Item $storePkg.InstallLocation
    $version = [string]$storePkg.Version
    Write-Ok ("检测到 Microsoft Store 版 Claude $version（将构建并安装自签汉化包 ClaudeZhDesktop，Store 原版保持只读）")
  } elseif ($localStoreSrc) {
    $pkg = $localStoreSrc
    $version = [string]$localStoreSrc.Name
    Write-Ok ("使用本地 Store 基线 $version（将构建并安装自签汉化包 ClaudeZhDesktop）")
  }
} else {
  switch ($rank[$pkgs[0]]) {
    0 { Write-Ok ("以正在运行的 Claude 进程为准: " + $pkg.Name) }
    1 { Write-Ok ("以 AppX 已安装给用户的版本为准: " + $pkg.Name) }
    2 { Write-Ok ("以当前用户 AppX 注册版本为准: " + $pkg.Name) }
    3 { Write-Warn2 ("目标包未安装给任何用户（仅 Staged）: " + $pkg.Name + " —— 汉化可能不会在启动后生效") }
    default { Write-Warn2 ("未能从进程或 AppX 注册确认，退化为目录版本 " + $version + "：" + $pkg.Name) }
  }
}
# 提示存在多版本共存（未激活版本不处理）
$stale = @($allPkgs | Where-Object { $_.FullName -ne $pkg.FullName })
foreach ($s in $stale) { Write-Warn2 ("共存但未选中的包目录（跳过）: " + $s.Name) }
$res  = Join-Path $pkg.FullName 'app\resources'
# 结构模式判定：asar 打包（5.x/6.x 前端打进 ion-dist.asar）优先，否则解包目录
$asarPath = Join-Path $res 'ion-dist.asar'
if (Test-Path $asarPath) {
  $asarMode = $true
  $i18n = Join-Path $res 'ion-dist.asar.unpacked\i18n'
  $v1   = $null   # asar 内 JS 由 asar_patch_wl.js 经 unpacked 覆盖，不走目录查找
  if (-not $storeMsixMode) {
    Write-Ok ("检测到 Claude $version（asar 打包结构，词表将部署到 ion-dist.asar.unpacked）")
  }
} else {
  $asarMode = $false
  $i18n = Join-Path $res 'ion-dist\i18n'
  $v1   = Join-Path $res 'ion-dist\assets\v1'
  Write-Ok ("检测到 Claude $version（解包目录结构）")
}
Write-Host ("        " + $pkg.FullName)

# AUMID（用于生成"Claude 中文版"启动器）：按已选定的安装目录反查包族名——真实包名
# 带发布商前缀（AnthropicPBC.Claude），用 Get-AppxPackage -Name Claude 查不到；
# 退化为包目录名推导（Claude_<ver>_<arch>__<pub> -> Claude_<pub>）。
# 应用 ID 优先 Get-StartApps 实测，默认 Claude。全程运行时探测，无硬编码。
$appFamily = $null
foreach ($x in $apxAll) {
  if (-not $x.InstallLocation) { continue }
  $loc = (Resolve-Path $x.InstallLocation -ErrorAction SilentlyContinue).Path
  if ($loc -and $loc -ieq $pkg.FullName) { $appFamily = $x.PackageFamilyName; break }
}
if (-not $appFamily) {
  try {
    $one = Get-AppxPackage -ErrorAction Stop | Where-Object {
      $_.InstallLocation -and (Resolve-Path $_.InstallLocation -ErrorAction SilentlyContinue).Path -ieq $pkg.FullName
    } | Select-Object -First 1
    if ($one) { $appFamily = $one.PackageFamilyName }
  } catch { }
}
if (-not $appFamily -and $pkg.Name -match '^([^_]+)_.*__([^_]+)$') { $appFamily = ($Matches[1] + '_' + $Matches[2]) }
$appId = 'Claude'
try {
  $sa = Get-StartApps -ErrorAction Stop | Where-Object { $_.AppID -like ($appFamily + '!*') } | Select-Object -First 1
  if ($sa) { $appId = ($sa.AppID -split '!')[-1] }
} catch { }
$aumid = "$(if ($appFamily) { $appFamily } else { '' })!$appId"

# ---------- 1a. 写入预检（仅非 Store 模式需要写入 WindowsApps） ----------
if (-not $storeMsixMode) {
  Write-Step '[1a] 写入预检（检测系统目录可写性）...'
  $pfProbeFile = Join-Path $env:ProgramFiles ('.zh-precheck-' + [guid]::NewGuid().ToString('N') + '.tmp')
  $pfOk = $true
  try { [IO.File]::WriteAllText($pfProbeFile, 'x'); Remove-Item $pfProbeFile -Force -ErrorAction SilentlyContinue } catch { $pfOk = $false }
  if ($pfOk) {
    Write-Ok 'Program Files 可写'
  } else {
    Write-Bad '无法在 Program Files 目录创建文件，可能被安全软件防篡改/受控文件夹访问拦截。'
    Write-Host '  请将安装程序与目标目录加入安全软件白名单，或临时关闭文件防篡改后重试。' -ForegroundColor Yellow
    Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
  }
}

# ---------- 1b. 自动退出正在运行的 Claude ----------
# 实测：Claude 运行时会占用并自修复其资源文件，补丁/还原会被静默覆盖，
# 因此必须在改文件前完全退出 Claude（含后台进程）。
$claudeProcs = @(Get-Process -ErrorAction SilentlyContinue |
  Where-Object { $_.ProcessName -match '^claude' })
if ($claudeProcs.Count -gt 0) {
  Write-Step '[1b] 退出正在运行的 Claude（避免文件被占用或自修复）...'
  # 多轮强制退出直至清零：启动中途会有子进程陆续孵化，一次性 Stop 后
  # 仍可能残留并锁定目标文件（2026-10-15 实测：残留进程导致 asar integrity
  # 补丁/还原 PermissionError）。
  $stoppedTotal = 0
  foreach ($round in 1..5) {
    $alive = @(Get-Process -ErrorAction SilentlyContinue |
      Where-Object { $_.ProcessName -match '^claude' })
    if ($alive.Count -eq 0) { break }
    foreach ($p in $alive) {
      try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; $stoppedTotal++ } catch { }
    }
    Start-Sleep -Seconds 2
  }
  Write-Ok ('已退出 ' + $stoppedTotal + ' 个 Claude 进程（已确认全部关闭）')
}

# ---------- 2. 兼容检测：白名单与语言名映射所在文件 ----------
$nodeExe = (Get-Command node -ErrorAction SilentlyContinue).Source
$alreadyPatched = $false
$wlFile = $null
$nmFile = $null
$tabsFile = $null
$tabs2File = $null
$tabsPatched = $false
$tabs2Patched = $false
$latin = [Text.Encoding]::GetEncoding(28591)  # Latin1：字节级无损读写

if (-not $storeMsixMode) {
  Write-Step '[2/8] 检测前端资源结构...'
  $wlOld  = '"en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID"'
  $wlNew  = '"en-US","zh-Hans","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID"'
  $nmOld  = '{"en-US":{name:"English (United States)",localName:"English (United States)"},'
  # 注意：JS 补丁按字节(Latin1)写回，中文字面量必须写作 JS 的 \uXXXX 转义（ASCII 安全）
  $nmNew  = '{"en-US":{name:"English (United States)",localName:"English (United States)"},"zh-Hans":{name:"Chinese (Simplified)",localName:"\u7B80\u4F53\u4E2D\u6587"},'

  function Find-TextInJs($dir, $needle) {
    foreach ($f in (Get-ChildItem $dir -Filter '*.js' -ErrorAction SilentlyContinue)) {
      $s = $latin.GetString([IO.File]::ReadAllBytes($f.FullName))
      if ($s.Contains($needle)) { return $f.FullName }
    }
    return $null
  }

  # asar 模式：白名单/语言名/标题栏都在 ion-dist.asar 内，由 asar_patch_wl.js 经
  # asar.unpacked 覆盖补丁（不改 asar 本体、不触碰 integrity 链、首次渲染即中文）。
  $asarTool = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_patch_wl.js'

  if ($asarMode) {
    if (-not $nodeExe) { Write-Bad 'asar 模式需要 Node.js（未找到 node），无法补丁前端 JS。'; Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
    if (-not (Test-Path $asarTool)) { Write-Bad ("未找到 asar 补丁工具: " + $asarTool); Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
    $chkText = (Invoke-Native $nodeExe @($asarTool, $asarPath, 'check')).Text
    if ($chkText -match 'HITS:(\d+)') {
      $hitN = [int]$Matches[1]
      Write-Ok ("asar 内白名单/语言名命中 " + $hitN + " 个 JS 文件")
    } else {
      Write-Bad 'asar 内未找到前端语言白名单，当前 Claude 版本结构不兼容，已中止（未修改任何文件）。'
      Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
    }
    $upDir = $asarPath -replace '\.asar$', '.asar.unpacked'
    if (Test-Path (Join-Path $upDir 'i18n')) {
      if (Test-Path (Join-Path $upDir '.patch-log.json')) { $alreadyPatched = $true }
    }
  } else {
    $wlFile = Find-TextInJs $v1 $wlNew
    if ($wlFile) { $alreadyPatched = $true }
    else {
      $wlFile = Find-TextInJs $v1 $wlOld
      if (-not $wlFile) { Write-Bad '未找到前端语言白名单，当前 Claude 版本结构不兼容，已中止（未修改任何文件）。'; Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
      $cnt = ([regex]::Matches($latin.GetString([IO.File]::ReadAllBytes($wlFile)), [regex]::Escape($wlOld))).Count
      if ($cnt -ne 2) { Write-Bad ("白名单文本命中 " + $cnt + " 次（预期 2 次），为避免写坏已中止。"); Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
      Write-Ok ("白名单文件: " + (Split-Path $wlFile -Leaf) + " (2 处)")
    }
    $nmFile = Find-TextInJs $v1 $nmOld
    if (-not $nmFile -and -not (Find-TextInJs $v1 '"zh-Hans":{name:"Chinese (Simplified)"')) {
      Write-Warn2 '未找到语言名映射文本，设置页语言列表可能不显示中文条目（不影响汉化生效）。'
    } elseif ($nmFile) {
      Write-Ok ("语言名映射文件: " + (Split-Path $nmFile -Leaf))
    }

    $tabsOld1 = 'chat:{mode:"chat",icon:"Chats",label:"Chat"}'
    $tabsNew1 = 'chat:{mode:"chat",icon:"Chats",label:"\u804A\u5929"}'
    $tabsOld2 = 'cowork:{mode:"cowork",icon:"Tasks",label:"Cowork"},code:{mode:"code",icon:"Code",label:"Code"}'
    $tabsNew2 = 'cowork:{mode:"cowork",icon:"Tasks",label:"\u534F\u4F5C"},code:{mode:"code",icon:"Code",label:"\u4EE3\u7801"}'
    $tabsFile = Find-TextInJs $v1 $tabsOld2
    if (-not $tabsFile) {
      if (Find-TextInJs $v1 'label:"\u534F\u4F5C"') { $tabsPatched = $true }
    }
    $t2aOld = '{key:"chat",label:"Chat"}'
    $t2aNew = '{key:"chat",label:"\u804A\u5929"}'
    $t2bOld = '{key:"task",label:"Cowork"}'
    $t2bNew = '{key:"task",label:"\u534F\u4F5C"}'
    $t2cOld = '{key:"code",label:"Code"}'
    $t2cNew = '{key:"code",label:"\u4EE3\u7801"}'
    $tabs2File = Find-TextInJs $v1 $t2bOld
    if (-not $tabs2File) {
      if (Find-TextInJs $v1 $t2bNew) { $tabs2Patched = $true }
    }
    if ($tabsFile) { Write-Ok ("标题栏标签文件(1): " + (Split-Path $tabsFile -Leaf)) }
    if ($tabs2File) { Write-Ok ("标题栏标签文件(2): " + (Split-Path $tabs2File -Leaf)) }
    if (-not $tabsFile -and -not $tabsPatched -and -not $tabs2File -and -not $tabs2Patched) {
      Write-Warn2 '未找到标题栏标签文本，顶部 Cowork/Code 标签将保持英文（不影响其他汉化）。'
    }
  }
}

# ---------- 3. 备份 ----------
if (-not $storeMsixMode) {
  Write-Step '[3/8] 备份原始文件...'
  $bakRoot = Join-Path $env:USERPROFILE '.claude\zh\backup'
  $bak = Join-Path $bakRoot $version
  New-Item -ItemType Directory -Force -Path $bak | Out-Null
  New-Item -ItemType Directory -Force -Path (Join-Path $bak 'acl') | Out-Null
  $toBackup = @()
  if (-not $alreadyPatched -and $wlFile) { $toBackup += $wlFile }
  if ($nmFile) { $toBackup += $nmFile }
  if ($tabsFile -and -not $tabsPatched) { $toBackup += $tabsFile }
  if ($tabs2File -and -not $tabs2Patched) { $toBackup += $tabs2File }
  foreach ($f in $toBackup) {
    $dst = Join-Path $bak (Split-Path $f -Leaf)
    if (-not (Test-Path $dst)) { Copy-Item $f $dst -Force }
    $aclFile = Join-Path (Join-Path $bak 'acl') ((Split-Path $f -Leaf) + '.acl')
    if (-not (Test-Path $aclFile)) {
      Push-Location (Split-Path $f -Parent)
      icacls (Split-Path $f -Leaf) /save $aclFile 2>$null | Out-Null
      Pop-Location
    }
  }
  Write-Ok ("备份目录: " + $bak)
} else {
  Write-Step '[3/8] Store 自签模式无需备份原版系统包（原版保持只读未改）'
}

# ---------- 3b. 词条仓库（唯一真相源）与词表重建 ----------
# v2.5：词条不再散落在多个硬编码表里，统一存于 resources/translations/zh-store.json。
# 安装时：登记仓库路径 -> 首次迁移历史词条 -> 由仓库重建词表产物。
# 这样任何一次成功翻译都会落盘，重装/重启后可原样复现，无需重新翻译。
Write-Step '[3b] 词条仓库准备与词表重建...'
$resDir0 = Join-Path (Split-Path $PSScriptRoot -Parent) 'resources'
$zhStore = Join-Path $PSScriptRoot 'zhstore.py'
$seedScript = Join-Path $PSScriptRoot 'seed-store.py'
$buildScript = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools') 'build_additions.py'
# 解释器：优先汉化包内置的精简运行时，其次系统 Python。
# 注意：[3b] 位于 [7a-2]「部署内置运行时」之前，此时 .claude\zh\python 尚未落地，
# 因此直接用包内源 zh\python\python.exe（与部署后的副本同源同版本）。
# 这样即使系统没装 Python，词条仓库迁移与词表重建也能照常执行。
$pkgPy = Join-Path (Split-Path $PSScriptRoot -Parent) 'python\python.exe'
$py2 = $null
if (Test-Path $pkgPy) { $py2 = $pkgPy }
else { $py2 = (Get-Command python -ErrorAction SilentlyContinue).Source }
if ($py2 -and (Test-Path $zhStore)) {
  $prevEA = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    # 登记项目仓库路径：使运行时副本（守护进程/内核脚本）也写回项目仓库，
    # 词条资产不会因卸载或运行时目录清理而丢失。
    & $py2 $zhStore '--register' 2>&1 | Out-Null
    $storeFile = Join-Path $resDir0 'translations\zh-store.json'
    if (-not (Test-Path $storeFile) -and (Test-Path $seedScript)) {
      & $py2 $seedScript 2>&1 | Out-Null
      if (Test-Path $storeFile) {
        Write-Ok ('已迁移历史词条到统一仓库: ' + $storeFile)
      } else {
        Write-Warn2 '词条仓库迁移未产出文件，沿用现有词表'
      }
    } elseif (Test-Path $storeFile) {
      Write-Ok ('词条仓库已存在: ' + $storeFile)
    }
    # 由仓库重建词表产物（仓库 -> resources/*.json），若产物已最新则跳过以提速
    if (Test-Path $buildScript) {
      $storeMt = if (Test-Path $storeFile) { (Get-Item $storeFile).LastWriteTimeUtc } else { [datetime]::MinValue }
      $outFiles = @('custom-keys-zh.json', 'shell-overlay-zh.json', 'dynamic-overlay-zh.json') | ForEach-Object { Join-Path $resDir0 $_ }
      $upToDate = ($outFiles | Where-Object { (Test-Path $_) -and (Get-Item $_).LastWriteTimeUtc -ge $storeMt }).Count -eq $outFiles.Count
      if ($upToDate) {
        Write-Ok '词表产物已是最新（跳过重建）'
      } else {
        $baRes = Invoke-Native $py2 @($buildScript, '--res', $res)
        if ($baRes.Code -eq 0) {
          Write-Ok '已由词条仓库重建词表产物'
        } else {
          Write-Warn2 ("词条仓库重建词表产物失败（沿用现有词表）: " + (($baRes.Text -split "`n" | Select-Object -Last 2) -join ' '))
        }
      }
    }
  } catch {
    Write-Warn2 ('词条仓库步骤异常（沿用现有词表）: ' + $_.Exception.Message)
  }
  $ErrorActionPreference = $prevEA
  $global:LASTEXITCODE = 0
} else {
  Write-Warn2 '未找到可用的 Python 解释器或 zhstore.py，沿用现有词表'
}

# ---------- 4. 构建/部署（Store MSIX 自签分支 vs 非 Store 原地补丁分支） ----------
$zhPkgInstalled = $null
if ($storeMsixMode) {
  Write-Step '[4/8] Store 版自动切换为「槽位注入 + 重打包自签 (ClaudeZhDesktop)」...'
  # 停掉旧版 repack 守护服务，避免其修改 ClaudeZhDesktop / WindowsApps 破坏签名
  $oldSvc = Get-Service -Name 'Claude_zh' -ErrorAction SilentlyContinue
  if ($oldSvc) {
    if ($oldSvc.Status -ne 'Stopped') {
      try { Stop-Service -Name 'Claude_zh' -Force -ErrorAction SilentlyContinue } catch { }
    }
    try { Set-Service -Name 'Claude_zh' -StartupType Disabled -ErrorAction SilentlyContinue } catch { }
    Write-Ok '已停止并禁用旧版 Claude_zh 服务（自签包模式不需要修改 WindowsApps 文件）'
  }
  if (-not $nodeExe) {
    Write-Bad 'Store 版槽位汉化需要 Node.js（未找到 node），请安装 Node.js 后重试。'
    Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
  }
  $refreshScript = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\refresh_zh_package.ps1'
  if (-not (Test-Path $refreshScript)) {
    Write-Bad ("未找到 Store 重打包工具: " + $refreshScript)
    Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
  }
  $oldEapR = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $global:LASTEXITCODE = 0
  try {
    & $refreshScript
    $rRc = $LASTEXITCODE
  } catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    $rRc = 1
  }
  $ErrorActionPreference = $oldEapR
  if ($rRc -ne 0) {
    Write-Bad ("Store 自签汉化包构建/安装失败（退出码 $rRc），请检查上方输出。")
    Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
  }
  $zhPkgInstalled = Get-AppxPackage -Name 'ClaudeZhDesktop' -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $zhPkgInstalled) {
    Write-Bad 'ClaudeZhDesktop 未成功安装，已中止。'
    Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
  }
  Write-Ok ("已安装自签汉化包: " + $zhPkgInstalled.PackageFullName)

  # 写入 locale = id-ID（槽位模式：id-ID 承载中文词表；含 3P 共享目录与 ClaudeZhDesktop 虚拟化目录）
  Write-Step '[7/8] 写入槽位 locale = id-ID...'
  $utf8NoBom = New-Object Text.UTF8Encoding($false)
  $slotCfgTargets = @(
    (Join-Path $env:LOCALAPPDATA 'Claude-3p\config.json'),
    (Join-Path $env:LOCALAPPDATA ("Packages\$($zhPkgInstalled.PackageFamilyName)\LocalCache\Local\Claude\config.json")),
    (Join-Path $env:LOCALAPPDATA ("Packages\$($zhPkgInstalled.PackageFamilyName)\LocalCache\Roaming\Claude\config.json"))
  )
  foreach ($cfg in $slotCfgTargets) {
    $dir = Split-Path $cfg -Parent
    if (Test-Path $cfg) {
      $txt = [IO.File]::ReadAllText($cfg, [Text.Encoding]::UTF8)
      if ($txt -match '"locale"\s*:') {
        $txt2 = $txt -replace '("locale"\s*:\s*")[^"]*(")', '${1}id-ID${2}'
      } elseif ($txt.TrimStart().StartsWith('{')) {
        $txt2 = $txt -replace '\{', '{"locale":"id-ID",', 1
      } else { continue }
      [IO.File]::WriteAllText($cfg, $txt2, $utf8NoBom)
      Write-Ok ("locale = id-ID  ->  " + $cfg)
    } else {
      $pkgRoot = Join-Path $env:LOCALAPPDATA ("Packages\$($zhPkgInstalled.PackageFamilyName)")
      if ((Test-Path $dir) -or ($cfg.StartsWith($pkgRoot) -and (Test-Path $pkgRoot))) {
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [IO.File]::WriteAllText($cfg, '{"locale":"id-ID"}', $utf8NoBom)
        Write-Ok ("预建 config.json（locale=id-ID）  ->  " + $cfg)
      }
    }
  }
} else {
Write-Step '[4/8] 构建 zh-Hans 词表（ldk-tokyo 词库 + 官方词条 + 手工补充）...'
$resDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'resources'
$ldkPath  = Join-Path $resDir 'frontend-zh-CN.json'
$ldkDyn   = Join-Path $resDir 'dynamic-zh-CN.json'
$overlay  = Join-Path $resDir 'custom-overlay-zh.json'
foreach ($req in @($ldkPath, $ldkDyn, $overlay)) {
  if (-not (Test-Path $req)) { Write-Bad ("缺少词库文件: " + $req); Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
}

$pairRx = [regex]'"([^"\\]+)"\s*:\s*("(?:[^"\\]|\\.)*")'
function ConvertFrom-JsonPairs($text) {
  $h = @{}
  foreach ($m in $pairRx.Matches($text)) {
    if (-not $h.ContainsKey($m.Groups[1].Value)) { $h[$m.Groups[1].Value] = $m.Groups[2].Value }
  }
  return $h
}

# asar 模式：en-US.json 在 asar 内（unpacked 目录只有我们部署的 zh-Hans.json），
# 先提取到临时位置再读取，保证词表构建的 key 集合与前端 en-US.json 完全一致。
$enUsReadPath = Join-Path $i18n 'en-US.json'
$dynEnUsReadPath = Join-Path $i18n 'dynamic\en-US.json'
if ($asarMode) {
  $tmpDir = Join-Path $env:TEMP 'claude-zh-asar-extract'
  New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
  $asarExtractTool = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_tool.js'
  $null = Invoke-Native $nodeExe @($asarExtractTool, 'extract', $asarPath, 'i18n/en-US.json', (Join-Path $tmpDir 'en-US.json'))
  $enUsReadPath = Join-Path $tmpDir 'en-US.json'
  $null = Invoke-Native $nodeExe @($asarExtractTool, 'extract', $asarPath, 'i18n/dynamic/en-US.json', (Join-Path $tmpDir 'dynamic-en-US.json'))
  $dynEnUsReadPath = Join-Path $tmpDir 'dynamic-en-US.json'
  if (-not (Test-Path $enUsReadPath)) { Write-Bad 'asar 内未提取到 i18n/en-US.json，无法构建词表。'; Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
}
$enText   = [IO.File]::ReadAllText($enUsReadPath, [Text.Encoding]::UTF8)
$ldkMap   = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($ldkPath, [Text.Encoding]::UTF8))
$ovMap    = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($overlay, [Text.Encoding]::UTF8))

# 手工 key 级增补（截图逐项核对产出），优先于 ldk 词库
$customKeysPath = Join-Path $resDir 'custom-keys-zh.json'
$ckCount = 0
if (Test-Path $customKeysPath) {
  $ckMap = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($customKeysPath, [Text.Encoding]::UTF8))
  foreach ($k in $ckMap.Keys) { $ldkMap[$k] = $ckMap[$k]; $ckCount++ }
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.Append('{')
$first = $true; $keyHit = 0; $valHit = 0; $total = 0
foreach ($m in $pairRx.Matches($enText)) {
  $k = $m.Groups[1].Value; $rawV = $m.Groups[2].Value; $total++
  $outV = $null
  if ($ldkMap.ContainsKey($k)) { $outV = $ldkMap[$k]; $keyHit++ }
  else {
    $inner = $rawV.Substring(1, $rawV.Length - 2)
    if (($inner.IndexOf('\') -lt 0) -and $ovMap.ContainsKey($inner)) { $outV = $ovMap[$inner]; $valHit++ }
  }
  if ($null -eq $outV) { $outV = $rawV }
  if (-not $first) { [void]$sb.Append(',') }
  $first = $false
  [void]$sb.Append('"').Append($k).Append('":').Append($outV)
}
[void]$sb.Append('}')
$zhDict = $sb.ToString()

# dynamic 词表（缺失会导致前端丢弃整份词表）
# ldk 词库打底 + 仓库 overlay 优先叠加：词条仓库是唯一真相源，
# 人工修订必须压过 ldk 旧译文（此前直接用 ldk，27 条人工修订被覆盖、3 条假照常部署）。
$dynEnText = [IO.File]::ReadAllText($dynEnUsReadPath, [Text.Encoding]::UTF8)
$dynMap = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($ldkDyn, [Text.Encoding]::UTF8))
$dynOvPath = Join-Path $resDir 'dynamic-overlay-zh.json'
if (Test-Path $dynOvPath) {
  $dynOvMap = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($dynOvPath, [Text.Encoding]::UTF8))
  foreach ($k in $dynOvMap.Keys) { $dynMap[$k] = $dynOvMap[$k] }
  Write-Ok ("dynamic overlay 叠加 " + $dynOvMap.Count + " 条（仓库优先）")
}
$sb2 = New-Object System.Text.StringBuilder
[void]$sb2.Append('{')
$first = $true
foreach ($m in $pairRx.Matches($dynEnText)) {
  $k = $m.Groups[1].Value; $rawV = $m.Groups[2].Value
  $outV = $rawV
  if ($dynMap.ContainsKey($k)) { $outV = $dynMap[$k] }
  if (-not $first) { [void]$sb2.Append(',') }
  $first = $false
  [void]$sb2.Append('"').Append($k).Append('":').Append($outV)
}
[void]$sb2.Append('}')
$dynDict = $sb2.ToString()
Write-Ok ("词表合并完成: 共 " + $total + " 条，key 命中 " + $keyHit + " 条（含手工增补 " + $ckCount + " 条），补充 " + $valHit + " 条")

# ---------- 4b. 停掉守护进程（防止安装期间自愈竞态） ----------
# 守护进程 skills-watch 会按"旧基线"把被改动的词表/JS 自愈回 payload 副本。
# 若它在安装期间运行，会把 [5/8] 刚部署的新词表覆盖回旧内容，随后 [7e] 又把
# 旧内容固化为新基线（此 bug 曾在重装时实发：新词条全部丢失）。
# 因此安装全程必须停掉守护进程，待 [7e] 基线写好后再由 [7g] 启动。
function Stop-SkillsWatch {
  $wps = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^pythonw?\.exe$' -and $_.CommandLine -match 'skills-watch\.py' })
  foreach ($wp in $wps) {
    try { Stop-Process -Id $wp.ProcessId -Force -ErrorAction Stop } catch { }
  }
  return $wps.Count
}
$stopped = Stop-SkillsWatch
if ($stopped -gt 0) { Write-Ok "已停止守护进程（$stopped 个），安装完成后再启动" }

# ---------- 5. 部署词表 ----------
Write-Step '[5/8] 部署词表文件...'
# WindowsApps 归 TrustedInstaller 所有，默认 ACL 拒绝管理员写入：
#  - 目录需 (OI)(CI) 继承授权，新建文件才继承写权限
#  - 已存在的目标文件需单独取得所有权（幂等重装时可覆盖）
#
# 实测坑（2026-11-16，[5/8] New-Item「访问被拒绝」的根因）：
# 旧写法 `try { takeown/icacls ... 2>&1 | Out-Null } catch {}` 在本脚本
# $ErrorActionPreference='Stop'（见文件头）下，原生程序的任何 stderr 都会被 2>&1
# 包成「终止性 ErrorRecord」并被 catch 静默吞掉——授权实际没生效却毫无提示，
# 直到后面 New-Item 才暴露拒绝访问。（脚本对 Python 调用已在 [3b] 用
# 临时降级 EAP 规避同一问题，但授权处漏了。）
# 现改为：统一走文件头的 Invoke-Native（临时降 EAP 再合并 stderr，检查退出码、
# 打印真实错误）；并用与系统语言无关的 SID *S-1-5-32-544 代替 'Administrators'
# 组名（避免本地化/改名导致的「账户名与 SID 无映射」静默失败）。
function Grant-Write($path) {
  if (-not (Test-Path $path)) { return }
  $isDir = Test-Path $path -PathType Container
  # /a 把所有权交给 Administrators 组（文件/目录均适用）
  $t = Invoke-Native 'takeown.exe' @('/f', $path, '/a')
  if ($t.Code -ne 0) { Write-Warn2 ("takeown 失败(退出码 $($t.Code)): $path`n$($t.Text)") }
  # 目录带 (OI)(CI) 继承标志；文件不能带继承标志，否则 icacls 静默失败
  $perm = if ($isDir) { '*S-1-5-32-544:(OI)(CI)F' } else { '*S-1-5-32-544:F' }
  $g = Invoke-Native 'icacls.exe' @($path, '/grant', $perm)
  if ($g.Code -ne 0) { Write-Warn2 ("icacls 授权失败(退出码 $($g.Code)): $path`n$($g.Text)") }
}
# 探测目录是否真的可写（授权后以实际建文件验证，而非只看 ACL）
# 失败时把异常类型与消息记录到 $script:ProbeErr，供最终失败时打印取证信息
# （AccessDenied=DENY ACE/CFA/完整性拦截；IOException=被运行中的进程锁定；
#   Test-Path 失败=无权枚举目录）。
function Test-DirWritable($dir) {
  $script:ProbeErr = $null
  if (-not (Test-Path $dir -PathType Container)) { $script:ProbeErr = ('Test-Path 失败: 目录不可见（不存在或无权枚举）: ' + $dir); return $false }
  $probe = Join-Path $dir ('.zh-write-probe-' + [guid]::NewGuid().ToString('N'))
  try {
    [IO.File]::WriteAllText($probe, 'x')
    Remove-Item $probe -Force -ErrorAction SilentlyContinue
    return $true
  } catch {
    # 沿异常链找到最内层的“有意义”错误码：优先 Win32Exception.NativeErrorCode，
    # 其次 UnauthorizedAccessException/IOException 的 HResult（而非外层包装码）。
    # 0x80070005=E_ACCESSDENIED(权限/筛选驱动拦截)  0x80070020=ERROR_SHARING_VIOLATION(被进程占用)
    $codeHex = ''; $msg = $_.Exception.Message; $etype = $_.Exception.GetType().Name
    $cur = $_.Exception
    while ($cur) {
      if ($cur -is [ComponentModel.Win32Exception]) {
        $codeHex = ('0x{0:X8}' -f $cur.NativeErrorCode); $etype = 'Win32Exception'; $msg = $cur.Message; break
      }
      if ($cur -is [IO.IOException] -or $cur.GetType().Name -match 'UnauthorizedAccess|IOException|Win32Exception') {
        $codeHex = ('0x{0:X8}' -f $cur.HResult); $etype = $cur.GetType().Name; $msg = $cur.Message
      }
      $cur = $cur.InnerException
    }
    if (-not $codeHex) { $codeHex = ('0x{0:X8}' -f $_.Exception.HResult) }
    $script:ProbeErr = ($etype + ' [HRESULT ' + $codeHex + ']: ' + $msg)
    return $false
  }
}
# 确保包目录可写：先定向授权关键目录（快），探测失败再整包递归取所有权+授权，
# 仍失败则尝试下调完整性级别（少数加固系统给 WindowsApps 打了 System 标签，
# 即便 ACL 给了 F，高完整性进程也写不进），最后仍失败才报错并给出手动命令。
function Ensure-PkgWritable($pkgDir, $resDir) {
  $appDir = Split-Path $resDir -Parent
  foreach ($d in @($pkgDir, $appDir, $resDir)) { if (Test-Path $d) { Grant-Write $d } }
  if (Test-DirWritable $resDir) { return $true }
  Write-Warn2 '定向授权后仍不可写，正在对整个包目录递归取得所有权并授权（可能需要数十秒）...'
  $t = Invoke-Native 'takeown.exe' @('/f', $pkgDir, '/r', '/a', '/d', 'y')
  if ($t.Code -ne 0) { Write-Warn2 ("递归 takeown 退出码 $($t.Code): $($t.Text)") }
  $g = Invoke-Native 'icacls.exe' @($pkgDir, '/grant', '*S-1-5-32-544:(OI)(CI)F', '/t', '/c', '/q')
  if ($g.Code -ne 0) { Write-Warn2 ("递归 icacls 退出码 $($g.Code): $($g.Text)") }
  if (Test-DirWritable $resDir) { return $true }
  # 补救：若 ACL 链上存在显式 DENY 项（早期失败尝试或第三方工具可能加过），
  # DENY 永远压过 ALLOW，takeown/icacls 即便全部退出码 0 也照样写不进——
  # 先摘掉 Administrators/Everyone 的 DENY，再把权限同时授给 SYSTEM 与当前用户
  # SID（组级 ACE 被拒时，用户级 ACE 仍可能生效）。
  Write-Warn2 '检测到授权全部成功但仍被拒绝，尝试清除 DENY 项并追加用户级授权...'
  $meSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  $null = Invoke-Native 'icacls.exe' @($pkgDir, '/remove:d', '*S-1-5-32-544', '/t', '/c', '/q')
  $null = Invoke-Native 'icacls.exe' @($pkgDir, '/remove:d', '*S-1-1-0', '/t', '/c', '/q')
  $null = Invoke-Native 'icacls.exe' @($pkgDir, '/grant', '*S-1-5-18:(OI)(CI)F', '/t', '/c', '/q')
  $null = Invoke-Native 'icacls.exe' @($pkgDir, '/grant', ($meSid + ':(OI)(CI)F'), '/t', '/c', '/q')
  if (Test-DirWritable $resDir) { return $true }
  Write-Warn2 '清除 DENY 后仍不可写，尝试下调包目录完整性级别...'
  $null = Invoke-Native 'icacls.exe' @($pkgDir, '/setintegritylevel', '(OI)(CI)M', '/t', '/c', '/q')
  if (Test-DirWritable $resDir) { return $true }
  return $false
}
# 逐级创建目录并授权：WindowsApps 是只读 ACL，无法直接在其下建深层子目录。
# 做法：找到第一个不存在的层级，从$pathRoot开始逐层 New-Item + Grant-Write，
# 保证每一次 New-Item 的父目录当次已有继承写权限。
function Ensure-Dir($path, $stopAt) {
  if (Test-Path $path) { return }
  $parts = @(); $p = $path
  while ($p -and $p -ne $stopAt -and -not (Test-Path $p)) { $parts = ,$p + $parts; $p = Split-Path $p -Parent }
  foreach ($d in $parts) {
    Grant-Write (Split-Path $d -Parent) | Out-Null
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force -ErrorAction Stop | Out-Null }
    Grant-Write $d | Out-Null
  }
}
# 写任何东西之前，先确保包目录可写（定向授权→探测→必要时整包递归授权）。
# 失败时打印真实原因与手动修复命令，而不是等到 New-Item 才报「访问被拒绝」。
if (-not (Ensure-PkgWritable $pkg.FullName $res)) {
  Write-Bad ("无法取得包目录写权限: " + $res)
  Write-Host ('  [取证] 写入探测异常: ' + $script:ProbeErr) -ForegroundColor Yellow
  Write-Host '  提示：若目标目录被安全软件主动防御或受控文件夹访问拦截，请将安装目录加入安全软件白名单后重试。' -ForegroundColor Yellow
  Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
}
# asar 模式：unpacked 目录可能尚未创建，逐级建目录并授权
if ($asarMode) {
  # 顺序铁律：每一步 New-Item 之前，父目录当次必须已拿到继承写权限；
  # 对不存在的路径 takeown/icacls 必然失败，故用 Ensure-Dir 逐级创建。
  $upRoot = $asarPath -replace '\.asar$', '.asar.unpacked'
  Ensure-Dir $upRoot $res
  Ensure-Dir $i18n $res
  Ensure-Dir (Join-Path $i18n 'dynamic') $res
  Grant-Write $i18n
  Grant-Write (Join-Path $i18n 'dynamic')
}
Grant-Write $i18n
Grant-Write (Join-Path $i18n 'dynamic')
foreach ($f in @((Join-Path $i18n 'zh-Hans.json'), (Join-Path $i18n 'dynamic\zh-Hans.json'))) {
  if (Test-Path $f) { Grant-Write $f }
}
$utf8NoBom = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText((Join-Path $i18n 'zh-Hans.json'), $zhDict, $utf8NoBom)
[IO.File]::WriteAllText((Join-Path $i18n 'dynamic\zh-Hans.json'), $dynDict, $utf8NoBom)
if ($asarMode) {
  Write-Ok 'ion-dist.asar.unpacked\i18n\zh-Hans.json'
  Write-Ok 'ion-dist.asar.unpacked\i18n\dynamic\zh-Hans.json'
} else {
  Write-Ok 'ion-dist\i18n\zh-Hans.json'
  Write-Ok 'ion-dist\i18n\dynamic\zh-Hans.json'
}

# shell 层增补：resources\zh-Hans.json（官方 613 条 + 我们的 overlay，overlay 优先）
# shell 层负责：标题栏标签（Cowork/Code）、配置第三方推理窗口、菜单与权限对话框
# asar 模式：shell 层在 app.asar 内的 resources/i18n/zh-Hans.json，经 app.asar.unpacked 覆盖
$shellOvPath = Join-Path $resDir 'shell-overlay-zh.json'
$appAsarPath = Join-Path $res 'app.asar'
if ($asarMode) {
  # shell 层（app.asar 内 resources/i18n/zh-Hans.json，官方词表 + 我们的 overlay）
  # 必须 repack 物理写入归档：应用自实现协议按 header 直读，unpacked 覆盖无效。
  # 顺序保证：本步在 [7f]（等长技能补丁）之前 → 7f 记录的绝对偏移即 repack 后布局，
  # 其幂等还原/卸载还原自洽；卸载侧先 7f 还原、再 repack 还原（字节级最终态）。
  $shellOvPath = Join-Path $resDir 'shell-overlay-zh.json'
  $appAsarPath = Join-Path $res 'app.asar'
  $repackTool0 = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_repack.js'
  $appExePath = Join-Path (Split-Path $res -Parent) 'claude.exe'
  $staging = Join-Path $env:TEMP 'claude-zh-shell-staging'
  if ((Test-Path $appAsarPath) -and (Test-Path $shellOvPath) -and $nodeExe -and (Test-Path $repackTool0)) {
    $asarExtractTool = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_tool.js'
    $shellBaseTmp = Join-Path $env:TEMP 'claude-zh-asar-extract\shell-zh-Hans.json'
    New-Item -ItemType Directory -Force -Path (Split-Path $shellBaseTmp -Parent) | Out-Null
    $null = Invoke-Native $nodeExe @($asarExtractTool, 'extract', $appAsarPath, 'resources/i18n/zh-Hans.json', $shellBaseTmp)
    if (Test-Path $shellBaseTmp) {
      $shellBakFile = Join-Path $bak 'shell-zh-Hans.json'
      if (-not (Test-Path $shellBakFile)) { Copy-Item $shellBaseTmp $shellBakFile -Force }
      $shellBase = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($shellBaseTmp, [Text.Encoding]::UTF8))
      $shellOv   = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($shellOvPath, [Text.Encoding]::UTF8))
      foreach ($k in $shellOv.Keys) { $shellBase[$k] = $shellOv[$k] }
      $sbS = New-Object System.Text.StringBuilder
      [void]$sbS.Append('{')
      $firstS = $true
      foreach ($k in $shellBase.Keys) {
        if (-not $firstS) { [void]$sbS.Append(',') }
        $firstS = $false
        [void]$sbS.Append('"').Append($k).Append('":').Append($shellBase[$k])
      }
      [void]$sbS.Append('}')
      # staging 布局与 asar 内路径一致：resources/i18n/zh-Hans.json
      $stageFile = Join-Path $staging 'resources\i18n\zh-Hans.json'
      New-Item -ItemType Directory -Force -Path (Split-Path $stageFile -Parent) | Out-Null
      [IO.File]::WriteAllText($stageFile, $sbS.ToString(), $utf8NoBom)
      Grant-Write $appAsarPath
      if (Test-Path $appExePath) { Grant-Write $appExePath }
      $rpAText = (Invoke-Native $nodeExe @($repackTool0, 'repack', $appAsarPath, $appExePath, $staging)).Text
      if ($rpAText -match 'REPACK_DONE|REPACK_SKIP') {
        Write-Ok ("app.asar shell 词表已 repack 进归档（overlay " + $shellOv.Count + " 条，integrity 链已同步）")
      } else {
        Write-Warn2 ('app.asar shell repack 失败（不影响主界面汉化）: ' + $rpAText)
      }
      Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
    } else {
      Write-Warn2 'app.asar 内未提取到 resources/i18n/zh-Hans.json，跳过 shell 层增补'
    }
  } else {
    Write-Warn2 '缺少 app.asar / shell-overlay / node / repack 工具，跳过 shell 层增补'
  }
  # 清理历史遗留：旧 unpacked 覆盖方案写入的无效文件（若存在）
  $legacyShell = Join-Path (Join-Path ($appAsarPath -replace '\.asar$', '.asar.unpacked') 'resources\i18n') 'zh-Hans.json'
  if (Test-Path $legacyShell) {
    Grant-Write $legacyShell
    Remove-Item $legacyShell -Force -ErrorAction SilentlyContinue
    Remove-Item (Split-Path $legacyShell -Parent) -Recurse -Force -ErrorAction SilentlyContinue
    Write-Ok '已清理旧 unpacked shell 覆盖残留'
  }
} else {
  $shellZhPath = Join-Path $res 'zh-Hans.json'
  if ((Test-Path $shellZhPath) -and (Test-Path $shellOvPath)) {
    $shellBakFile = Join-Path $bak 'shell-zh-Hans.json'
    if (-not (Test-Path $shellBakFile)) {
      Copy-Item $shellZhPath $shellBakFile -Force
      $shellAcl = Join-Path (Join-Path $bak 'acl') 'shell-zh-Hans.json.acl'
      if (-not (Test-Path $shellAcl)) {
        Push-Location $res
        icacls 'zh-Hans.json' /save $shellAcl 2>$null | Out-Null
        Pop-Location
      }
    }
    Grant-Write $shellZhPath
    $shellBase = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($shellZhPath, [Text.Encoding]::UTF8))
    $shellOv   = ConvertFrom-JsonPairs ([IO.File]::ReadAllText($shellOvPath, [Text.Encoding]::UTF8))
    foreach ($k in $shellOv.Keys) { $shellBase[$k] = $shellOv[$k] }
    $sbS = New-Object System.Text.StringBuilder
    [void]$sbS.Append('{')
    $firstS = $true
    foreach ($k in $shellBase.Keys) {
      if (-not $firstS) { [void]$sbS.Append(',') }
      $firstS = $false
      [void]$sbS.Append('"').Append($k).Append('":').Append($shellBase[$k])
    }
    [void]$sbS.Append('}')
    [IO.File]::WriteAllText($shellZhPath, $sbS.ToString(), $utf8NoBom)
    Write-Ok ("resources\zh-Hans.json 增补 " + $shellOv.Count + " 条（shell 层）")
  } else {
    Write-Warn2 '未找到 shell 词表或 shell-overlay-zh.json，跳过 shell 层增补'
  }
}

# ---------- 6. 补丁白名单与语言名映射 ----------
Write-Step '[6/8] 补丁前端语言白名单...'
function Patch-JsFile($path, $find, $replace) {
  # 修改 TrustedInstaller 文件：先取所有权再授权（统一走 Grant-Write，避免 EAP=Stop 吞错）
  Grant-Write $path
  $s = $latin.GetString([IO.File]::ReadAllBytes($path))
  if (-not $s.Contains($find)) { return $false }
  $s2 = $s.Replace($find, $replace)
  [IO.File]::WriteAllBytes($path, $latin.GetBytes($s2))
  return $true
}

if ($asarMode) {
  # asar 模式三步（实测：Claude 自实现 app:// 协议按 header offset/size 直读归档，
  # **不识别 unpacked 标记**，所以补丁必须物理写入归档）：
  #   apply ：从 asar 读原文、打白名单/语言名/标题栏补丁，产物暂存 unpacked 目录
  #   repack：把补丁 JS 与两份词表追加写入 asar 数据区、更新 header 条目与 integrity、
  #           同步 exe 的 header sha256 记录；旧数据区原样保留，还原=恢复备份 header+截断
  #   清理  ：删除暂存 unpacked 目录（对本版本应用无意义，留着反而干扰排障）
  if (-not $alreadyPatched) {
    $apText = (Invoke-Native $nodeExe @($asarTool, $asarPath, 'apply')).Text
    if ($apText -notmatch 'PATCH_DONE') {
      Write-Bad ('asar 白名单补丁失败: ' + $apText)
      Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
    }
  } else {
    Write-Ok 'asar 白名单补丁已在 unpacked（幂等）'
  }
  $repackTool = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_repack.js'
  $exePathMark = Join-Path (Split-Path $res -Parent) 'claude.exe'
  if (-not (Test-Path $repackTool)) { Write-Bad ("缺少 asar_repack.js: " + $repackTool); Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
  Grant-Write $asarPath
  if (Test-Path $exePathMark) { Grant-Write $exePathMark }
  $upSrc = $asarPath -replace '\.asar$', '.asar.unpacked'
  $rpText = (Invoke-Native $nodeExe @($repackTool, 'repack', $asarPath, $exePathMark, $upSrc)).Text
  if ($rpText -match 'REPACK_DONE|REPACK_SKIP') {
    Write-Ok '补丁与词表已物理写入 asar 归档（integrity 链已同步）'
  } else {
    Write-Bad ('asar 归档 repack 失败: ' + $rpText)
    Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
  }
  # 暂存产物存入 payload（供守护进程在归档被回滚/替换后重建 repack 输入），再清理暂存
  $zhHomeP = Join-Path $env:USERPROFILE '.claude\zh'
  $payDir = Join-Path $zhHomeP 'payload'
  New-Item -ItemType Directory -Force -Path $payDir | Out-Null
  New-Item -ItemType Directory -Force -Path (Join-Path $payDir 'js') | Out-Null
  foreach ($pair in @(@('i18n\zh-Hans.json', 'fe-zh-Hans.json'), @('i18n\dynamic\zh-Hans.json', 'fe-dynamic-zh-Hans.json'))) {
    $sf = Join-Path $upSrc $pair[0]
    if (Test-Path $sf) { Copy-Item $sf (Join-Path $payDir $pair[1]) -Force }
  }
  $plog = Get-Content (Join-Path $upSrc '.patch-log.json') -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
  if ($plog) {
    foreach ($rel in ($plog | ConvertFrom-Json)) {
      $jf = Join-Path $upSrc ($rel -replace '/', '\')
      if (Test-Path $jf) { Copy-Item $jf (Join-Path $payDir ('js\' + (Split-Path $jf -Leaf))) -Force }
    }
  }
  if (Test-Path $upSrc) { Remove-Item $upSrc -Recurse -Force -ErrorAction SilentlyContinue }
} else {
  if (-not $alreadyPatched) {
    if (-not (Patch-JsFile $wlFile $wlOld $wlNew)) { Write-Bad '白名单补丁写入失败。'; Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1 }
    Write-Ok '白名单已加入 zh-Hans（2 处）'
  } else {
    Write-Ok '白名单已包含 zh-Hans，跳过（幂等）'
  }
  if ($nmFile) {
    if (Patch-JsFile $nmFile $nmOld $nmNew) { Write-Ok '语言名映射已加入 zh-Hans' }
  }
  if ($tabsFile -and -not $tabsPatched) {
    $null = Patch-JsFile $tabsFile $tabsOld1 $tabsNew1
    if (Patch-JsFile $tabsFile $tabsOld2 $tabsNew2) { Write-Ok '标题栏标签已汉化（KA 对象）' }
  }
  if ($tabs2File -and -not $tabs2Patched) {
    $null = Patch-JsFile $tabs2File $t2aOld $t2aNew
    $null = Patch-JsFile $tabs2File $t2bOld $t2bNew
    if (Patch-JsFile $tabs2File $t2cOld $t2cNew) { Write-Ok '标题栏标签已汉化（标签条数组）' }
  }
}

# ---------- 7. 设置 locale ----------
Write-Step '[7/8] 写入 locale 配置...'
# 5.x MSIX 自带文件系统虚拟化：只要 Packages\...\LocalCache\{Roaming,Local}\Claude*
# 目录存在，应用数据（含 config.json）就重定向到那里（main.log 实测证据）。
# 因此候选路径必须覆盖：LOCALAPPDATA、APPDATA、Packages\LocalCache\{Local,Roaming}。
$cfgCandidates = @()
# 候选根必须覆盖「所有真正会启动 Claude 的用户」：以 Administrator 身份提权安装时
# $env:LOCALAPPDATA 只指向 Administrator 的 profile，实际使用者（其它用户）的
# config.json 不会被写到，补丁打对了界面对用户仍是英文（实测坑）。
$cfgRoots = New-Object System.Collections.Generic.List[string]
foreach ($root in @($env:LOCALAPPDATA, $env:APPDATA)) {
  if ($root -and (Test-Path $root) -and -not $cfgRoots.Contains($root)) { [void]$cfgRoots.Add($root) }
}
$usersRoot = Split-Path $env:USERPROFILE -Parent
foreach ($up in @(Get-ChildItem $usersRoot -Directory -Force -ErrorAction SilentlyContinue)) {
  foreach ($sub in @('AppData\Local', 'AppData\Roaming')) {
    $r = Join-Path $up.FullName $sub
    if ((Test-Path $r) -and -not $cfgRoots.Contains($r)) { [void]$cfgRoots.Add($r) }
  }
}
foreach ($root in $cfgRoots) {
  $cfgCandidates += @(Get-ChildItem $root -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'Claude*' } |
    ForEach-Object { Join-Path $_.FullName 'config.json' })
}
foreach ($pk in @($cfgRoots | ForEach-Object {
           Get-ChildItem (Join-Path $_ 'Packages') -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue })) {
  foreach ($sub in @('Local', 'Roaming')) {
    $cfgCandidates += @(Get-ChildItem (Join-Path $pk.FullName "LocalCache\$sub") -Directory -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -like 'Claude*' } |
      ForEach-Object { Join-Path $_.FullName 'config.json' })
  }
}
$cfgCandidates = $cfgCandidates | Where-Object { $_ }
$existing = @($cfgCandidates | Where-Object { Test-Path $_ })
$cfgHit = 0
foreach ($cfg in $existing) {
  $txt = [IO.File]::ReadAllText($cfg, [Text.Encoding]::UTF8)
  if ($txt -match '"locale"\s*:') {
    $bakCfg = Join-Path $bak ('config-' + (Split-Path (Split-Path $cfg -Parent) -Leaf) + '.json')
    if (-not (Test-Path $bakCfg)) { Copy-Item $cfg $bakCfg -Force }
    $txt2 = $txt -replace '("locale"\s*:\s*")[^"]*(")', '${1}zh-Hans${2}'
    [IO.File]::WriteAllText($cfg, $txt2, $utf8NoBom)
    Write-Ok ("locale = zh-Hans  ->  " + $cfg)
    $cfgHit++
  } elseif ($txt.TrimStart().StartsWith('{')) {
    # 合法 JSON 但缺 locale 字段：插入 locale
    $txt2 = $txt -replace '\{', '{"locale":"zh-Hans",', 1
    [IO.File]::WriteAllText($cfg, $txt2, $utf8NoBom)
    Write-Ok ("locale 字段已插入  ->  " + $cfg)
    $cfgHit++
  }
}
if ($cfgHit -eq 0) {
  # 无 config.json：在「已存在的数据目录」里预建最小配置，
  # 保证 Claude 首次启动直接读到 zh-Hans（否则首启默认 en-US，要重启才中文）。
  $seeded = 0
  foreach ($cfg in $cfgCandidates) {
    $dir = Split-Path $cfg -Parent
    if (Test-Path $dir) {
      [IO.File]::WriteAllText($cfg, '{"locale":"zh-Hans"}', $utf8NoBom)
      Write-Ok ("预建 config.json（locale=zh-Hans）  ->  " + $cfg)
      $seeded++
    }
  }
  if ($seeded -eq 0) { Write-Warn2 '未找到任何 Claude 数据目录，将在首次启动后由服务自愈写入 locale。' }
}
} # end if (-not $storeMsixMode)

# ---------- 7a-2. 部署内置 Python 运行时（离线，随汉化包携带） ----------
# 守护服务需要 Python + pywin32。v4.1 之前服务绑定的是"系统里碰巧装着的" Python：
# 用户一旦卸载 / 升级 / 更换发行版，服务就会静默失效（SCM 报 1053），而界面看起来
# 一切正常，极难排查。因此改为汉化包自带一份精简运行时（约 15 MB），从包内复制到
# %USERPROFILE%\.claude\zh\python\，路径相对解析、不写死盘符、全程不联网。
Write-Step '[7a-2] 部署内置 Python 运行时...'
if (-not $zhHome) { $zhHome = Join-Path $env:USERPROFILE '.claude\zh' }
$pyRuntimeSrc = Join-Path (Split-Path $PSScriptRoot -Parent) 'python'
$pyRuntimeDst = Join-Path $zhHome 'python'
$embeddedPy   = Join-Path $pyRuntimeDst 'python.exe'
if (Test-Path (Join-Path $pyRuntimeSrc 'python.exe')) {
  try {
    $needCopy = $true
    $rtSrcPath = Join-Path $pyRuntimeSrc 'RUNTIME.json'
    $rtDstPath = Join-Path $pyRuntimeDst 'RUNTIME.json'
    if ((Test-Path $embeddedPy) -and (Test-Path $rtSrcPath) -and (Test-Path $rtDstPath)) {
      $rtSrc = (Get-Content $rtSrcPath -Raw -Encoding UTF8 | ConvertFrom-Json)
      $rtDst = (Get-Content $rtDstPath -Raw -Encoding UTF8 | ConvertFrom-Json)
      if ($rtSrc.tag -eq $rtDst.tag -and $rtSrc.build_time -eq $rtDst.build_time) {
        $needCopy = $false                       # 版本一致：不重复拷贝 15 MB
      }
    }
    if ($needCopy) {
      if (-not (Test-Path $pyRuntimeDst)) { New-Item -ItemType Directory -Path $pyRuntimeDst -Force | Out-Null }
      Copy-Item (Join-Path $pyRuntimeSrc '*') $pyRuntimeDst -Recurse -Force
      Write-Ok ('内置 Python 运行时已部署: ' + $pyRuntimeDst)
    } else {
      Write-Ok ('内置 Python 运行时已是最新: ' + $embeddedPy)
    }
  } catch {
    Write-Bad ('内置 Python 运行时部署失败: ' + $_.Exception.Message)
  }
} else {
  Write-Bad ('汉化包缺少内置 Python 运行时: ' + $pyRuntimeSrc)
  Write-Warn2 '守护服务将不可用（汉化本体不受影响）。本程序不会联网下载 Python，请使用完整汉化包重装。'
}

# 统一解释器选择：内置运行时优先；内置缺失时才（带明确警告）临时使用系统 Python，
# 保证"用的是哪个解释器"始终可见，不会静默变化。
$pyExePath = $null
if (Test-Path $embeddedPy) {
  $pyExePath = $embeddedPy
} else {
  $pcmd = Get-Command python -ErrorAction SilentlyContinue
  if ($pcmd) {
    $pyExePath = $pcmd.Source
    Write-Warn2 ('未找到内置 Python 运行时，本次临时使用系统 Python: ' + $pyExePath)
  }
}

# ---------- 7b. 内置技能描述汉化（Store 自签模式同样执行 skills-plugin 汉化，但不部署常驻服务） ----------
$skillScript = Join-Path $PSScriptRoot 'translate-skills.py'
$watchScript = Join-Path $PSScriptRoot 'skills-watch.py'
$svcScript   = Join-Path $PSScriptRoot 'zh_service.py'
$zhPyModule  = Join-Path $PSScriptRoot 'zhpy.py'
$pyExe       = $pyExePath
if ($storeMsixMode) {
  Write-Step '[7b] 汉化内置技能描述（Store 自签模式：跳过常驻守护部署）...'
  if (-not $zhHome) { $zhHome = Join-Path $env:USERPROFILE '.claude\zh' }
  if (-not (Test-Path $zhHome)) { New-Item -ItemType Directory -Path $zhHome -Force | Out-Null }
  if ($zhStore -and (Test-Path $zhStore)) { Copy-Item $zhStore (Join-Path $zhHome 'zhstore.py') -Force }
  if ($zhPyModule -and (Test-Path $zhPyModule)) { Copy-Item $zhPyModule (Join-Path $zhHome 'zhpy.py') -Force }
  # 迁移并清理历史遗留的同目录 .zh-bak（避免 Claude 告警 unexpected entry，且不再把 SKILL.md 覆回英文）
  $skillsBase = Join-Path $env:LOCALAPPDATA 'Claude-3p\local-agent-mode-sessions\skills-plugin'
  $extBakRoot = Join-Path $zhHome 'backup\skills-plugin'
  if (Test-Path $skillsBase) {
    $cleanedBak = 0
    foreach ($bakF in @(Get-ChildItem $skillsBase -Recurse -Filter '*.zh-bak' -ErrorAction SilentlyContinue)) {
      try {
        $rel = $bakF.FullName.Substring($skillsBase.Length).TrimStart('\') -replace '\.zh-bak$', '.bak'
        $extBak = Join-Path $extBakRoot $rel
        if (-not (Test-Path $extBak)) {
          $extParent = Split-Path $extBak -Parent
          if (-not (Test-Path $extParent)) { New-Item -ItemType Directory -Path $extParent -Force | Out-Null }
          Copy-Item $bakF.FullName $extBak -Force
        }
        Remove-Item $bakF.FullName -Force -ErrorAction SilentlyContinue
        $cleanedBak++
      } catch { }
    }
    if ($cleanedBak -gt 0) { Write-Ok ("已迁移并清理历史技能备份残留 " + $cleanedBak + " 处") }
  }
  if ((Test-Path $skillScript) -and $pyExe) {
    $oldEapS = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $so = & $pyExe $skillScript 2>&1
      $so | Where-Object { $_ } | ForEach-Object { Write-Host ('  ' + $_) }
      $global:LASTEXITCODE = 0
    } catch {
      Write-Warn2 ('技能描述汉化执行失败: ' + $_.Exception.Message)
    } finally {
      $ErrorActionPreference = $oldEapS
    }
  }
  $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
  Remove-Item (Join-Path $startupDir 'claude-zh-heal.cmd') -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $startupDir 'claude-zh-skills-watch.cmd') -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $zhHome 'start-claude-zh.cmd') -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $zhHome 'skills-watch.py') -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $zhHome 'zh_service.py') -Force -ErrorAction SilentlyContinue
  Write-Ok 'Store 自签模式无需常驻守护进程'
} else {
Write-Step '[7b] 技能描述汉化与守护进程部署...'
if (Test-Path $skillScript) {
  $pyExe = $pyExePath
  if ($pyExe) {
    # 技能汉化与守护进程部署属增强项：整段降级 ErrorAction 并做异常隔离，
    # 任何失败都不得中断后续的词表基线写入与最终校验。
    $oldEapW = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      & $pyExe $skillScript
      $global:LASTEXITCODE = 0
    } catch {
      Write-Warn2 ('技能描述汉化执行失败: ' + $_.Exception.Message)
    }
    try {
      $zhHome = Join-Path $env:USERPROFILE '.claude\zh'
      if (-not (Test-Path $zhHome)) { New-Item -ItemType Directory -Path $zhHome -Force | Out-Null }
      Copy-Item $skillScript (Join-Path $zhHome 'translate_skills_mod.py') -Force
      # 词条仓库模块必须随行：内核/技能脚本运行时需 import 它才能回写译文
      if (Test-Path $zhStore) { Copy-Item $zhStore (Join-Path $zhHome 'zhstore.py') -Force }
      if (Test-Path $seedScript) { Copy-Item $seedScript (Join-Path $zhHome 'seed-store.py') -Force }
      # 运行时定位模块：服务与守护脚本均通过它相对定位内置 Python
      if (Test-Path $zhPyModule) { Copy-Item $zhPyModule (Join-Path $zhHome 'zhpy.py') -Force }
      if (Test-Path $watchScript) {
        Copy-Item $watchScript (Join-Path $zhHome 'skills-watch.py') -Force
        # asar 模式自愈工具：守护进程从 .claude\zh\tools 调用 asar_patch_wl.js
        $zhTools = Join-Path $zhHome 'tools'
        if (-not (Test-Path $zhTools)) { New-Item -ItemType Directory -Path $zhTools -Force | Out-Null }
        foreach ($t in @('asar_tool.js', 'asar_patch_wl.js', 'asar_repack.js')) {
          $tsrc = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools') $t
          if (Test-Path $tsrc) { Copy-Item $tsrc (Join-Path $zhTools $t) -Force }
        }
        $pyw = Join-Path (Split-Path $pyExe) 'pythonw.exe'
        if (-not (Test-Path $pyw)) { $pyw = $pyExe }
        # ---- v4.0：常驻职责移交 Windows 服务 Claude_zh ----
        # 服务宿主脚本随模块一起部署到 .claude\zh；真正的注册与启动在 [7g]
        # （内核补丁、自愈基线全部就绪之后），与服务自身的 boot 自检不冲突。
        if (Test-Path $svcScript) {
          Copy-Item $svcScript (Join-Path $zhHome 'zh_service.py') -Force
        }
        # 清理 v3.0「非驻留自愈三件套」残留（升级路径）：登录自检自启项、
        # 中文版启动器、桌面快捷方式——服务模式下它们已无意义，留着只会让
        # 用户困惑（且旧启动器绕过了服务）。
        $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
        Remove-Item (Join-Path $startupDir 'claude-zh-heal.cmd') -Force -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $startupDir 'claude-zh-skills-watch.cmd') -Force -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $zhHome 'start-claude-zh.cmd') -Force -ErrorAction SilentlyContinue
        Remove-Item (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude 中文版.lnk') -Force -ErrorAction SilentlyContinue
        Write-Ok '常驻模块已部署（skills-watch + 服务宿主 zh_service.py）'
      }
    } catch {
      Write-Warn2 ('守护进程部署失败（不影响本次汉化）: ' + $_.Exception.Message)
    } finally {
      $ErrorActionPreference = $oldEapW
    }
  } else {
    Write-Warn2 '未找到 python，跳过技能描述汉化（可手动运行 scripts\translate-skills.py）'
  }
}
} # end if (-not $storeMsixMode) for 7b

# ---------- 7c/7d. Claude Code 内核命令描述汉化（字符串表 + 源码字面量） ----------
# 内核 claude.exe 是 100MB+ 的 Bun 二进制，字符串表补丁与源码「等长原地替换」都要
# 全文件读写。历史上为省时改为「部署模块 + 由守护进程开机自检打补丁 + 直启兜底」，
# 但 2026-10-15 实测：直启的补丁实例与 [7g] 守护进程的 boot 自检并发运行同一
# 模块，后启动者以空日志快照读到前者已补丁的二进制（全部 miss、ok=0），
# save_log({}) 把还原日志覆盖为空 —— 卸载从此无法还原内核。两个模块已加跨进程
# 文件锁，且此处改为**同步执行**（NVMe 实测两模块合计约 10 秒），彻底消除竞态；
# 同步完成后 [7g] 才启动守护进程，其 boot 自检是唯一后续运行者。
Write-Step '[7c/7d] 内核汉化（字符串表 + 源码字面量，同步执行）...'
$kernelMods = [ordered]@{
  'translate-kernel.py'        = 'translate_kernel_mod.py'
  'translate-kernel-source.py' = 'translate_kernel_source_mod.py'
}
if (-not $zhHome) { $zhHome = Join-Path $env:USERPROFILE '.claude\zh' }
if (-not (Test-Path $zhHome)) { New-Item -ItemType Directory -Path $zhHome -Force | Out-Null }
$oldEapK = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
  $deployed = @()
  foreach ($k in $kernelMods.Keys) {
    $src = Join-Path $PSScriptRoot $k
    if (Test-Path $src) {
      Copy-Item $src (Join-Path $zhHome $kernelMods[$k]) -Force
      $deployed += $src
    }
  }
  # 快照跳过：若最新的 claude.exe 尺寸/修改时间与词条仓库均未变化且两份还原日志在位，跳过重复 740MB 扫描
  $kStampPath = Join-Path $zhHome 'backup\kernel-done.json'
  $kLatest = $null
  $kCodeRoot = Join-Path $env:LOCALAPPDATA 'Claude-3p\claude-code'
  if (Test-Path $kCodeRoot) {
    $kLatest = Get-ChildItem $kCodeRoot -Recurse -Filter 'claude.exe' -File -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
  }
  $storeFileK = Join-Path (Split-Path $PSScriptRoot -Parent) 'resources\translations\zh-store.json'
  $storeMtUtc = if (Test-Path $storeFileK) { (Get-Item $storeFileK).LastWriteTimeUtc.ToString('o') } else { '' }
  $kLogsOk = (Test-Path (Join-Path $zhHome 'backup\kernel-patch-log.json')) -and (Test-Path (Join-Path $zhHome 'backup\kernel-source-patch-log.json'))
  $skipKernel = $false
  if ($kLatest -and $kLogsOk -and (Test-Path $kStampPath)) {
    try {
      $ks = Get-Content $kStampPath -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($ks.path -eq $kLatest.FullName -and [long]$ks.len -eq $kLatest.Length -and
          $ks.mtimeUtc -eq $kLatest.LastWriteTimeUtc.ToString('o') -and $ks.storeMtimeUtc -eq $storeMtUtc) {
        $skipKernel = $true
      }
    } catch { }
  }
  if ($skipKernel) {
    Write-Ok '内核补丁已是最新（跳过重复扫描）'
  } elseif ($deployed.Count -gt 0) {
    foreach ($s in $deployed) {
      # 同步执行（模块内部有跨进程文件锁，与守护进程并发安全）
      $ko = & $pyExe $s 2>&1
      $ko | Where-Object { $_ } | ForEach-Object { Write-Host ('      ' + $_) }
    }
    if ($kLatest -and (Test-Path $kLatest.FullName)) {
      $kAfter = Get-Item $kLatest.FullName
      $stampDir = Split-Path $kStampPath -Parent
      if (-not (Test-Path $stampDir)) { New-Item -ItemType Directory -Path $stampDir -Force | Out-Null }
      $stampJson = @{
        path = $kAfter.FullName
        len = $kAfter.Length
        mtimeUtc = $kAfter.LastWriteTimeUtc.ToString('o')
        storeMtimeUtc = $storeMtUtc
      } | ConvertTo-Json
      [IO.File]::WriteAllText($kStampPath, $stampJson, $utf8NoBom)
    }
  } else {
    Write-Warn2 '未找到内核汉化模块，跳过（斜杠菜单部分描述将保持英文）'
  }
} catch {
  Write-Warn2 ('内核汉化失败（不影响本次汉化）: ' + $_.Exception.Message)
} finally {
  $ErrorActionPreference = $oldEapK
}

# ---------- 7f. app.asar 内嵌技能描述汉化（等长源码字面量替换） ----------
# Store 自签模式已在打包前通过 asar_slot_inject 完成注入，不可再改 claude.exe 以免破坏签名。
if (-not $storeMsixMode) {
  Write-Step '[7f] app.asar 技能描述汉化...'
  $asarScript = Join-Path $PSScriptRoot 'translate-asar-source.py'
  if (Test-Path $asarScript) {
    $oldEapA = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      Copy-Item $asarScript (Join-Path $zhHome 'translate_asar_source_mod.py') -Force
      Grant-Write (Join-Path $res 'app.asar')
      Grant-Write (Join-Path (Split-Path $res -Parent) 'claude.exe')
      $ao = & $pyExe $asarScript 2>&1
      $ao | ForEach-Object { Write-Host '  ' $_ }
      if ($LASTEXITCODE -eq 0) {
        Write-Ok 'app.asar 技能描述补丁完成'
      } else {
        Write-Warn2 ('app.asar 技能描述补丁失败（退出码 ' + $LASTEXITCODE +
                     '，技能 tooltip 保持英文）: ' + (($ao | Select-Object -Last 4) -join ' | '))
      }
      $global:LASTEXITCODE = 0
    } catch {
      Write-Warn2 ('app.asar 技能描述补丁失败（不影响其他汉化）: ' + $_.Exception.Message)
    } finally {
      $ErrorActionPreference = $oldEapA
    }
  } else {
    Write-Warn2 '未找到 translate-asar-source.py，跳过（技能 tooltip 部分将保持英文）'
  }
}

# ---------- 7e. 写入自愈基线快照 ----------
Write-Step '[7e] 写入安装上下文...'
$wsScript = Join-Path $PSScriptRoot 'write-state.py'
if (-not $zhHome) { $zhHome = Join-Path $env:USERPROFILE '.claude\zh' }
if (-not (Test-Path $zhHome)) { New-Item -ItemType Directory -Path $zhHome -Force | Out-Null }
$ctxPkgPath = if ($storeMsixMode -and $zhPkgInstalled) { $zhPkgInstalled.InstallLocation } else { $pkg.FullName }
$ctxResPath = if ($storeMsixMode) { Join-Path $ctxPkgPath 'app\resources' } else { $res }
$ctx = @{
  mode    = $(if ($storeMsixMode) { 'store-msix' } else { 'in-place' })
  pkgPath = $ctxPkgPath
  sourcePkgPath = $pkg.FullName
  version = $version
  res     = $ctxResPath
  i18n    = $(if ($storeMsixMode) { Join-Path $ctxResPath 'ion-dist.asar.unpacked\i18n' } else { $i18n })
  v1      = $v1
  asarMode = [bool]$asarMode
  asarPath = $(if ($storeMsixMode) { Join-Path $ctxResPath 'ion-dist.asar' } else { $asarPath })
  zhHome  = $zhHome
  pythonRuntime = (Join-Path $zhHome 'python')
  userProfile = $env:USERPROFILE
}
$ctxJson = $ctx | ConvertTo-Json -Depth 4
[IO.File]::WriteAllText((Join-Path $zhHome 'install-context.json'), $ctxJson, $utf8NoBom)
if (-not $storeMsixMode) {
  if ((Test-Path $wsScript) -and $pyExe) {
    $oldEap2 = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      & $pyExe $wsScript
      $global:LASTEXITCODE = 0
      if (Test-Path (Join-Path $zhHome 'state.json')) {
        Write-Ok ('自愈基线已写入: ' + (Join-Path $zhHome 'state.json'))
      } else {
        Write-Warn2 '自愈基线未生成（不影响本次汉化，仅失去自动修复能力）'
      }
    } catch {
      Write-Warn2 ('自愈基线写入失败（不影响本次汉化）: ' + $_.Exception.Message)
    } finally {
      $ErrorActionPreference = $oldEap2
    }
  } else {
    Write-Warn2 '未找到 python 或 write-state.py，跳过自愈基线'
  }
} else {
  Write-Ok ('Store 自签模式上下文已写入: ' + (Join-Path $zhHome 'install-context.json'))
}

# ---------- 7h. 免登录网关配置（可选；Claude 官方第三方推理 3P 模式，非破解） ----------
# 凭据来源唯一且明确：包根目录 gateway.json（用户复制 gateway.example.json 填写）。
# 校验与写入逻辑全在 apply-gateway-config.py：exit 0=已写入 3=未提供/已有他人配置 1=校验失败。
Write-Step '[7h] 免登录网关配置（可选）...'
$gwScript = Join-Path $PSScriptRoot 'apply-gateway-config.py'
if ((Test-Path $gwScript) -and $pyExe) {
  $oldEap3 = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & $pyExe $gwScript
    if ($LASTEXITCODE -eq 1) { Write-Warn2 '网关凭据校验未通过，已跳过（不影响汉化本体）' }
    $global:LASTEXITCODE = 0
  } catch {
    Write-Warn2 ('网关配置写入失败（不影响汉化本体）: ' + $_.Exception.Message)
  } finally {
    $ErrorActionPreference = $oldEap3
  }
} else {
  Write-Ok '网关配置组件缺失，跳过（不影响汉化本体）'
}

# ---------- 7i. 跳过 Claude Code 初次安装确认（写入 ~/.claude.json 的 hasCompletedOnboarding=true） ----------
# 唯一实现：仅增量写该字段，其余字段保留；仅对 Claude Code CLI 生效（桌面版主界面登录不受影响）。
# 生命周期：安装/更新写入；仅卸载汉化不触碰；彻底卸载由 Claude汉化.cmd 随用户数据删除。
# exit 0=已写入/已存在  1=失败（仅警告，不中断安装）。
Write-Step '[7i] 跳过 Claude Code 初次安装确认...'
$obScript = Join-Path $PSScriptRoot 'apply-onboarding-skip.py'
if ((Test-Path $obScript) -and $pyExe) {
  $oldEap4 = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    & $pyExe $obScript
    if ($LASTEXITCODE -ne 0) { Write-Warn2 '初次安装确认跳过写入失败（不影响汉化本体）' }
    $global:LASTEXITCODE = 0
  } catch {
    Write-Warn2 ('初次安装确认跳过写入失败（不影响汉化本体）: ' + $_.Exception.Message)
  } finally {
    $ErrorActionPreference = $oldEap4
  }
} else {
  Write-Ok '组件缺失，略过本步骤（不影响汉化本体）'
}

# ---------- 7g. 注册并启动 Windows 服务 Claude_zh（仅非 Store 原地补丁模式） ----------
if ($storeMsixMode) {
  $oldSvc2 = Get-Service -Name 'Claude_zh' -ErrorAction SilentlyContinue
  if ($oldSvc2) {
    if ($oldSvc2.Status -ne 'Stopped') {
      try { Stop-Service -Name 'Claude_zh' -Force -ErrorAction SilentlyContinue } catch { }
    }
    $null = Invoke-Native 'sc.exe' @('delete', 'Claude_zh')
    Write-Ok '已清理旧版 Claude_zh 服务'
  }
} else {
Write-Step '[7g] 注册并启动 Windows 服务 Claude_zh...'
$SVC_NAME    = 'Claude_zh'
$SVC_DISPLAY = 'Claude Desktop 简体中文汉化服务'
$SVC_DESC    = '维持 Claude Desktop 汉化：技能描述重译、内核补丁重打、词表/JS/locale 基线自愈。'

# 服务宿主必须用带 pywin32 的解释器，否则进程起不来（SCM 报 1053 启动超时）
function Test-PyWin32 {
  param([string]$PyPath)
  if (-not $PyPath) { return $false }
  try {
    $o = & $PyPath -c "import win32serviceutil,win32service,win32event,servicemanager; print('PYWIN32_OK')" 2>$null
    return (($o -join '') -match 'PYWIN32_OK')
  } catch { return $false }
}

# 停止 + 删除服务。返回 none / removed / delete-failed
# 删除优先用 pywin32（python zh_service.py remove），它直接调 Windows SCM API，
# 不依赖 sc.exe（某些环境把 sc.exe 列入黑名单，或被安全策略禁用）；失败再依次
# 回退 sc.exe 与 WMI Win32_Service.Delete()。
function Remove-ClaudeZhService {
  param([string]$PyPath, [string]$SvcPyPath)
  $svc = Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue
  if (-not $svc) { return 'none' }
  if ($svc.Status -ne 'Stopped') {
    try { Stop-Service -Name $SVC_NAME -Force -ErrorAction SilentlyContinue } catch { }
    for ($i = 0; $i -lt 20; $i++) {          # 最多等 20 秒（服务停止超时是常见故障）
      Start-Sleep -Seconds 1
      $s2 = Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue
      if (-not $s2 -or $s2.Status -eq 'Stopped') { break }
    }
  }
  if ($PyPath -and $SvcPyPath -and (Test-Path $SvcPyPath)) {
    try {
      $null = & $PyPath $SvcPyPath remove 2>$null
      Start-Sleep -Seconds 1
      if (-not (Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue)) { return 'removed' }
    } catch { }
  }
  try {
    $null = & sc.exe delete $SVC_NAME 2>$null
    Start-Sleep -Seconds 1
    if (-not (Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue)) { return 'removed' }
  } catch { }
  try {
    $r = Invoke-CimMethod -ClassName Win32_Service -MethodName Delete `
           -Arguments @{ Name = $SVC_NAME } -ErrorAction Stop
    if ($r.ReturnValue -eq 0) { return 'removed' }
  } catch { }
  return 'delete-failed'
}

# 注册服务。同样优先 pywin32（--startup auto 保证开机自启），回退 sc.exe / New-Service
function New-ClaudeZhService {
  param([string]$PyPath, [string]$SvcPyPath)
  if ($PyPath -and $SvcPyPath -and (Test-Path $SvcPyPath)) {
    try {
      # pywin32 的 install 子命令不接受 "--startup auto" 这种写法（会打印 Usage 后
      # 退出且不注册），默认注册为 manual，随后用 Set-Service 改为自动启动。
      $null = & $PyPath $SvcPyPath install 2>$null
      Start-Sleep -Seconds 1
      if (Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue) {
        try { Set-Service -Name $SVC_NAME -StartupType Automatic -ErrorAction SilentlyContinue } catch { }
        return $true
      }
    } catch { }
  }
  try {
    $scBin = '\"' + $PyPath + '\" \"' + $SvcPyPath + '\"'   # sc：内层引号需转义为 \"
    $null = & sc.exe create $SVC_NAME binPath= $scBin start= auto DisplayName= $SVC_DISPLAY 2>$null
    Start-Sleep -Seconds 1
    if (Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue) { return $true }
  } catch { }
  try {
    New-Service -Name $SVC_NAME -BinaryPathName ('"' + $PyPath + '" "' + $SvcPyPath + '"') `
      -DisplayName $SVC_DISPLAY -StartupType Automatic -ErrorAction Stop | Out-Null
    return $true
  } catch { }
  return $false
}

$svcPy    = Join-Path $zhHome 'zh_service.py'
$pyForSvc = $null
# 铁律：服务必须绑定汉化包内置运行时（路径由 zhHome 相对推导，不写死盘符）。
# 绑定系统 Python 的历史教训：用户卸载/升级 Python 后服务静默失效（SCM 1053），
# 而界面无任何提示。内置运行时随汉化包走，生命周期与汉化一致。
if (Test-Path $embeddedPy) {
  if (Test-PyWin32 $embeddedPy) {
    $pyForSvc = $embeddedPy
    Write-Ok ('服务将使用内置运行时: ' + $embeddedPy)
  } else {
    Write-Bad ('内置运行时不可用（缺少 pywin32 或文件损坏）: ' + $embeddedPy)
  }
} else {
  Write-Bad ('未找到内置 Python 运行时: ' + $embeddedPy)
  Write-Warn2 '本程序不会联网下载 Python。请重新运行完整安装以部署内置运行时。'
}
if (-not $pyForSvc) {
  # 仅在内置环境确实缺失时兜底用系统 Python，并明确告知风险
  foreach ($cand in @((Get-Command python -ErrorAction SilentlyContinue).Source,
                      (Get-Command python3 -ErrorAction SilentlyContinue).Source)) {
    if ($cand -and (Test-PyWin32 $cand)) {
      $pyForSvc = $cand
      Write-Warn2 ('临时回退到系统 Python: ' + $cand + ' —— 卸载或升级该 Python 会导致服务失效')
      break
    }
  }
}

if ($pyForSvc -and (Test-Path $svcPy)) {
  $rmState = Remove-ClaudeZhService $pyForSvc $svcPy   # 重装：先清旧注册，保证 binPath 最新
  if ($rmState -eq 'removed')      { Write-Ok '已移除已存在的 Claude_zh 服务（重装场景）' }
  elseif ($rmState -eq 'delete-failed') { Write-Warn2 '已存在的 Claude_zh 服务无法删除，改为原地重启' }
  if (New-ClaudeZhService $pyForSvc $svcPy) {
    try { $null = & sc.exe description $SVC_NAME $SVC_DESC 2>$null } catch { }
    try {
      Start-Service -Name $SVC_NAME -ErrorAction Stop
      Start-Sleep -Seconds 4
      $s = Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue
      if ($s -and $s.Status -eq 'Running') {
        Write-Ok ('服务 Claude_zh 已注册并运行（' + $pyForSvc + '）')
      } else {
        Write-Warn2 ('服务 Claude_zh 已注册但未运行（状态: ' + $(if ($s) { $s.Status } else { '未知' }) + '），下次开机自动生效')
      }
    } catch {
      Write-Warn2 ('服务 Claude_zh 启动失败（不影响本次汉化）: ' + $_.Exception.Message)
    }
  } else {
    Write-Warn2 '服务 Claude_zh 注册失败，回退为登录自检模式'
    $pyForSvc = $null
  }
}

if (-not $pyForSvc) {
  # 降级路径：无 pywin32 时退回登录时一次性自愈（--once），保证功能不缺失，
  # 只是恢复时机从"实时"退化为"下次登录"。
  $pyw = $null
  if (Test-Path $embeddedPy) {
    $pyw = Join-Path (Split-Path $embeddedPy) 'pythonw.exe'
    if (-not (Test-Path $pyw)) { $pyw = $embeddedPy }
  } else {
    $pc0 = Get-Command python -ErrorAction SilentlyContinue
    if ($pc0) {
      $pyw = Join-Path (Split-Path $pc0.Source) 'pythonw.exe'
      if (-not (Test-Path $pyw)) { $pyw = $pc0.Source }
    }
  }
  if ($pyw) {
    $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
    $healCmd = Join-Path $startupDir 'claude-zh-heal.cmd'
    $healLine = '@echo off' + "`r`n" +
      'if not exist "%USERPROFILE%\.claude\zh\skills-watch.py" exit /b' + "`r`n" +
      'start "" /min "' + $pyw + '" "%USERPROFILE%\.claude\zh\skills-watch.py" --once' + "`r`n"
    [IO.File]::WriteAllText($healCmd, $healLine, [Text.Encoding]::ASCII)
    Write-Warn2 '未找到带 pywin32 的 Python，已降级为登录自检（安装 pip install pywin32 后重装可启用服务）'
  } else {
    Write-Warn2 '未找到 Python，自愈能力不可用（汉化本体已生效，但 Claude 更新后不会自动恢复）'
  }
}
} # end if (-not $storeMsixMode) for 7g

# ---------- 8. 校验 ----------
$ErrorActionPreference = 'Stop'   # 恢复严格模式
Write-Step '[8/8] 安装后校验...'
if ($storeMsixMode) {
  $chkZh = Get-AppxPackage -Name 'ClaudeZhDesktop' -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($chkZh -and $chkZh.Status -eq 'Ok') {
    Write-Ok ("ClaudeZhDesktop 已就绪: " + $chkZh.PackageFullName)
  } else {
    Write-Bad 'ClaudeZhDesktop 安装状态异常'
  }
} elseif ($asarMode) {
  # asar 模式：词表与补丁都在归档内，统一由 repack status 校验（见下）
  # 校验：条目已进 header + exe 记录与 header sha 一致
  $repackTool = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_repack.js'
  $exePathV = Join-Path (Split-Path $res -Parent) 'claude.exe'
  $st = ''
  if ($nodeExe -and (Test-Path $repackTool)) {
    $st = (Invoke-Native $nodeExe @($repackTool, 'status', $asarPath, $exePathV)).Text
  }
  if ($st -match 'zh=yes' -and $st -match 'dyn=yes' -and $st -match 'exe=MATCH') {
    Write-Ok '补丁已物理写入归档且 integrity 链自洽（app:// 直读生效）'
  } else {
    Write-Bad ('归档 repack 状态异常: ' + ($st -replace '\r?\n', ' | '))
  }
} else {
  $s = $latin.GetString([IO.File]::ReadAllBytes($wlFile))
  if ($s.Contains('"zh-Hans"')) { Write-Ok '白名单补丁已生效' } else { Write-Bad '白名单补丁未生效' }
  if (Test-Path (Join-Path $i18n 'zh-Hans.json')) { Write-Ok 'zh-Hans.json 已部署' } else { Write-Bad '词表缺失' }
  if (Test-Path (Join-Path $i18n 'dynamic\zh-Hans.json')) { Write-Ok 'dynamic\zh-Hans.json 已部署' } else { Write-Bad 'dynamic 词表缺失' }
}

Write-Host ''
if ($script:FailCount -eq 0) {
  if ($storeMsixMode) {
    Write-Host '汉化安装完成！请双击桌面「Claude」图标或从开始菜单启动中文版（原版 Store 英文包保持只读未改）。' -ForegroundColor Green
    Write-Host '注意：Store 版 Claude 自动更新到新版本后，重新运行选项 1 即可刷新汉化包。' -ForegroundColor Yellow
  } else {
    Write-Host '汉化安装完成！请完全退出 Claude（含托盘）后重新启动。' -ForegroundColor Green
    Write-Host '注意：Claude 自动更新到新版本后需重新运行本安装脚本。' -ForegroundColor Yellow
  }
  Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 0
} else {
  Write-Host '安装过程中出现错误，请检查上方输出。' -ForegroundColor Red
  Stop-Transcript -ErrorAction SilentlyContinue | Out-Null; exit 1
}
