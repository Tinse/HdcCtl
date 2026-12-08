# HdcCtl 实机调试辅助脚本（PowerShell 7）
# 用法：
#   .\phone.ps1 -Shot                      手机截图 -> .\shots\shot-<时间>.jpeg 并输出路径
#   .\phone.ps1 -Layout                    导出当前界面控件树（类型 | 文本 | bounds）
#   .\phone.ps1 -Tap '660 1400'             点击坐标
#   .\phone.ps1 -Text '660 1400 hello'      在坐标处输入文字
#   .\phone.ps1 -Key Back                   发送按键（Back/Home/Power...）
#   .\phone.ps1 -Hilog -Seconds 8          抓取 8 秒内 com.gtc.hdcctl 的 hilog（过滤 hdc 关键字）
#   .\phone.ps1 -Shell "bm dump -n com.gtc.hdcctl"
#   .\phone.ps1 -Shot -Device '127.0.0.1:5555'   指定模拟器或设备
param(
  [switch]$Shot,
  [switch]$Layout,
  [switch]$Hilog,
  [string]$Tap = '',
  [string]$Text = '',
  [string]$Key = '',
  [string]$Shell = '',
  [int]$Seconds = 8,
  [string]$Phone = '192.168.5.6',
  [int]$Port = 12345,
  [string]$Device = '',
  [string]$HdcPath = $env:HDC_PATH,
  [string]$DevEcoHome = $env:DEVECO_STUDIO_HOME,
  [string]$SdkHome = $env:DEVECO_SDK_HOME
)
$ErrorActionPreference = 'Stop'
$hdcCandidates = @($HdcPath)
if ($SdkHome) { $hdcCandidates += "$SdkHome\default\openharmony\toolchains\hdc.exe" }
if ($DevEcoHome) { $hdcCandidates += "$DevEcoHome\sdk\default\openharmony\toolchains\hdc.exe" }
$hdcOnPath = Get-Command hdc.exe -ErrorAction SilentlyContinue
if ($hdcOnPath) { $hdcCandidates += $hdcOnPath.Source }
$hdcCandidates += 'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe',
  'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe',
  'D:\Programs\DevEco\command-line-tools\sdk\default\openharmony\toolchains\hdc.exe'
$hdc = $hdcCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
if (-not $hdc) { throw '找不到 hdc.exe，请设置 PATH 或传入 -HdcPath / -DevEcoHome / -SdkHome。' }
$deviceArgs = @()
if ($Device) { $deviceArgs = @('-t', $Device) }
# 仅在显式传入网络设备参数时发起连接；默认沿用 hdc 已连接的设备。
if ($PSBoundParameters.ContainsKey('Phone') -or $PSBoundParameters.ContainsKey('Port')) {
  & $hdc tconn "${Phone}:$Port"
  if ($LASTEXITCODE -ne 0) { throw '连接设备失败' }
  if (-not $Device) { $deviceArgs = @('-t', "${Phone}:$Port") }
}
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$shots = Join-Path $root 'shots'
if (-not (Test-Path $shots)) { New-Item -ItemType Directory -Path $shots | Out-Null }

function Invoke-Hdc {
  & $hdc @deviceArgs @args
  if ($LASTEXITCODE -ne 0) { throw "hdc 命令失败（退出码 $LASTEXITCODE）" }
}
function Run { Invoke-Hdc shell @args }

if ($Tap) {
  $p = $Tap.Split(' '); Run uitest uiInput click $p[0] $p[1]
}
elseif ($Text) {
  $p = $Text.Split(' ', 3); Run uitest uiInput inputText $p[0] $p[1] $p[2]
}
elseif ($Key) {
  Run uitest uiInput keyEvent $Key
}
elseif ($Shell) {
  Run $Shell
}
elseif ($Shot) {
  $f = Join-Path $shots ("shot-{0}.jpeg" -f (Get-Date -Format 'HHmmss'))
  Run snapshot_display -f /data/local/tmp/hdcctl_shot.jpeg | Out-Null
  Invoke-Hdc file recv /data/local/tmp/hdcctl_shot.jpeg $f | Out-Null
  Write-Output $f
}
elseif ($Layout) {
  Run uitest dumpLayout -p /data/local/tmp/hdcctl_layout.json | Out-Null
  $tmp = Join-Path $env:TEMP 'hdcctl_layout.json'
  Invoke-Hdc file recv /data/local/tmp/hdcctl_layout.json $tmp | Out-Null
  $j = Get-Content $tmp -Raw
  $m = [regex]::Matches($j, '"attributes":\s*\{([^}]*)\}')
  foreach ($x in $m) {
    $v = $x.Groups[1].Value
    if ($v -match '"text":\s*"([^"]+)"') {
      $t = $Matches[1]
      $b = [regex]::Match($v, '"bounds":\s*"([^"]+)"').Groups[1].Value
      $ty = [regex]::Match($v, '"type":\s*"([^"]+)"').Groups[1].Value
      Write-Output "$ty | $t | $b"
    }
  }
}
elseif ($Hilog) {
  # 先清空 hilog 缓冲（-r），再抓取 Seconds 秒内 ArkTS console 输出（tag JSAPP）
  Run "hilog -r" | Out-Null
  Start-Sleep -Seconds $Seconds
  Run "hilog -x | grep -iE 'JSAPP|hdcctl|HdcClient' | tail -n 200"
}
