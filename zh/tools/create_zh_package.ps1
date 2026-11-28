# create_zh_package.ps1 —— 把槽位汉化后的包目录打包为自签 Developer 包并安装
param(
  [string]$SrcDir = (Join-Path $env:TEMP 'claude-zh-pkg-src'),
  [string]$OutMsix = (Join-Path $env:TEMP 'claude-zh.msix')
)
$ErrorActionPreference = 'Stop'
$CERT_SUBJECT = 'CN=ClaudeZhDev'

function Find-SdkTool([string]$name) {
  $cmd = Get-Command $name -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $pf86 = ${env:ProgramFiles(x86)}
  if ($pf86) {
    $kitsBin = Join-Path $pf86 'Windows Kits\10\bin'
    if (Test-Path $kitsBin) {
      $hit = Get-ChildItem $kitsBin -Recurse -Filter $name -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match '\\x64\\' } |
        Sort-Object FullName -Descending |
        Select-Object -First 1
      if ($hit) { return $hit.FullName }
    }
    $ack = Join-Path $pf86 ("Windows Kits\10\App Certification Kit\$name")
    if (Test-Path $ack) { return $ack }
  }
  return $null
}

$MAKEAPPX = Find-SdkTool 'makeappx.exe'
$SIGNTOOL = Find-SdkTool 'signtool.exe'
if (-not $MAKEAPPX -or -not $SIGNTOOL) {
  throw "未找到 Windows SDK 工具 (makeappx.exe / signtool.exe)。Store 版重打包自签需要安装 Windows 10/11 SDK。"
}
if (-not (Test-Path (Join-Path $SrcDir 'AppxManifest.xml'))) {
  throw "打包源目录无效（缺少 AppxManifest.xml）: $SrcDir"
}

Write-Host '[1/6] 检查开发者模式...'
$amu = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock'
$curDev = $null
if (Test-Path $amu) { $curDev = (Get-ItemProperty -Path $amu -Name AllowDevelopmentWithoutDevLicense -ErrorAction SilentlyContinue).AllowDevelopmentWithoutDevLicense }
if ($curDev -ne 1) {
  if (-not (Test-Path $amu)) { New-Item -Path $amu -Force | Out-Null }
  Set-ItemProperty -Path $amu -Name AllowDevelopmentWithoutDevLicense -Value 1 -Type DWord
}
Write-Host '  已就绪'

Write-Host '[2/6] 清理原包签名元数据并改写 AppxManifest...'
foreach ($junk in @('AppxBlockMap.xml', 'AppxSignature.p7x', 'CodeIntegrity.cat', 'microsoft.system.package.metadata')) {
  $jp = Join-Path $SrcDir $junk
  if (Test-Path $jp) { Remove-Item $jp -Recurse -Force -ErrorAction SilentlyContinue }
}
Get-ChildItem $SrcDir -Recurse -Filter '*.slotbak.json' -Force -ErrorAction SilentlyContinue |
  Remove-Item -Force -ErrorAction SilentlyContinue

$mPath = Join-Path $SrcDir 'AppxManifest.xml'
[xml]$m = Get-Content $mPath -Encoding UTF8 -Raw
$ns = New-Object System.Xml.XmlNamespaceManager($m.NameTable)
$ns.AddNamespace('p', 'http://schemas.microsoft.com/appx/manifest/foundation/windows10')
$ns.AddNamespace('uap5', 'http://schemas.microsoft.com/appx/manifest/uap/windows10/5')
$ns.AddNamespace('desktop6', 'http://schemas.microsoft.com/appx/manifest/desktop/windows10/6')
$ns.AddNamespace('uap3', 'http://schemas.microsoft.com/appx/manifest/uap/windows10/3')
$id = $m.SelectSingleNode('//p:Identity', $ns)
$id.SetAttribute('Name', 'ClaudeZhDesktop')
$id.SetAttribute('Publisher', $CERT_SUBJECT)
$dn = $m.SelectSingleNode('//p:Properties/p:DisplayName', $ns); if ($dn) { $dn.InnerText = 'Claude' }
$pdn = $m.SelectSingleNode('//p:Properties/p:PublisherDisplayName', $ns); if ($pdn) { $pdn.InnerText = 'Claude 中文版（本地汉化）' }
foreach ($ve in @($m.GetElementsByTagName('uap:VisualElements'))) {
  $ve.SetAttribute('DisplayName', 'Claude')
}
foreach ($svc in @($m.GetElementsByTagName('desktop6:Service'))) { $svc.SetAttribute('Name', 'CoworkVMServiceZh') }
foreach ($st in @($m.GetElementsByTagName('desktop:StartupTask'))) {
  $st.SetAttribute('TaskId', 'ClaudeZhStartup'); $st.SetAttribute('DisplayName', 'Claude 中文版')
}
foreach ($al in @($m.GetElementsByTagName('uap5:ExecutionAlias'))) {
  $cur = $al.GetAttribute('Alias'); if ($cur) { $al.SetAttribute('Alias', ($cur -replace '\.exe$', '-zh.exe')) }
}
$protoNodes = @($m.GetElementsByTagName('uap3:Protocol'))
foreach ($proto in $protoNodes) {
  $ext = $proto.ParentNode
  if ($ext -and $ext.ParentNode) { [void]$ext.ParentNode.RemoveChild($ext) }
}
$m.Save($mPath)
Write-Host "  Identity=ClaudeZhDesktop / Version=$($id.GetAttribute('Version')) / Publisher=$CERT_SUBJECT"

Write-Host '[3/6] 准备自签证书...'
$existing = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq $CERT_SUBJECT -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
if (-not $existing) {
  $pwd = ConvertTo-SecureString -String 'claudezh' -Force -AsPlainText
  $tmpPfx = Join-Path $env:TEMP 'claudezh.pfx'
  $cert = New-SelfSignedCertificate -Type Custom -Subject $CERT_SUBJECT -KeyUsage DigitalSignature -FriendlyName 'Claude ZH Dev Sign' -CertStoreLocation 'Cert:\LocalMachine\My' -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.3', '2.5.29.19={text}')
  Export-PfxCertificate -Cert $cert -FilePath $tmpPfx -Password $pwd | Out-Null
  Import-PfxCertificate -FilePath $tmpPfx -Password $pwd -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
  Import-PfxCertificate -FilePath $tmpPfx -Password $pwd -CertStoreLocation Cert:\LocalMachine\TrustedPublisher | Out-Null
  Remove-Item $tmpPfx -Force -ErrorAction SilentlyContinue
  Write-Host '  证书已生成并受信'
} else { Write-Host '  证书已存在' }

$signCert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq $CERT_SUBJECT -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
if (-not $signCert) { throw '签名证书未找到' }
$appExe = Join-Path $SrcDir 'app\Claude.exe'
if (Test-Path $appExe) {
  $exeSignOut = & $SIGNTOOL sign /fd SHA256 /sm /sha1 $signCert.Thumbprint $appExe 2>&1
  if ($LASTEXITCODE -ne 0) { throw "signtool 重签 Claude.exe 失败: $($exeSignOut -join "`n")" }
}

Write-Host '[4/6] makeappx pack（无压缩快速打包）...'
if (Test-Path $OutMsix) { Remove-Item $OutMsix -Force }
$packOut = & $MAKEAPPX pack /d $SrcDir /p $OutMsix /nv /nc /o 2>&1
$packOut | Select-Object -Last 2
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $OutMsix)) { throw "makeappx pack 失败: $($packOut -join "`n")" }
Write-Host "  产物 $((Get-Item $OutMsix).Length) 字节"

Write-Host '[5/6] signtool sign...'
$signOut = & $SIGNTOOL sign /fd SHA256 /sm /sha1 $signCert.Thumbprint $OutMsix 2>&1
$signOut | Select-Object -Last 2
if ($LASTEXITCODE -ne 0) { throw "signtool sign 失败: $($signOut -join "`n")" }

Write-Host '[6/6] 安装汉化包 ClaudeZhDesktop...'
Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^claude' } | ForEach-Object { try { Stop-Process -Id $_.Id -Force } catch { } }
Start-Sleep -Seconds 2
foreach ($prev in @(Get-AppxPackage -Name 'ClaudeZhDesktop' -AllUsers -ErrorAction SilentlyContinue)) {
  Remove-AppxPackage -Package $prev.PackageFullName -ErrorAction SilentlyContinue
}
$prevUser = Get-AppxPackage -Name 'ClaudeZhDesktop' -ErrorAction SilentlyContinue
if ($prevUser) { Remove-AppxPackage -Package $prevUser.PackageFullName; Start-Sleep -Seconds 1 }
Add-AppxPackage -Path $OutMsix -ForceApplicationShutdown
$installed = Get-AppxPackage -Name 'ClaudeZhDesktop' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $installed) { throw 'Add-AppxPackage 安装 ClaudeZhDesktop 失败' }
Write-Host "  已安装: $($installed.PackageFullName)"
$aumid = (Get-StartApps | Where-Object { $_.AppID -like "$($installed.PackageFamilyName)!*" } | Select-Object -First 1).AppID
if (-not $aumid) { $aumid = "$($installed.PackageFamilyName)!Claude" }
Write-Host "AUMID=$aumid"
# 接管桌面「Claude.lnk」为原生 Store AppLink（保持默认图标与名称，备份原快捷方式以便卸载还原）
try {
  $deskDir = [Environment]::GetFolderPath('Desktop')
  $origLnk = Join-Path $deskDir 'Claude.lnk'
  $zhLnk   = Join-Path $deskDir 'Claude 中文版.lnk'
  $lnkBak  = Join-Path $env:USERPROFILE '.claude\zh\backup\Claude.lnk.bak'
  if (Test-Path $origLnk) {
    $rawLnk = [System.IO.File]::ReadAllBytes($origLnk)
    $txt16  = [System.Text.Encoding]::Unicode.GetString($rawLnk)
    $txt8   = [System.Text.Encoding]::ASCII.GetString($rawLnk)
    if (($txt16 -notmatch 'ClaudeZhDesktop') -and ($txt8 -notmatch 'ClaudeZhDesktop') -and -not (Test-Path $lnkBak)) {
      $bakDir = Split-Path $lnkBak -Parent
      if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Force -Path $bakDir | Out-Null }
      Copy-Item $origLnk $lnkBak -Force
    }
    if (Test-Path $zhLnk) { Remove-Item $zhLnk -Force -ErrorAction SilentlyContinue }
  }
  if (-not ('NativeAppLink' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

public class NativeAppLink {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = true)]
    private static extern int SHParseDisplayName(string pszName, IntPtr pbc, out IntPtr ppidl, uint sfgaoIn, out uint psfgaoOut);
    [DllImport("shell32.dll")]
    private static extern void ILFree(IntPtr pidl);
    [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
    private class ShellLink {}
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214F9-0000-0000-C000-000000000046")]
    private interface IShellLinkW {
        void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder pszFile, int cchMaxPath, IntPtr pfd, uint fFlags);
        void GetIDList(out IntPtr ppidl);
        void SetIDList(IntPtr pidl);
        void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder pszName, int cchMaxName);
        void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder pszDir, int cchMaxPath);
        void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string pszDir);
        void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder pszArgs, int cchMaxPath);
        void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string pszArgs);
        void GetHotkey(out ushort pwHotkey);
        void SetHotkey(ushort wHotkey);
        void GetShowCmd(out int piShowCmd);
        void SetShowCmd(int iShowCmd);
        void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder pszIconPath, int cchIconPath, out int piIcon);
        void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string pszIconPath, int iIcon);
        void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string pszPathRel, uint dwReserved);
        void Resolve(IntPtr hwnd, uint fFlags);
        void SetPath([MarshalAs(UnmanagedType.LPWStr)] string pszFile);
    }
    public static void Create(string aumid, string lnkPath) {
        IntPtr pidl = IntPtr.Zero;
        uint attrs;
        int hr = SHParseDisplayName(@"shell:AppsFolder\" + aumid, IntPtr.Zero, out pidl, 0, out attrs);
        if (hr != 0 || pidl == IntPtr.Zero) throw new COMException("SHParseDisplayName failed: " + aumid, hr);
        try {
            var sl = (IShellLinkW)new ShellLink();
            sl.SetIDList(pidl);
            ((IPersistFile)sl).Save(lnkPath, true);
        } finally {
            ILFree(pidl);
        }
    }
}
"@
  }
  if (Test-Path $origLnk) { Remove-Item $origLnk -Force -ErrorAction SilentlyContinue }
  [NativeAppLink]::Create($aumid, $origLnk)
  Write-Host "  已保持默认图标并将桌面快捷方式指向中文版: $origLnk"
} catch {
  Write-Host "  [提示] 更新桌面快捷方式失败: $($_.Exception.Message)" -ForegroundColor Yellow
}
Write-Host 'ALL_DONE'
