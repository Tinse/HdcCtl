# HdcCtl 一键构建 / 签名 / 安装脚本（PowerShell 7）
# 用法：
#   .\build.ps1                 仅构建（输出 entry-default-unsigned.hap）
#   .\build.ps1 -Sign           构建并用 signing\hdcctl.cer + hdcctl.p7b 签名
#   .\build.ps1 -Install        签名后通过 hdc 安装到手机（需先 hdc tconn <手机IP:端口> 或 USB 连接）
param(
  [switch]$Sign,
  [switch]$Install,
  [string]$Phone = '192.168.5.6',
  [int]$Port = 0
)

$ErrorActionPreference = 'Stop'
$root   = Split-Path -Parent $MyInvocation.MyCommand.Path
$clt    = 'D:\Programs\DevEco\command-line-tools'
$java   = 'D:\Program Files\Java\jdk-21'
$env:DEVECO_SDK_HOME = "$clt\sdk"
$env:JAVA_HOME = $java
$env:PATH = "$java\bin;$clt\tool\node;C:\Windows\System32;$clt\bin;$clt\sdk\default\openharmony\toolchains;" + $env:PATH

if ($Port -gt 0) {
  Write-Host ">> hdc tconn ${Phone}:$Port"
  & "$clt\sdk\default\openharmony\toolchains\hdc.exe" tconn "${Phone}:$Port"
}

Push-Location $root
try {
  Write-Host '>> hvigorw assembleHap'
  & "$clt\bin\hvigorw.bat" assembleHap --mode module -p product=default --no-daemon
  if ($LASTEXITCODE -ne 0) { throw "hvigor 构建失败" }

  $unsigned = Join-Path $root 'entry\build\default\outputs\default\entry-default-unsigned.hap'
  $signed   = Join-Path $root 'HdcCtl-signed.hap'
  if ($Sign -or $Install) {
    $cer = Join-Path $root 'signing\hdcctl_debug.cer'
    $p7b = Join-Path $root 'signing\hdcctl_debug_profile.p7b'
    $p12 = Join-Path $root 'signing\hdcctl.p12'
    foreach ($f in @($cer, $p7b, $p12)) { if (-not (Test-Path $f)) { throw "缺少签名材料 $f" } }
    Write-Host '>> hap-sign-tool sign-app'
    $jar = "$clt\sdk\default\openharmony\toolchains\lib\hap-sign-tool.jar"
    & java -jar $jar sign-app -mode localSign -keyAlias hdcctl -keyPwd HdcCtl123456 -appCertFile $cer `
      -profileFile $p7b -inFile $unsigned -signAlg SHA256withECDSA -keystoreFile $p12 `
      -keystorePwd HdcCtl123456 -outFile $signed -signCode 1
    if ($LASTEXITCODE -ne 0) { throw "签名失败" }
    Write-Host ">> 已签名: $signed"
  }
  if ($Install) {
    Write-Host ">> hdc install"
    & "$clt\sdk\default\openharmony\toolchains\hdc.exe" install -r $signed
    if ($LASTEXITCODE -ne 0) { throw "安装失败" }
    & "$clt\sdk\default\openharmony\toolchains\hdc.exe" shell aa start -a EntryAbility -b com.gtc.hdcctl
  }
} finally {
  Pop-Location
}
