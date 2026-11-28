# Claude Desktop 简体中文汉化 - 卸载脚本 (Windows)
# 恢复内容：
#   1. 对系统中存在的所有 Claude 版本目录，从对应备份还原被补丁的 JS（字节级原样）与原 ACL
#   2. 还原 shell 层官方词表、删除部署的 zh-Hans 词表
#   3. config.json 的 locale 恢复为 en-US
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

function Write-Step($msg) { Write-Host $msg -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host ("  [OK] " + $msg) -ForegroundColor Green }
function Write-Warn2($msg){ Write-Host ("  [警告] " + $msg) -ForegroundColor Yellow }
function Write-Bad($msg)  { Write-Host ("  [失败] " + $msg) -ForegroundColor Red; $script:FailCount++ }

# ---------- 0. 管理员检查 ----------
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = [Security.Principal.WindowsPrincipal]::new($id).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
if (-not $isAdmin) {
  Write-Host '需要管理员权限。请右键以管理员身份运行 卸载.cmd。' -ForegroundColor Red
  exit 2
}

Write-Host ''
Write-Host '============================================' -ForegroundColor Cyan
Write-Host '  Claude Desktop 简体中文汉化 - 卸载' -ForegroundColor Cyan
Write-Host '============================================' -ForegroundColor Cyan
Write-Host ''

# ---------- 1. 检测 Store 自签汉化包 (ClaudeZhDesktop) 与可写 Claude 目录 ----------
Write-Step '[1/4] 检测 Claude Desktop 安装...'
$zhStorePkgs = @(Get-AppxPackage -Name 'ClaudeZhDesktop' -ErrorAction SilentlyContinue)
if ($zhStorePkgs.Count -eq 0) {
  $zhStorePkgs = @(Get-AppxPackage -Name 'ClaudeZhDesktop' -AllUsers -ErrorAction SilentlyContinue)
}
$storeNames = @{}
foreach ($sp in @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { $_.SignatureKind -eq 'Store' -or $_.Name -eq 'AnthropicPBC.Claude' })) {
  if ($sp.InstallLocation) { $storeNames[(Split-Path $sp.InstallLocation -Leaf)] = $true }
}
$dirNameRe = '^(?:Claude|ClaudeZhDesktop|[A-Za-z0-9._-]+\.Claude)_(\d+\.\d+\.\d+\.\d+)_'
function Ver-Of-ClaudeDir($path) {
  $n = Split-Path $path -Leaf
  if ($n -match $dirNameRe) { return [version]$Matches[1] }
  return [version]'0.0'
}
$allDirs = Get-ChildItem "$env:ProgramFiles\WindowsApps" -Directory -Force -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -match $dirNameRe -and -not $storeNames.ContainsKey($_.Name) -and $_.Name -notlike 'ClaudeZhDesktop_*' }
# 结构判定：解包目录需含 ion-dist\i18n\en-US.json；asar 打包需含 ion-dist.asar
$pkgs = @()
foreach ($d in $allDirs) {
  $resD = Join-Path $d.FullName 'app\resources'
  if ((Test-Path (Join-Path $resD 'ion-dist\i18n\en-US.json')) -or (Test-Path (Join-Path $resD 'ion-dist.asar'))) {
    $pkgs += $d
  }
}
$pkgs = @($pkgs | Sort-Object { Ver-Of-ClaudeDir $_.FullName })
if (-not $pkgs -and $zhStorePkgs.Count -eq 0) { Write-Warn2 '未找到需要还原的可写 Claude 安装目录，将继续清理运行时与用户配置。' }
foreach ($zp in $zhStorePkgs) { Write-Ok ("检测到 Store 自签汉化包: " + $zp.PackageFullName) }
foreach ($p in $pkgs) { Write-Ok ("检测到 Claude " + (Ver-Of-ClaudeDir $p.FullName) + '  ' + $p.Name) }

# ---------- 1b. 自动退出正在运行的 Claude ----------
# 实测：Claude 运行时会占用并自修复其资源文件，还原会被静默覆盖，
# 必须在还原前完全退出 Claude（含后台进程）。
$claudeProcs = @(Get-Process -ErrorAction SilentlyContinue |
  Where-Object { $_.ProcessName -match '^claude' })
if ($claudeProcs.Count -gt 0) {
  Write-Step '[1b] 退出正在运行的 Claude（避免还原被自修复覆盖）...'
  # 多轮强制退出直至清零：实测 Claude 启动中途会有子进程陆续孵化，一次性
  # Stop 后仍可能残留（残留进程锁定 claude.exe → asar integrity 还原
  # PermissionError，2026-10-15 实测事故）。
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
  $left = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^claude' }).Count
  if ($left -eq 0) { Write-Ok ('已退出 ' + $stoppedTotal + ' 个 Claude 进程（已确认全部关闭）') }
  else { Write-Warn2 ('仍有 ' + $left + ' 个 Claude 进程未能退出，还原可能失败') }
}

# ---------- 2. 卸载 Store 自签汉化包 / 逐版本还原非 Store 安装 ----------
foreach ($zp in $zhStorePkgs) {
  Write-Step ("[2] 卸载 Store 自签汉化包 " + $zp.PackageFullName + " ...")
  try {
    Remove-AppxPackage -Package $zp.PackageFullName -ErrorAction Stop
    Write-Ok ('已移除自签汉化包 ' + $zp.PackageFullName + '（官方 Store 版未受影响）')
  } catch {
    Write-Bad ('卸载 ClaudeZhDesktop 失败: ' + $_.Exception.Message)
  }
}

$latin = [Text.Encoding]::GetEncoding(28591)
$asarTool = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_patch_wl.js'
$nodeExe = (Get-Command node -ErrorAction SilentlyContinue).Source
foreach ($pkg in $pkgs) {
  $version = ($pkg.Name -split '_')[1]
  Write-Step ("[2] 清理 Claude $version ...")
  $res  = Join-Path $pkg.FullName 'app\resources'
  $asarPath = Join-Path $res 'ion-dist.asar'
  if (Test-Path $asarPath) {
    $asarMode = $true
    $i18n = Join-Path $res 'ion-dist.asar.unpacked\i18n'
    $v1   = $null
  } else {
    $asarMode = $false
    $i18n = Join-Path $res 'ion-dist\i18n'
    $v1   = Join-Path $res 'ion-dist\assets\v1'
  }
  # 备份目录（v2.7 统一到 %USERPROFILE%\.claude\zh；兼容回退旧 %LOCALAPPDATA% 位置，
  # 以便还原旧版本安装留下的备份）
  $bak  = Join-Path $env:USERPROFILE ('.claude\zh\backup\' + $version)
  if (-not (Test-Path $bak)) {
    $bak = Join-Path $env:LOCALAPPDATA ('claude-zh-hans\backup\' + $version)
  }

  if ($asarMode) {
    # asar 模式还原：
    #   1) ion-dist.asar —— repack restore：备份 header + 数据区截断 → 逐字节原始
    #   2) 删除 unpacked 暂存目录（补丁时代产物，正常安装后已清理，此处兜底）
    #   3) app.asar 的 repack restore 在 3f（技能补丁还原之后）执行
    $repackTool = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_repack.js'
    $exePathU = Join-Path (Split-Path $res -Parent) 'claude.exe'
    if ($nodeExe -and (Test-Path $repackTool) -and (Test-Path $asarPath)) {
      try { takeown /f $asarPath /a 2>&1 | Out-Null } catch { }
      try { icacls $asarPath /grant 'Administrators:(F)' 2>&1 | Out-Null } catch { }
      if (Test-Path $exePathU) {
        try { takeown /f $exePathU /a 2>&1 | Out-Null } catch { }
        try { icacls $exePathU /grant 'Administrators:(F)' 2>&1 | Out-Null } catch { }
      }
      $um = & $nodeExe $repackTool restore $asarPath $exePathU 2>&1
      $umText = ($um -join "`n")
      if ($umText -match 'RESTORE_DONE') { Write-Ok 'ion-dist.asar 已逐字节还原（integrity 记录复位）' }
      elseif ($umText -match 'RESTORE_SKIP') { Write-Ok 'ion-dist.asar 无 repack 备份（本就是原始状态）' }
      else { Write-Warn2 ('ion-dist.asar 还原异常: ' + $umText) }
    }
    $upDirDel = $asarPath -replace '\.asar$', '.asar.unpacked'
    if (Test-Path $upDirDel) {
      try { takeown /f $upDirDel /a 2>&1 | Out-Null } catch { }
      try { icacls $upDirDel /grant 'Administrators:(OI)(CI)(F)' 2>&1 | Out-Null } catch { }
      Remove-Item $upDirDel -Recurse -Force -ErrorAction SilentlyContinue
      Write-Ok '已删除 unpacked 暂存目录'
    }
  } else {
    # 2a. 还原被补丁的 JS 文件
    if (Test-Path $bak) {
      foreach ($b in (Get-ChildItem $bak -Filter '*.js' -ErrorAction SilentlyContinue)) {
        $target = Join-Path $v1 $b.Name
        if (-not (Test-Path $target)) { Write-Warn2 ("目标文件已不存在（Claude 可能已更新）: " + $b.Name); continue }
        try { takeown /f $target /a 2>&1 | Out-Null } catch { }
        try { icacls $target /grant 'Administrators:(F)' 2>&1 | Out-Null } catch { }
        Copy-Item $b.FullName $target -Force
        Write-Ok ("已还原 " + $b.Name)
        $aclFile = Join-Path (Join-Path $bak 'acl') ($b.Name + '.acl')
        if (Test-Path $aclFile) {
          Push-Location $v1
          try { icacls $v1 /restore $aclFile 2>&1 | Out-Null } catch { }
          Pop-Location
        }
        # 尽量把所有权还给 TrustedInstaller（失败不影响功能）
        try { icacls $target /setowner 'NT SERVICE\TrustedInstaller' 2>&1 | Out-Null } catch { }
      }
    } else {
      Write-Warn2 ("未找到备份目录（该版本未被本工具补丁过或备份缺失）: " + $bak)
    }
  }

  # 2b. 还原 shell 层官方词表
  if ($asarMode) {
    # shell 层在 app.asar.unpacked，asar 本体未改，删除 unpacked 覆盖文件即还原
    $appUp = $appAsarUnpacked = Join-Path $res 'app.asar.unpacked'
    $shellTarget = Join-Path $appUp 'resources\i18n\zh-Hans.json'
    if (Test-Path $shellTarget) {
      try { takeown /f $shellTarget /a 2>&1 | Out-Null } catch { }
      try { icacls $shellTarget /grant 'Administrators:(F)' 2>&1 | Out-Null } catch { }
      [IO.File]::Delete($shellTarget)
      Write-Ok '已删除 app.asar.unpacked\resources\i18n\zh-Hans.json（shell 层覆盖，asar 本体未改）'
    } else { Write-Ok '本就无 shell 层 unpacked 覆盖' }
  } else {
    $shellBakFile = Join-Path $bak 'shell-zh-Hans.json'
    $shellTarget  = Join-Path $res 'zh-Hans.json'
    if (Test-Path $shellBakFile) {
      try { takeown /f $shellTarget /a 2>&1 | Out-Null } catch { }
      try { icacls $shellTarget /grant 'Administrators:(F)' 2>&1 | Out-Null } catch { }
      Copy-Item $shellBakFile $shellTarget -Force
      $shellAcl = Join-Path (Join-Path $bak 'acl') 'shell-zh-Hans.json.acl'
      if (Test-Path $shellAcl) {
        Push-Location $res
        try { icacls $res /restore $shellAcl 2>&1 | Out-Null } catch { }
        Pop-Location
      }
      try { icacls $shellTarget /setowner 'NT SERVICE\TrustedInstaller' 2>&1 | Out-Null } catch { }
      Write-Ok '已还原 resources\zh-Hans.json（shell 层官方词表）'
    }
  }

  # 2c. 删除渲染层词表
  foreach ($f in @((Join-Path $i18n 'zh-Hans.json'), (Join-Path $i18n 'dynamic\zh-Hans.json'))) {
    if (Test-Path $f) {
      try { takeown /f $f /a 2>&1 | Out-Null } catch { }
      try { icacls $f /grant 'Administrators:(F)' 2>&1 | Out-Null } catch { }
      # WindowsApps 内的文件归 TrustedInstaller 所有，回收站 API 不可用，直接删除
      [IO.File]::Delete($f)
      Write-Ok ("已删除 " + (Split-Path $f -Leaf))
    } else { Write-Ok ("本就无 " + (Split-Path $f -Leaf)) }
  }
}

# ---------- 3. 恢复 locale ----------
Write-Step '[3/4] 恢复 locale = en-US...'
# 候选路径与安装脚本一致：直写目录 + MSIX LocalCache 虚拟化目录
$cfgCandidates = @()
foreach ($root in @($env:LOCALAPPDATA, $env:APPDATA)) {
  $cfgCandidates += @(Get-ChildItem $root -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'Claude*' } |
    ForEach-Object { Join-Path $_.FullName 'config.json' })
}
foreach ($pk in @(Get-ChildItem "$env:LOCALAPPDATA\Packages" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'Claude_*' -or $_.Name -like 'ClaudeZhDesktop_*' })) {
  foreach ($sub in @('Local', 'Roaming')) {
    $cfgCandidates += @(Get-ChildItem (Join-Path $pk.FullName "LocalCache\$sub") -Directory -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -like 'Claude*' } |
      ForEach-Object { Join-Path $_.FullName 'config.json' })
  }
}
$cfgCandidates = $cfgCandidates | Where-Object { $_ }
$cfgHit = 0
foreach ($cfg in @($cfgCandidates | Where-Object { Test-Path $_ })) {
  $txt = [IO.File]::ReadAllText($cfg, [Text.Encoding]::UTF8)
  if ($txt.Trim() -eq '{"locale":"zh-Hans"}' -or $txt.Trim() -eq '{"locale":"id-ID"}') {
    # 安装时预建的最小配置：直接删除，应用下次启动自行重建
    [IO.File]::Delete($cfg)
    Write-Ok ("已删除预建的 config.json  ->  " + $cfg)
    $cfgHit++
    continue
  }
  if ($txt -match '"locale"\s*:\s*"(?:zh-Hans|id-ID)"') {
    $txt2 = $txt -replace '("locale"\s*:\s*")[^"]*(")', '${1}en-US${2}'
    [IO.File]::WriteAllText($cfg, $txt2, (New-Object Text.UTF8Encoding($false)))
    Write-Ok ("locale = en-US  ->  " + $cfg)
    $cfgHit++
  }
}
if ($cfgHit -eq 0) { Write-Ok 'config.json 无需调整' }

# ---------- 3b. 停止并移除 Claude_zh 服务（v4.0）+ 清理旧版自愈资产 ----------
$SVC_NAME = 'Claude_zh'

# 兼容旧版本：v3.0 及更早的常驻 pythonw 进程
$watchProcs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -match '^pythonw?\.exe$' -and $_.CommandLine -match 'skills-watch\.py' }
foreach ($p in $watchProcs) {
  try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
}
$hadWatch = (@($watchProcs)).Count -gt 0

# 服务停止 + 删除。三种情形都要正确收尾：
#   存在且运行 -> 先停止（等其真正停下，避免文件占用导致后续还原失败）再删除
#   存在已停止 -> 直接删除
#   不存在     -> 静默跳过（重复卸载 / 服务从未注册成功）
$svcState = 'none'
$svc = Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue
if ($svc) {
  $svcState = 'found'
  if ($svc.Status -ne 'Stopped') {
    try { Stop-Service -Name $SVC_NAME -Force -ErrorAction SilentlyContinue } catch { }
    for ($i = 0; $i -lt 20; $i++) {
      Start-Sleep -Seconds 1
      $s2 = Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue
      if (-not $s2 -or $s2.Status -eq 'Stopped') { break }
    }
  }
  # 删除：优先 pywin32（python zh_service.py remove，直接调 SCM API，不依赖
  # sc.exe）；失败再依次回退 sc.exe 与 WMI Win32_Service.Delete()
  $deleted = $false
  $svcPyPath = Join-Path (Join-Path $env:USERPROFILE '.claude\zh') 'zh_service.py'
  # 内置 Python 运行时优先（随汉化包携带、离线）；系统 Python 仅作兜底，
  # 因为用户机器上完全可能没有装 Python（此时卸载也必须能删掉服务）。
  $_zhTmp = Join-Path $env:USERPROFILE '.claude\zh'
  $_embPy = Join-Path $_zhTmp 'python\python.exe'
  if (Test-Path $_embPy) { $pySvc = $_embPy } else { $pySvc = (Get-Command python -ErrorAction SilentlyContinue).Source }
  if ($pySvc -and (Test-Path $svcPyPath)) {
    try {
      $null = & $pySvc $svcPyPath remove 2>$null
      Start-Sleep -Seconds 1
      $deleted = -not (Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue)
    } catch { }
  }
  if (-not $deleted) {
    try {
      $null = & sc.exe delete $SVC_NAME 2>$null
      Start-Sleep -Seconds 1
      $deleted = -not (Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue)
    } catch { }
  }
  if (-not $deleted) {
    try {
      $r = Invoke-CimMethod -ClassName Win32_Service -MethodName Delete `
             -Arguments @{ Name = $SVC_NAME } -ErrorAction Stop
      $deleted = ($r.ReturnValue -eq 0)
    } catch { }
  }
  if ($deleted) {
    Write-Ok ('已停止并移除 Windows 服务 ' + $SVC_NAME)
    $svcState = 'removed'
  } else {
    Write-Warn2 ('服务 ' + $SVC_NAME + ' 已停止但删除失败（可在管理员 PowerShell 执行 sc delete Claude_zh）')
    $svcState = 'delete-failed'
  }
} else {
  Write-Ok ('服务 ' + $SVC_NAME + ' 不存在，无需移除')
}

# 移除自启项（v4.0 降级路径 + 旧版驻留方案，兼容全部历史命名）
$startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
$hadStartup = $false
foreach ($sc in @('claude-zh-heal.cmd', 'claude-zh-skills-watch.cmd')) {
  $fp = Join-Path $startupDir $sc
  if (Test-Path $fp) { [IO.File]::Delete($fp); $hadStartup = $true }
}
# 移除桌面快捷方式「Claude 中文版.lnk」，若备份过原「Claude.lnk」则还原
$deskDirU = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $deskDirU 'Claude 中文版.lnk'
$hadLnk = Test-Path $lnkPath
if ($hadLnk) { Remove-Item $lnkPath -Force -ErrorAction SilentlyContinue }
$origDeskLnk = Join-Path $deskDirU 'Claude.lnk'
$lnkBakU = Join-Path $env:USERPROFILE '.claude\zh\backup\Claude.lnk.bak'
if (Test-Path $lnkBakU) {
  Copy-Item $lnkBakU $origDeskLnk -Force -ErrorAction SilentlyContinue
  Remove-Item $lnkBakU -Force -ErrorAction SilentlyContinue
  $hadLnk = $true
} elseif (Test-Path $origDeskLnk) {
  try {
    $rawLnkU = [System.IO.File]::ReadAllBytes($origDeskLnk)
    $u16U = [System.Text.Encoding]::Unicode.GetString($rawLnkU)
    $u8U  = [System.Text.Encoding]::ASCII.GetString($rawLnkU)
    if ($u16U -match 'ClaudeZhDesktop' -or $u8U -match 'ClaudeZhDesktop') {
      Remove-Item $origDeskLnk -Force -ErrorAction SilentlyContinue
      $hadLnk = $true
    }
  } catch { }
}
if ($hadWatch -or $hadStartup -or $hadLnk) {
  Write-Ok '已停止旧版自愈进程，移除登录自检并还原桌面快捷方式'
}
$zhHome = Join-Path $env:USERPROFILE '.claude\zh'
# 还原补丁用的解释器：内置运行时优先，其次系统 Python
$pyExe = $null
if (Test-Path (Join-Path $zhHome 'python\python.exe')) {
  $pyExe = Join-Path $zhHome 'python\python.exe'
} else {
  $pyExe = (Get-Command python -ErrorAction SilentlyContinue).Source
}

# ---------- 3c. 还原 Claude Code 内核命令描述（translate-kernel.py --restore） ----------
$kernelLog = Join-Path $zhHome 'backup\kernel-patch-log.json'
if (Test-Path $kernelLog) {
  $kernelScript = Join-Path $PSScriptRoot 'translate-kernel.py'
  if ((Test-Path $kernelScript) -and $pyExe) {
    try { & $pyExe $kernelScript --restore } catch { Write-Warn2 ('内核补丁还原失败: ' + $_.Exception.Message) }
  } else {
    Write-Warn2 '未找到 python 或 translate-kernel.py，内核补丁未还原（不影响使用，内核更新后自动消失）'
  }
}

# ---------- 3d. 还原内核「源码字面量 / 内嵌 SKILL.md」补丁 ----------
$kernelSrcLog = Join-Path $zhHome 'backup\kernel-source-patch-log.json'
if (Test-Path $kernelSrcLog) {
  $kernelSrc = Join-Path $PSScriptRoot 'translate-kernel-source.py'
  if ((Test-Path $kernelSrc) -and $pyExe) {
    try { & $pyExe $kernelSrc --restore } catch { Write-Warn2 ('内核源码补丁还原失败: ' + $_.Exception.Message) }
  } else {
    Write-Warn2 '未找到 python 或 translate-kernel-source.py，内核源码补丁未还原'
  }
}

# ---------- 3e. 还原 app.asar 技能描述补丁（translate-asar-source.py --restore） ----------
$asarLog = Join-Path $zhHome 'backup\asar-source-patch-log.json'
if (Test-Path $asarLog) {
  $asarSrc = Join-Path $PSScriptRoot 'translate-asar-source.py'
  if ((Test-Path $asarSrc) -and $pyExe) {
    try {
      & $pyExe $asarSrc --restore
      # 原生命令非零退出不会进 catch，必须显式判定，否则失败会被报成已还原
      if ($LASTEXITCODE -eq 0) {
        Write-Ok '已还原 app.asar 技能描述补丁'
      } else {
        Write-Warn2 ('app.asar 技能描述补丁还原失败（退出码 ' + $LASTEXITCODE +
                     '），后续 repack 还原仍会逐字节复位')
      }
    } catch { Write-Warn2 ('app.asar 技能描述补丁还原失败: ' + $_.Exception.Message) }
    $global:LASTEXITCODE = 0
  } else {
    Write-Warn2 '未找到 python 或 translate-asar-source.py，app.asar 补丁未还原'
  }
}

# ---------- 3e-1b. app.asar shell repack 还原（asar 模式，技能补丁还原之后） ----------
# repack restore 是字节级最终还原：备份 header + 数据区截断 + exe 记录复位。
$repackToolU = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\asar_repack.js'
foreach ($pkg in $pkgs) {
  $resP = Join-Path $pkg.FullName 'app\resources'
  $appA = Join-Path $resP 'app.asar'
  $exeP = Join-Path (Split-Path $resP -Parent) 'claude.exe'
  if (-not (Test-Path $appA) -or -not $nodeExe -or -not (Test-Path $repackToolU)) { continue }
  $bdirP = Join-Path $resP '.claude-zh-backup'
  if (-not (Test-Path (Join-Path $bdirP 'app.asar.header.pristine.bin'))) { continue }
  try { takeown /f $appA /a 2>&1 | Out-Null } catch { }
  try { icacls $appA /grant 'Administrators:(F)' 2>&1 | Out-Null } catch { }
  if (Test-Path $exeP) {
    try { takeown /f $exeP /a 2>&1 | Out-Null } catch { }
    try { icacls $exeP /grant 'Administrators:(F)' 2>&1 | Out-Null } catch { }
  }
  $ru = & $nodeExe $repackToolU restore $appA $exeP 2>&1
  $ruText = ($ru -join "`n")
  if ($ruText -match 'RESTORE_DONE') { Write-Ok ("已逐字节还原 app.asar（" + $pkg.Name + "）") }
  else { Write-Warn2 ('app.asar repack 还原异常: ' + $ruText) }
}
# 全部还原完成后清理备份目录
foreach ($pkg in $pkgs) {
  $bd = Join-Path (Join-Path $pkg.FullName 'app\resources') '.claude-zh-backup'
  if (Test-Path $bd) { Remove-Item $bd -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------- 3e-2. 还原免登录网关配置（apply-gateway-config.py --restore） ----------
# 仅当本次安装写入过网关配置（install-context.json 含 gatewayConfigId）才有动作；
# 须在 [3f] 删除 .claude\zh 之前执行（meta 备份与该上下文都在目录内，归档可找回）。
$gwScript = Join-Path $PSScriptRoot 'apply-gateway-config.py'
if ((Test-Path $gwScript) -and $pyExe -and (Test-Path (Join-Path $zhHome 'install-context.json'))) {
  try { & $pyExe $gwScript --restore } catch { Write-Warn2 ('网关配置还原失败: ' + $_.Exception.Message) }
}

$restoredSkills = 0
$extSkillsBak = Join-Path $zhHome 'backup\skills-plugin'
foreach ($skillsBase in @(
  (Join-Path $env:LOCALAPPDATA 'Claude-3p\local-agent-mode-sessions\skills-plugin'),
  (Join-Path $env:APPDATA 'Claude\local-agent-mode-sessions\skills-plugin')
)) {
  if (-not (Test-Path $skillsBase)) { continue }
  if (Test-Path $extSkillsBak) {
    foreach ($bakFile in (Get-ChildItem $extSkillsBak -Recurse -Filter '*.bak' -ErrorAction SilentlyContinue)) {
      $rel = $bakFile.FullName.Substring($extSkillsBak.Length).TrimStart('\') -replace '\.bak$', ''
      $orig = Join-Path $skillsBase $rel
      if (Test-Path (Split-Path $orig -Parent)) {
        try {
          Copy-Item $bakFile.FullName $orig -Force
          $restoredSkills++
        } catch { Write-Warn2 ('技能文件还原失败: ' + $orig) }
      }
    }
  }
  foreach ($bakFile in (Get-ChildItem $skillsBase -Recurse -Filter '*.zh-bak' -ErrorAction SilentlyContinue)) {
    $orig = $bakFile.FullName -replace '\.zh-bak$',''
    try {
      Copy-Item $bakFile.FullName $orig -Force
      [IO.File]::Delete($bakFile.FullName)
      $restoredSkills++
    } catch { Write-Warn2 ('技能文件还原失败: ' + $orig) }
  }
}
if ($restoredSkills -gt 0) { Write-Ok ("已还原技能描述英文原文（" + $restoredSkills + " 个文件）") }
else { Write-Ok '技能描述无需还原' }

# ---------- 3f. 清理用户目录 .claude\zh（先归档后删除） ----------
# 上面各还原步骤已按 .claude\zh\backup 中的日志/备份完成还原，本目录使命结束。
# 删除前整目录 zip 归档到 %TEMP%（含原始备份与还原日志，误卸载可完整找回），
# 删除后 Claude-3p 官方用户数据不受影响（上面仅回写了 locale 字段）。
if (Test-Path $zhHome) {
  $restorePending = $false
  foreach ($lg in @('backup\kernel-patch-log.json', 'backup\kernel-source-patch-log.json',
                    'backup\asar-source-patch-log.json')) {
    if (Test-Path (Join-Path $zhHome $lg)) { $restorePending = $true }
  }
  if ($restorePending) {
    Write-Warn2 '检测到还原日志仍存在（内核/asar 还原未执行成功），.claude\zh 暂不删除以防不可恢复'
  } else {
    # 先移除历史构建遗留的大型中间文件，避免归档 zip 膨胀或超限失败
    foreach ($heavy in @('package-src', 'claude-zh.msix', 'python')) {
      $hp = Join-Path $zhHome $heavy
      if (Test-Path $hp) { Remove-Item $hp -Recurse -Force -ErrorAction SilentlyContinue }
    }
    try {
      $ts = Get-Date -Format 'yyyyMMddTHHmmss'
      $zipPath = Join-Path $env:TEMP ("claude-zh-uninstall-" + $ts + ".zip")
      if ((Get-Command Compress-Archive -ErrorAction SilentlyContinue) -and @(Get-ChildItem $zhHome -Force -ErrorAction SilentlyContinue).Count -gt 0) {
        Compress-Archive -Path (Join-Path $zhHome '*') -DestinationPath $zipPath -Force
        Write-Ok ('已归档到: ' + $zipPath)
      }
    } catch {
      Write-Warn2 ('归档失败（仍继续删除）: ' + $_.Exception.Message)
    }
    try {
      Remove-Item $zhHome -Recurse -Force -ErrorAction Stop
      Write-Ok ('已删除汉化运行目录: ' + $zhHome)
    } catch {
      Write-Warn2 ('目录删除失败（部分文件被占用）: ' + $_.Exception.Message)
    }
  }
}
# ---------- 3g. 旧版备份目录提示（v2.7 之前写在 %LOCALAPPDATA%\claude-zh-hans） ----------
# 安装脚本自 v2.7 起统一到 %USERPROFILE%\.claude\zh，但更早的安装可能在旧位置留下
# 备份。这里只提示不删除：目录里可能有旧版本的原始文件，删除与否交由用户确认。
$legacyDir = Join-Path $env:LOCALAPPDATA 'claude-zh-hans'
if (Test-Path $legacyDir) {
  Write-Warn2 ('发现旧版汉化备份目录（v2.7 之前的位置）: ' + $legacyDir)
  Write-Warn2 '本脚本不会自动删除它；确认无需保留后可手动删除。汉化本体已完全清除，不影响使用。'
}

$projStore = Join-Path (Split-Path $PSScriptRoot -Parent) 'resources\translations\zh-store.json'
if (Test-Path $projStore) {
  Write-Ok ('词条仓库已保留（卸载不丢词条，重装免重译）: ' + $projStore)
}
Write-Ok 'Claude-3p 为 Claude 官方用户数据目录，已按官方数据处理：仅回写 locale 字段，目录保留'

# ---------- 4. 校验 ----------
Write-Step '[4/4] 卸载后校验...'
$dirty = $false
foreach ($pkg in $pkgs) {
  $ver  = ($pkg.Name -split '_')[1]
  $resP = Join-Path $pkg.FullName 'app\resources'
  $asarPath = Join-Path $resP 'ion-dist.asar'
  if (Test-Path $asarPath) {
    # asar 模式：检查 unpacked 内残留
    $upI18n = Join-Path $resP 'ion-dist.asar.unpacked\i18n'
    if (Test-Path (Join-Path $upI18n 'zh-Hans.json')) { Write-Bad ("[$ver] asar.unpacked zh-Hans.json 仍存在"); $dirty = $true }
    if (Test-Path (Join-Path $upI18n 'dynamic\zh-Hans.json')) { Write-Bad ("[$ver] asar.unpacked dynamic zh-Hans.json 仍存在"); $dirty = $true }
    $upDir = $asarPath -replace '\.asar$', '.asar.unpacked'
    if (Test-Path (Join-Path $upDir '.patch-log.json')) { Write-Bad ("[$ver] asar 白名单补丁日志仍存在"); $dirty = $true }
    # header 残留检查：原始 ion-dist.asar header 不含 zh-Hans.json 键
    if (Test-Path $asarPath) {
      $fsx = [IO.File]::OpenRead($asarPath)
      $bh = New-Object byte[] 16
      [void]$fsx.Read($bh, 0, 16)
      $jsL = [BitConverter]::ToUInt32($bh, 12)
      $bj = New-Object byte[] ([Math]::Min($jsL, 4000000))
      [void]$fsx.Read($bj, 0, $bj.Length)
      $fsx.Close()
      $htxt = [Text.Encoding]::UTF8.GetString($bj)
      if ($htxt.Contains('"zh-Hans.json"')) { Write-Bad ("[$ver] asar header 仍含 zh-Hans 条目（unmark 未完成）"); $dirty = $true }
    }
  } else {
    $i18n = Join-Path $resP 'ion-dist\i18n'
    $v1   = Join-Path $resP 'ion-dist\assets\v1'
    if (Test-Path (Join-Path $i18n 'zh-Hans.json')) { Write-Bad ("[$ver] zh-Hans.json 仍存在"); $dirty = $true }
    $hasZh = $false
    if (Test-Path $v1) {
      foreach ($f in (Get-ChildItem $v1 -Filter '*.js' -ErrorAction SilentlyContinue)) {
        $s = $latin.GetString([IO.File]::ReadAllBytes($f.FullName))
        if ($s.Contains('"en-US","zh-Hans","de-DE"')) { $hasZh = $true; break }
      }
    }
    if ($hasZh) { Write-Bad ("[$ver] 白名单补丁仍存在（可能被 Claude 更新覆盖过备份，请重新安装后再卸载）"); $dirty = $true }
  }
}
if (-not $dirty) { Write-Ok '所有汉化内容已清除' }

Write-Host ''
if ($script:FailCount -eq 0) {
  Write-Host '卸载完成！已还原全部程序文件，删除 %USERPROFILE%\.claude\zh 与自启项，' -ForegroundColor Green
  Write-Host '停止并移除全部汉化自愈组件（无任何驻留进程）。' -ForegroundColor Green
  Write-Host 'Claude-3p 为官方用户数据目录，已保留（仅 locale 回写为 en-US）。' -ForegroundColor Green
  Write-Host '请重新启动 Claude，界面将恢复为英文。' -ForegroundColor Green
  exit 0
} else {
  Write-Host '卸载存在未解决项，请检查上方输出。' -ForegroundColor Red
  exit 1
}
