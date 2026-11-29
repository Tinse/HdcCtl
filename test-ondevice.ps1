# HdcCtl 实机自动化测试：通过 hdc uitest 驱动手机上的 HdcCtl，按控件文本定位并点击，读取 App 日志页判断结果。
# 用法：.\test-ondevice.ps1 [-Phone 192.168.5.6] [-Port 12345]
param(
  [string]$Phone = '192.168.5.6',
  [int]$Port = 12345,
  [string]$Bundle = 'com.gtc.hdcctl'
)
$hdc = 'D:\Programs\DevEco\command-line-tools\sdk\default\openharmony\toolchains\hdc.exe'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$layoutTmp = Join-Path $env:TEMP 'hdcctl_test_layout.json'
$script:fail = 0

function HdShell([string]$cmd) { & $hdc shell $cmd 2>&1 | Out-String }
function Tap([int]$x, [int]$y) { HdShell "uitest uiInput click $x $y" | Out-Null }
function Shot([string]$name) {
  $f = Join-Path $root ("shots\{0}-{1}.jpeg" -f $name, (Get-Date -Format 'HHmmss'))
  HdShell 'snapshot_display -f /data/local/tmp/hdcctl_shot.jpeg' | Out-Null
  & $hdc file recv /data/local/tmp/hdcctl_shot.jpeg $f | Out-Null
  Write-Output "screenshot: $f"
}
function Dump() {
  HdShell 'uitest dumpLayout -p /data/local/tmp/hdcctl_layout.json' | Out-Null
  & $hdc file recv /data/local/tmp/hdcctl_layout.json $layoutTmp | Out-Null
  return (Get-Content $layoutTmp -Raw | ConvertFrom-Json)
}
function Nodes($doc) {
  $out = New-Object System.Collections.ArrayList
  function Walk($n) {
    [void]$out.Add($n.attributes)
    foreach ($c in $n.children) { Walk $c }
  }
  Walk $doc
  return $out
}
function Center($a) {
  if ($a.bounds -match '\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]') {
    $cx = [int](([int]$Matches[1] + [int]$Matches[3]) / 2)
    $cy = [int](([int]$Matches[2] + [int]$Matches[4]) / 2)
    return @($cx, $cy)
  }
  return $null
}
# 按类型+文本找控件中心点（取第一个匹配）
function Find-Control([string]$type, [string]$text) {
  $doc = Dump
  foreach ($a in (Nodes $doc)) {
    if ($a.type -eq $type -and $a.text -eq $text -and $a.visible -ne 'false') {
      $c = Center $a
      if ($c) { return $c }
    }
  }
  return $null
}
function Tap-Control([string]$type, [string]$text) {
  $c = Find-Control $type $text
  if (-not $c) { Write-Output "  ! control not found: $type '$text'"; $script:fail++; return $false }
  Tap ([int]$c[0]) ([int]$c[1])
  return $true
}
function Log-Lines() {
  $doc = Dump
  $lines = foreach ($a in (Nodes $doc)) {
    if ($a.type -eq 'Text' -and $a.text -match '^\d\d:\d\d:\d\d\s') { ($a.text -replace '^\d\d:\d\d:\d\d\s+', '') }
  }
  return @($lines)
}
function Read-LogTail([int]$n = 12) {
  Tap-Control 'Text' '日志' | Out-Null
  Start-Sleep -Milliseconds 800
  HdShell 'uitest uiInput swipe 660 1500 660 400 2000' | Out-Null
  Start-Sleep -Milliseconds 500
  $all = Log-Lines
  return @($all | Select-Object -Last $n)
}
function Expect-Log([string]$pattern, [string]$label) {
  $tail = Read-LogTail 15
  $hit = $tail | Where-Object { $_ -match $pattern } | Select-Object -First 1
  if ($hit) { Write-Output ("  PASS  {0}: {1}" -f $label, $hit.Substring(0, [Math]::Min(110, $hit.Length))) }
  else { Write-Output ("  FAIL  {0}: no log matches /{1}/; tail: {2}" -f $label, $pattern, ($tail -join ' || ')); $script:fail++ }
}

Write-Output "== 1. 连接手机并拉起 HdcCtl =="
HdShell ("tconn {0}:{1}" -f $Phone, $Port) | Out-Null
HdShell "aa force-stop $Bundle" | Out-Null
HdShell "aa start -a EntryAbility -b $Bundle" | Out-Null
Start-Sleep -Seconds 2

Write-Output "== 2. 点击 连接 =="
if (Tap-Control 'Button' '连接') { Start-Sleep -Seconds 4 }
Expect-Log '状态: 已连接' '连接 + 鉴权'
Expect-Log '截屏 \d+×\d+' '自动截屏'

Write-Output "== 3. 截图 / UI树 / 前台 / 设备信息 =="
Tap-Control 'Text' '屏幕' | Out-Null
if (Tap-Control 'Button' '截图') { Start-Sleep -Seconds 3 }
Expect-Log '截屏 \d+×\d+\s+\d+KB\s+\d+ms' '手动截图'
Tap-Control 'Text' '屏幕' | Out-Null
if (Tap-Control 'Button' 'UI树') { Start-Sleep -Seconds 8 }
Expect-Log 'UI树 → \d+ 个节点' 'UI树'
Tap-Control 'Text' '屏幕' | Out-Null
if (Tap-Control 'Button' '前台') { Start-Sleep -Seconds 3 }
Expect-Log '前台应用 → com\.' '前台应用(解析成功；若手机同时在使用其他应用则为其包名)'
Tap-Control 'Text' '屏幕' | Out-Null
if (Tap-Control 'Button' '设备信息') { Start-Sleep -Seconds 3 }
Expect-Log '设备信息 → model=' '设备信息'

function Ensure-Connected {
  # 回到 HdcCtl；若未连接则点“连接”
  HdShell "aa start -a EntryAbility -b $Bundle" | Out-Null
  Start-Sleep -Seconds 2
  $doc = Dump
  $connected = $false
  foreach ($a in (Nodes $doc)) { if ($a.type -eq 'Text' -and $a.text -match '已连接') { $connected = $true } }
  if (-not $connected) {
    Write-Output "  (reconnect)"
    Tap-Control 'Button' '连接' | Out-Null
    Start-Sleep -Seconds 4
  }
  Tap-Control 'Text' '屏幕' | Out-Null
  Start-Sleep -Milliseconds 500
}

Write-Output "== 4. 按键 主页 / 返回 =="
Ensure-Connected
if (Tap-Control 'Button' '主页') { Start-Sleep -Seconds 3 }
Shot 'after-home'
Ensure-Connected
if (Tap-Control 'Button' '返回') { Start-Sleep -Seconds 3 }
Shot 'after-back'

Write-Output "== 5. 应用列表 / 启动计算器 / 停止 =="
Ensure-Connected
if (Tap-Control 'Button' '应用列表') { Start-Sleep -Seconds 4 }
Expect-Log '应用列表 → \d+ 个应用' '应用列表'
Ensure-Connected
if (Tap-Control 'Button' '启动') { Start-Sleep -Seconds 3 }
Shot 'after-start-calc'
Ensure-Connected
Expect-Log '启动 com\.huawei\.hmos\.calculator → start ability successfully' '启动应用'
Ensure-Connected
if (Tap-Control 'Button' '停止') { Start-Sleep -Seconds 2 }
Expect-Log '停止 com\.huawei\.hmos\.calculator' '停止应用'

Write-Output "== 6. 坐标点击（点自己界面上的“截图”按钮位置，验证注入） =="
Ensure-Connected
$c = Find-Control 'Button' '截图'
if ($c) {
  Tap ([int]$c[0]) ([int]$c[1]); Start-Sleep -Seconds 3
  Expect-Log '截屏 \d+×\d+\s+\d+KB' '注入点击触发截图'
}

Write-Output "== 7. 预览触摸映射（点预览中心 → 应只注入一次点击，不死循环） =="
Ensure-Connected
$img = Find-Control 'Image' ''
if ($img) {
  Tap ([int]$img[0]) ([int]$img[1])
  Start-Sleep -Seconds 6
  Ensure-Connected
  $tail = Read-LogTail 12
  $n = @($tail | Where-Object { $_ -match '^点击\(\d+,\d+\)' }).Count
  if ($n -eq 1) { Write-Output "  PASS  预览点击仅注入 1 次" }
  elseif ($n -eq 0) { Write-Output "  FAIL  预览点击未注入点击; tail: $($tail -join ' || ')"; $script:fail++ }
  else { Write-Output "  FAIL  预览点击注入了 $n 次（重入）; tail: $($tail -join ' || ')"; $script:fail++ }
} else { Write-Output "  ! preview image not found"; $script:fail++ }

Write-Output "== 8. 脚本：运行示例脚本（打开计算器算 1+2=） =="
Ensure-Connected
Tap-Control 'Text' '脚本' | Out-Null
Start-Sleep -Milliseconds 800
if (Tap-Control 'Button' '运行脚本') { Start-Sleep -Seconds 14 }
Shot 'after-script'
Ensure-Connected
Expect-Log '脚本结束' '脚本执行完成'
Expect-Log '\] start com\.huawei\.hmos\.calculator' '脚本 start 行'

Write-Output "== 结果 =="
if ($script:fail -eq 0) { Write-Output "ALL PASS" } else { Write-Output ("FAILED: {0}" -f $script:fail) }
