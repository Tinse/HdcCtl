# HdcCtl MCP 实机测试：驱动手机上的 HdcCtl 启动 MCP 服务，读取配对码，然后从电脑端按 MCP Streamable HTTP 协议调用各工具。
# 用法：.\test-mcp.ps1 [-Phone 192.168.5.6] [-Port 12345] [-McpPort 8899]
param(
  [string]$Phone = '192.168.5.6',
  [int]$Port = 12345,
  [int]$McpPort = 8899,
  [string]$Bundle = 'com.gtc.hdcctl'
)
$hdc = 'D:\Programs\DevEco\command-line-tools\sdk\default\openharmony\toolchains\hdc.exe'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$layoutTmp = Join-Path $env:TEMP 'hdcctl_mcp_layout.json'
$script:fail = 0
$script:pass = 0

function HdShell([string]$cmd) { & $hdc shell $cmd 2>&1 | Out-String }
# 亮屏 + 上滑解锁（无锁屏密码）+ 保持常亮，避免测试中途锁屏
function Wake() {
  HdShell 'power-shell wakeup' | Out-Null
  HdShell 'power-shell setmode 602' | Out-Null
  Start-Sleep -Milliseconds 600
  HdShell 'uitest uiInput swipe 658 2400 658 700 300' | Out-Null
  Start-Sleep -Milliseconds 800
}
function Tap([int]$x, [int]$y) { HdShell "uitest uiInput click $x $y" | Out-Null }
function Dump() {
  HdShell 'uitest dumpLayout -p /data/local/tmp/hdcctl_layout.json' | Out-Null
  & $hdc file recv /data/local/tmp/hdcctl_layout.json $layoutTmp | Out-Null
  return (Get-Content $layoutTmp -Raw | ConvertFrom-Json)
}
function Nodes($doc) {
  $out = New-Object System.Collections.ArrayList
  function Walk($n) { [void]$out.Add($n.attributes); foreach ($c in $n.children) { Walk $c } }
  Walk $doc
  return $out
}
function Center($a) {
  if ($a.bounds -match '\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]') {
    return @([int](([int]$Matches[1] + [int]$Matches[3]) / 2), [int](([int]$Matches[2] + [int]$Matches[4]) / 2))
  }
  return $null
}
function Find-Control([string]$type, [string]$text) {
  foreach ($a in (Nodes (Dump))) {
    if ($a.type -eq $type -and $a.text -eq $text -and $a.visible -ne 'false') { $c = Center $a; if ($c) { return $c } }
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
  $lines = foreach ($a in (Nodes (Dump))) {
    if ($a.type -eq 'Text' -and $a.text -match '^\d\d:\d\d:\d\d\s') { ($a.text -replace '^\d\d:\d\d:\d\d\s+', '') }
  }
  return @($lines)
}
function Expect-Log([string]$pattern, [string]$label) {
  Tap-Control 'Text' '日志' | Out-Null
  Start-Sleep -Milliseconds 800
  HdShell 'uitest uiInput swipe 660 1500 660 400 2000' | Out-Null
  Start-Sleep -Milliseconds 400
  $tail = @(Log-Lines | Select-Object -Last 15)
  $hit = $tail | Where-Object { $_ -match $pattern } | Select-Object -First 1
  if ($hit) { Write-Output ("  PASS  {0}: {1}" -f $label, $hit.Substring(0, [Math]::Min(120, $hit.Length))); $script:pass++ }
  else { Write-Output ("  FAIL  {0}: no log matches /{1}/; tail: {2}" -f $label, $pattern, ($tail -join ' || ')); $script:fail++ }
}
function Check([bool]$ok, [string]$label, [string]$detail = '') {
  if ($ok) { Write-Output ("  PASS  {0}{1}" -f $label, $(if ($detail) { ": $detail" } else { '' })); $script:pass++ }
  else { Write-Output ("  FAIL  {0}{1}" -f $label, $(if ($detail) { ": $detail" } else { '' })); $script:fail++ }
}

# ---- MCP 客户端（JSON-RPC over POST /mcp）----
$script:sessionId = ''
function Mcp-Post([string]$json, [string]$auth = 'bearer') {
  $h = @{ 'Accept' = 'application/json, text/event-stream'; 'Content-Type' = 'application/json' }
  if ($auth -eq 'bearer') { $h['Authorization'] = "Bearer $script:code" }
  if ($script:sessionId) { $h['Mcp-Session-Id'] = $script:sessionId }
  $r = Invoke-WebRequest -Uri "http://${Phone}:${McpPort}/mcp" -Method Post -Headers $h -Body $json -SkipHttpErrorCheck -TimeoutSec 90
  return $r
}
function Rpc([string]$method, $params, [int]$id) {
  $body = @{ jsonrpc = '2.0'; id = $id; method = $method }
  if ($null -ne $params) { $body['params'] = $params }
  $r = Mcp-Post ($body | ConvertTo-Json -Compress -Depth 6)
  if ($r.StatusCode -ne 200) { throw "HTTP $($r.StatusCode) for $method : $($r.Content)" }
  return ($r.Content | ConvertFrom-Json)
}
function Call([string]$name, $arguments) {
  $resp = Rpc 'tools/call' @{ name = $name; arguments = $arguments } ([int](Get-Random -Minimum 100 -Maximum 99999))
  return $resp.result
}
function Text-Of($result) { return (($result.content | Where-Object { $_.type -eq 'text' } | Select-Object -First 1).text) }
function Save-Image($result, [string]$name) {
  $img = $result.content | Where-Object { $_.type -eq 'image' } | Select-Object -First 1
  if (-not $img) { return $null }
  $f = Join-Path $root ("shots\mcp-{0}-{1}.jpeg" -f $name, (Get-Date -Format 'HHmmss'))
  [IO.File]::WriteAllBytes($f, [Convert]::FromBase64String($img.data))
  return $f
}

Write-Output "== 1. 拉起 HdcCtl 并连接 hdc =="
Wake
HdShell ("tconn {0}:{1}" -f $Phone, $Port) | Out-Null
HdShell "aa force-stop $Bundle" | Out-Null
HdShell "aa start -a EntryAbility -b $Bundle" | Out-Null
Start-Sleep -Seconds 2
if (Tap-Control 'Button' '连接') { Start-Sleep -Seconds 4 }
Expect-Log '状态: 已连接' 'hdc 连接 + 鉴权'

Write-Output "== 2. 启动 MCP 服务 =="
Tap-Control 'Text' 'MCP' | Out-Null
Start-Sleep -Milliseconds 800
if (Tap-Control 'Button' '启动服务') { Start-Sleep -Seconds 3 }
Expect-Log 'MCP 服务已启动 http://' 'MCP 服务启动'
$tail = @(Log-Lines | Select-Object -Last 12)
Check (-not [bool]($tail | Where-Object { $_ -match '后台保活失败' })) '后台保活(长时任务)启动'
Check (-not [bool]($tail | Where-Object { $_ -match 'MCP 启动失败' })) '无启动失败日志'

# 读取配对码：MCP 页里 6 位数字的 Text
Tap-Control 'Text' 'MCP' | Out-Null
Start-Sleep -Milliseconds 800
$doc = Dump
$script:code = $null
foreach ($a in (Nodes $doc)) { if ($a.type -eq 'Text' -and $a.text -match '^\d{6}$') { $script:code = $a.text; break } }
Check ($null -ne $script:code) '读取配对码' $script:code
$url = $null
foreach ($a in (Nodes $doc)) { if ($a.type -eq 'Text' -and $a.text -match '^http://\d+\.\d+') { $url = $a.text; break } }
Check ($null -ne $url) '端点 URL 显示' $url
if (-not $script:code) { Write-Output "无法读取配对码，终止"; exit 1 }

Write-Output "== 3. 手机本机自测 =="
if (Tap-Control 'Button' '本机自测') { Start-Sleep -Seconds 6 }
Expect-Log 'MCP 自测: HTTP 200 server=HdcCtl tools=\d+' '本机自测(initialize/tools/list/device_info)'
Tap-Control 'Text' 'MCP' | Out-Null   # Expect-Log 停在日志页，切回 MCP 页
Start-Sleep -Milliseconds 800

Write-Output "== 4. 电脑端协议测试 =="
$h0 = @{ Authorization = 'Bearer 000000' }
$r = Invoke-WebRequest -Uri "http://${Phone}:${McpPort}/health" -Headers $h0 -SkipHttpErrorCheck -TimeoutSec 20
Check ($r.StatusCode -eq 401) '错误配对码 → 401' "HTTP $($r.StatusCode)"
$r = Invoke-WebRequest -Uri "http://${Phone}:${McpPort}/health?token=$script:code" -SkipHttpErrorCheck -TimeoutSec 20
$j = $r.Content | ConvertFrom-Json
Check ($r.StatusCode -eq 200 -and $j.ok -and $j.tools -ge 30) 'GET /health?token= → ok' "ip=$($j.ip) url=$($j.url) bg=$($j.background) tools=$($j.tools)"
$r = Invoke-WebRequest -Uri "http://${Phone}:${McpPort}/" -SkipHttpErrorCheck -TimeoutSec 20
Check ($r.StatusCode -eq 200 -and $r.Content -match 'HdcCtl MCP Server' -and -not ($r.Content -match $script:code)) 'GET / 首页不泄露配对码' "HTTP $($r.StatusCode)"

$init = Rpc 'initialize' @{ protocolVersion = '2025-06-18'; capabilities = @{}; clientInfo = @{ name = 'ps-test'; version = '1.0' } } 1
Check ($init.result.serverInfo.name -eq 'HdcCtl' -and $init.result.protocolVersion -eq '2025-06-18') 'initialize' "server=$($init.result.serverInfo.name) ver=$($init.result.protocolVersion)"
$hdr = Mcp-Post '{"jsonrpc":"2.0","method":"notifications/initialized"}'
Check ($hdr.StatusCode -eq 202) 'notifications/initialized → 202' "HTTP $($hdr.StatusCode)"
$tl = Rpc 'tools/list' $null 2
$names = @($tl.result.tools | ForEach-Object { $_.name })
Check ($names.Count -eq $j.tools -and $names.Count -ge 30) "tools/list $(
$names.Count) 个工具（与 /health 一致）" ($names -join ',')
$want = @('hilog','get_param','list_processes','wake_up','lock_screen','screen_timeout','drag','fling','tap_text','wait_for_text','clipboard_set','clipboard_get','app_info','clear_app_data','install_app','uninstall_app','list_dir','read_file','write_file','delete_file','file_stat','current_app','run_script','shell')
$missing = @($want | Where-Object { $names -notcontains $_ })
Check ($missing.Count -eq 0) 'hdc 全功能面工具齐全' $(if ($missing) { "缺: $($missing -join ',')" } else { '22/22' })
$ping = Rpc 'ping' $null 3
Check ($null -ne $ping.result) 'ping' ''

Write-Output "== 5. 工具调用 =="
$di = Call 'device_info' @{}
$t = Text-Of $di
Check ($t -match 'model=PLR-AL50' -and $t -match 'screen=\d+x\d+') 'device_info' (($t -split "`n")[0..1] -join ' | ')
$sh = Call 'shell' @{ command = 'param get const.product.model' }
Check ((Text-Of $sh).Trim() -eq 'PLR-AL50') 'shell param get const.product.model' (Text-Of $sh).Trim()
$apps = Call 'list_apps' @{ filter = 'gtc' }
Check ((Text-Of $apps) -match 'com\.gtc\.hdcctl') 'list_apps filter=gtc' ((Text-Of $apps) -split "`n")[0]
$w = Call 'wait' @{ ms = 100 }
Check ((Text-Of $w) -eq 'waited 100ms') 'wait' (Text-Of $w)
$bad = Call 'no_such_tool' @{}
Check ($bad.isError -eq $true) '未知工具 → isError' ((Text-Of $bad).Substring(0, 40))

$shot = Call 'screenshot' @{}
$f1 = Save-Image $shot 'screen'
Check ($null -ne $f1 -and (Text-Of $shot) -match '截屏 1316×2832 JPEG \d+KB') 'screenshot(全尺寸 JPEG image 块)' ("$(Text-Of $shot) -> $f1")
$shot2 = Call 'screenshot' @{ scale = 0.5 }
$f2 = Save-Image $shot2 'half'
Check ($null -ne $f2) 'screenshot scale=0.5' (Text-Of $shot2)
$tree = Call 'get_ui_tree' @{ filter = 'MCP' }
$tt = Text-Of $tree
Check ($tt -match '\d+ 个节点' -and $tt -match 'c=\(\d+,\d+\)') 'get_ui_tree filter=MCP' (($tt -split "`n")[0..2] -join ' | ')

Write-Output "== 5b. hdc 全功能面：日志/参数/进程/电源 =="
$hl = Call 'hilog' @{ lines = 30; level = 'E'; type = 'app' }
Check ((Text-Of $hl) -notmatch '失败' -and (Text-Of $hl) -notmatch 'CODE: -31') 'hilog -x -L E（不与 -z 组合）' ((Text-Of $hl) -split "`n" | Select-Object -First 1)
$gp = Call 'get_param' @{ name = 'const.product.software.version' }
Check ((Text-Of $gp) -match '\d+\.\d+\.\d+') 'get_param const.product.software.version' (Text-Of $gp).Trim()
$lp = Call 'list_processes' @{ filter = 'hdcd' }
Check ((Text-Of $lp) -match 'hdcd') 'list_processes filter=hdcd' ((Text-Of $lp) -split "`n")[1]
$wk = Call 'wake_up' @{}
Check ((Text-Of $wk) -notmatch '失败') 'wake_up' (Text-Of $wk)
$st = Call 'screen_timeout' @{ action = 'set'; ms = 600000 }
Check ((Text-Of $st) -notmatch '失败') 'screen_timeout set 600000' (Text-Of $st)
$st2 = Call 'screen_timeout' @{ action = 'restore' }
Check ((Text-Of $st2) -notmatch '失败') 'screen_timeout restore' (Text-Of $st2)

Write-Output "== 5c. UI 补充：文本定位 / 拖拽 / 甩动 / 剪贴板 =="
$wt = Call 'wait_for_text' @{ text = ':8899/mcp'; timeout_ms = 5000 }
Check ((Text-Of $wt) -match '出现 ":8899/mcp"' -and (Text-Of $wt) -match 'c=\(\d+,\d+\)') 'wait_for_text 端点 URL' (Text-Of $wt)
$tt2 = Call 'tap_text' @{ text = '日志'; exact = $true }
Check ((Text-Of $tt2) -match 'tap_text "日志" at \(\d+,\d+\) OK') 'tap_text 日志（切到日志页）' (Text-Of $tt2)
Start-Sleep -Milliseconds 600
$tt3 = Call 'tap_text' @{ text = 'MCP'; exact = $true }
Check ((Text-Of $tt3) -match 'OK') 'tap_text MCP（切回 MCP 页）' (Text-Of $tt3)
Start-Sleep -Milliseconds 600
$nf = Call 'tap_text' @{ text = '绝不存在的文本XYZ' }
Check ($nf.isError -eq $true -and (Text-Of $nf) -match '未找到文本') 'tap_text 不存在文本 → isError' ((Text-Of $nf).Substring(0, 50))
$dr = Call 'drag' @{ x1 = 660; y1 = 2000; x2 = 660; y2 = 1500; velocity = 800 }
Check ((Text-Of $dr) -match 'drag .* OK') 'drag' (Text-Of $dr)
$fl = Call 'fling' @{ direction = 3; velocity = 2000 }
Check ((Text-Of $fl) -match 'fling direction=3 OK') 'fling direction=3' (Text-Of $fl)
$cs = Call 'clipboard_set' @{ text = "hello-hdcctl-$([int](Get-Random -Minimum 1000 -Maximum 9999))" }
Check ((Text-Of $cs) -match 'clipboard set') 'clipboard_set' (Text-Of $cs)
$cg = Call 'clipboard_get' @{}
Check (((Text-Of $cg) -match '^hello-hdcctl-\d{4}$') -or ((Text-Of $cg) -match '剪贴板为空')) 'clipboard_get（回读或系统隐私策略提示）' (Text-Of $cg)

Write-Output "== 5d. 应用管理 / 文件 =="
$ai = Call 'app_info' @{ bundle = 'com.huawei.hmos.calculator' }
Check ((Text-Of $ai) -match 'versionName' -and (Text-Of $ai) -match 'mainElementName') 'app_info 计算器' (((Text-Of $ai) -split "`n" | Select-Object -First 3) -join ' | ')
$cd = Call 'clear_app_data' @{ bundle = 'com.huawei.hmos.calculator'; cache_only = $true }
Check ((Text-Of $cd) -notmatch '失败') 'clear_app_data cache_only 计算器' (Text-Of $cd)
$ua = Call 'uninstall_app' @{ bundle = 'com.nonexist.hdcctl.test' }
Check ((Text-Of $ua) -match '9568386') 'uninstall_app 不存在包 → bm 返回 9568386' ((Text-Of $ua) -split "`n" | Select-Object -Last 1)
$ld = Call 'list_dir' @{ path = '/data/local/tmp' }
Check ((Text-Of $ld) -match 'total \d+') 'list_dir /data/local/tmp' ((Text-Of $ld) -split "`n")[0]
$wf = Call 'write_file' @{ path = '/data/local/tmp/hdcctl_mcp_test.txt'; content = "你好 hdc`nline2 中文 ✓" }
Check ((Text-Of $wf) -match 'hdcctl_mcp_test\.txt' -and (Text-Of $wf) -notmatch '失败') 'write_file(base64 落盘)' (Text-Of $wf)
$rf = Call 'read_file' @{ path = '/data/local/tmp/hdcctl_mcp_test.txt' }
Check ((Text-Of $rf) -eq "你好 hdc`nline2 中文 ✓") 'read_file 内容一致' (Text-Of $rf)
$fs = Call 'file_stat' @{ path = '/data/local/tmp/hdcctl_mcp_test.txt' }
Check ((Text-Of $fs) -match '^-rw') 'file_stat' (Text-Of $fs)
$dl = Call 'delete_file' @{ path = '/data/local/tmp/hdcctl_mcp_test.txt' }
Check ((Text-Of $dl) -match 'deleted') 'delete_file' (Text-Of $dl)
$ld2 = Call 'list_dir' @{ path = '/data/local/tmp' }
Check ((Text-Of $ld2) -notmatch 'hdcctl_mcp_test') '删除后 list_dir 不含该文件' ''

Write-Output "== 6. 后台保活：AI 操作其他应用时 MCP 仍可用 =="
Wake
$la = Call 'launch_app' @{ bundle = 'com.huawei.hmos.calculator' }
Check ((Text-Of $la) -match 'successfully') 'launch_app 计算器' (Text-Of $la)
Start-Sleep -Seconds 12   # HdcCtl 已退到后台 12 秒
$rs = Call 'run_script' @{ script = "tap 190 1195`ndelay 300`ntap 187 2160`ndelay 300`ntap 1140 1830`ndelay 300`ntap 515 2160`ndelay 300`ntap 1140 2300`ndelay 800" }
Check ((Text-Of $rs) -match '脚本完成 \d+ 行') '后台 12s 后 run_script 仍可用(计算 1+2)' ((Text-Of $rs) -split "`n")[0]
$shot3 = Call 'screenshot' @{}
$f3 = Save-Image $shot3 'calc'
Check ($null -ne $f3) '后台 screenshot' (Text-Of $shot3)
$ca = Call 'current_app' @{}
Check ((Text-Of $ca) -match 'calculator') 'current_app = 计算器' (Text-Of $ca)
$pk = Call 'press_key' @{ key = 'Home' }
Check ((Text-Of $pk) -eq 'key Home OK') 'press_key Home' (Text-Of $pk)
Start-Sleep -Seconds 1
Call 'launch_app' @{ bundle = $Bundle } | Out-Null

Write-Output "== 7. 停止服务 =="
Wake
Start-Sleep -Seconds 1
HdShell "aa start -a EntryAbility -b $Bundle" | Out-Null
Start-Sleep -Seconds 2
Tap-Control 'Text' 'MCP' | Out-Null
Start-Sleep -Milliseconds 800
HdShell 'uitest uiInput swipe 660 800 660 2600 3000' | Out-Null   # 滚回页顶
Start-Sleep -Milliseconds 500
HdShell 'uitest uiInput swipe 660 800 660 2600 3000' | Out-Null
Start-Sleep -Milliseconds 500
if (Tap-Control 'Button' '停止服务') { Start-Sleep -Seconds 3 }
Expect-Log 'MCP 服务已停止' '停止服务'
$r = $null
try { $r = Invoke-WebRequest -Uri "http://${Phone}:${McpPort}/health?token=$script:code" -SkipHttpErrorCheck -TimeoutSec 5 } catch { $r = $null }
Check ($null -eq $r -or $r.StatusCode -ne 200) '停止后端口不再响应' ("HTTP " + $(if ($r) { $r.StatusCode } else { 'refused' }))

Write-Output ("`nRESULT: PASS={0} FAIL={1}" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
