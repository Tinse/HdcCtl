# HdcCtl 一键构建 / 签名 / 安装脚本（PowerShell 7）
# 用法：
#   .\build.ps1                 仅构建（输出 entry-default-unsigned.hap）
#   .\build.ps1 -Sign           构建并用 signing\hdcctl.cer + hdcctl.p7b 签名
#   .\build.ps1 -Install        签名后通过 hdc 安装到手机（需先 hdc tconn <手机IP:端口> 或 USB 连接）
#   .\build.ps1 -Install -Device '127.0.0.1:5555'   指定模拟器或设备
#   .\build.ps1 -Install -Unsigned -Device '127.0.0.1:5555'   模拟器安装未签名包
#   .\build.ps1 -DevEcoHome 'D:\Program Files\Huawei\DevEco Studio'
param(
  [switch]$Sign,
  [switch]$Install,
  [switch]$Unsigned,
  [string]$Phone = '192.168.5.6',
  [int]$Port = 0,
  [string]$Device = '',
  [string]$DevEcoHome = $env:DEVECO_STUDIO_HOME,
  [string]$SdkHome = $env:DEVECO_SDK_HOME,
  [string]$JavaHome = $env:JAVA_HOME
)

$ErrorActionPreference = 'Stop'
if ($Sign -and $Unsigned) { throw '-Sign 与 -Unsigned 不能同时使用。' }
$root   = Split-Path -Parent $MyInvocation.MyCommand.Path
function Find-Tool([string[]]$Candidates, [string]$Description) {
  foreach ($candidate in $Candidates) {
    if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
      return (Resolve-Path -LiteralPath $candidate).Path
    }
  }
  throw "找不到 $Description，请通过 -DevEcoHome / -SdkHome / -JavaHome 指定工具路径。"
}
function Assert-HdcInstallSuccess([string]$Output, [int]$ExitCode) {
  # hdc can exit 0 while the bundle manager reports a failed installation.
  if ($ExitCode -ne 0 -or $Output -match '(?i)failed to install|\[fail\]|\berror\s*:' -or
      $Output -notmatch '(?i)install bundle successfully') {
    throw '安装失败或未得到成功确认；不会启动设备上的旧版本。'
  }
}
function Assert-HdcConnectSuccess([string]$Output, [int]$ExitCode) {
  if ($ExitCode -ne 0 -or $Output -match '(?i)\[fail\]|\berror\s*:' -or
      $Output -notmatch '(?i)connect ok|target is connected') {
    throw '连接失败或未得到成功确认。'
  }
}

$hvigorOnPath = Get-Command hvigorw.bat -ErrorAction SilentlyContinue
$hvigorCandidates = @()
if ($DevEcoHome) {
  $hvigorCandidates += "$DevEcoHome\tools\hvigor\bin\hvigorw.bat", "$DevEcoHome\bin\hvigorw.bat"
}
if ($hvigorOnPath) { $hvigorCandidates += $hvigorOnPath.Source }
$hvigorCandidates += 'D:\Program Files\Huawei\DevEco Studio\tools\hvigor\bin\hvigorw.bat',
  'C:\Program Files\Huawei\DevEco Studio\tools\hvigor\bin\hvigorw.bat',
  'D:\Programs\DevEco\command-line-tools\bin\hvigorw.bat'
$hvigor = Find-Tool $hvigorCandidates 'hvigorw.bat'
# Studio: tools/hvigor/bin/hvigorw.bat；独立命令行工具: bin/hvigorw.bat。
$toolRoot = Split-Path (Split-Path $hvigor -Parent) -Parent
if ((Split-Path $toolRoot -Leaf) -eq 'hvigor') {
  $toolRoot = Split-Path (Split-Path $toolRoot -Parent) -Parent
}
if (-not $SdkHome) { $SdkHome = Join-Path $toolRoot 'sdk' }
$hdc = Find-Tool @("$SdkHome\default\openharmony\toolchains\hdc.exe") 'SDK hdc.exe'
$javaCandidates = @()
if ($JavaHome) { $javaCandidates += "$JavaHome\bin\java.exe" }
$javaCandidates += "$toolRoot\jbr\bin\java.exe"
$javaOnPath = Get-Command java.exe -ErrorAction SilentlyContinue
if ($javaOnPath) { $javaCandidates += $javaOnPath.Source }
$javaExe = Find-Tool $javaCandidates 'Java'
$env:DEVECO_SDK_HOME = $SdkHome
$env:JAVA_HOME = Split-Path (Split-Path $javaExe -Parent) -Parent
$env:PATH = "$(Split-Path $javaExe -Parent);$toolRoot\tools\node;$toolRoot\tool\node;$(Split-Path $hdc -Parent);" + $env:PATH
$deviceArgs = @()
if ($Device) { $deviceArgs = @('-t', $Device) }

if ($Port -gt 0) {
  Write-Host ">> hdc tconn ${Phone}:$Port"
  $connectOutput = @(& $hdc tconn "${Phone}:$Port" 2>&1)
  $connectExitCode = $LASTEXITCODE
  $connectOutput | ForEach-Object { Write-Host $_ }
  Assert-HdcConnectSuccess ($connectOutput -join "`n") $connectExitCode
  if (-not $Device) { $deviceArgs = @('-t', "${Phone}:$Port") }
}

Push-Location $root
try {
  Write-Host '>> hvigorw assembleHap'
  & $hvigor assembleHap --mode module -p product=default --no-daemon
  if ($LASTEXITCODE -ne 0) { throw "hvigor 构建失败" }

  $unsignedHap = Join-Path $root 'entry\build\default\outputs\default\entry-default-unsigned.hap'
  $pythonExe = (Get-Command python.exe -ErrorAction Stop).Source
  & $pythonExe (Join-Path $root 'tools\verify-native-hap.py') $unsignedHap
  if ($LASTEXITCODE -ne 0) { throw 'HAP 原生运行时检查失败，已停止签名和安装。' }
  $signed   = Join-Path $root 'HdcCtl-signed.hap'
  if ($Sign -or ($Install -and -not $Unsigned)) {
    $cer = Join-Path $root 'signing\hdcctl_debug.cer'
    $p7b = Join-Path $root 'signing\hdcctl_debug_profile.p7b'
    $p12 = Join-Path $root 'signing\hdcctl.p12'
    foreach ($f in @($cer, $p7b, $p12)) { if (-not (Test-Path $f)) { throw "缺少签名材料 $f" } }
    Write-Host '>> hap-sign-tool sign-app'
    $jar = Find-Tool @("$SdkHome\default\openharmony\toolchains\lib\hap-sign-tool.jar") 'hap-sign-tool.jar'
    & $javaExe -jar $jar sign-app -mode localSign -keyAlias hdcctl -keyPwd HdcCtl123456 -appCertFile $cer `
      -profileFile $p7b -inFile $unsignedHap -signAlg SHA256withECDSA -keystoreFile $p12 `
      -keystorePwd HdcCtl123456 -outFile $signed -signCode 1
    if ($LASTEXITCODE -ne 0) { throw "签名失败" }
    Write-Host ">> 已签名: $signed"
  }
  if ($Install) {
    $installHap = if ($Unsigned) { $unsignedHap } else { $signed }
    Write-Host ">> hdc install"
    $installOutput = @(& $hdc @deviceArgs install -r $installHap 2>&1)
    $installExitCode = $LASTEXITCODE
    $installOutput | ForEach-Object { Write-Host $_ }
    Assert-HdcInstallSuccess ($installOutput -join "`n") $installExitCode
    & $hdc @deviceArgs shell aa start -a EntryAbility -b com.gtc.hdcctl
    if ($LASTEXITCODE -ne 0) { throw '启动应用失败' }
  }
} finally {
  Pop-Location
}
