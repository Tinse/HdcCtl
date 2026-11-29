# HdcCtl AI 聊天实机测试：在手机上填入 DeepSeek API Key，发送指令，验证流式回复与 MCP 工具调用。
# 用法：.\test-ai.ps1 [-Phone 192.168.5.6] [-Port 12345] [-Key $env:DEEPSEEK_API_KEY] [-Prompt "看看屏幕上是什么"]
param(
  [string]$Phone = '192.168.5.6',
  [int]$Port = 12345,
  [string]$Key = $env:DEEPSEEK_API_KEY,
  [string]$Prompt = '看看屏幕上是什么',
  [string]$Bundle = 'com.gtc.hdcctl'
)
$hdc = 'D:\Programs\DevEco\command-line-tools\sdk\default\openharmony\toolchains\hdc.exe'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$layoutTmp = Join-Path $env:TEMP 'hdcctl_ai_layout.json'
$script:fail = 0
$script:pass = 0

function HdShell([string]$cmd) { & $hdc shell $cmd 2>&1 | Out-String }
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
  & $hdc file recv /data/local/tmp/hdcctl_layout.json $layoutTmp 2>&1 | Out-Null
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
function Find-Text([string]$pattern) {
  foreach ($a in (Nodes (Dump))) {
    if ($a.type -eq 'Text' -and $a.visible -ne 'false' -and $a.text -match $pattern) { return $a.text }
  }
  return $null
}
function Tap-Control([string]$type, [string]$text) {
  $c = Find-Control $type $text
  if (-not $c) { Write-Output "  ! control not found: $type '$text'"; $script:fail++; return $false }
  Tap ([int]$c[0]) ([int]$c[1])
  return $true
}
function Check([bool]$ok, [string]$label, [string]$detail = '') {
  if ($ok) { Write-Output ("  PASS  {0}{1}" -f $label, $(if ($detail) { ": $detail" } else { '' })); $script:pass++ }
  else { Write-Output ("  FAIL  {0}{1}" -f $label, $(if ($detail) { ": $detail" } else { '' })); $script:fail++ }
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
  $tail = @(Log-Lines | Select-Object -Last 20)
  $hit = $tail | Where-Object { $_ -match $pattern } | Select-Object -First 1
  if ($hit) { Write-Output ("  PASS  {0}: {1}" -f $label, $hit.Substring(0, [Math]::Min(140, $hit.Length))); $script:pass++ }
  else { Write-Output ("  FAIL  {0}: no log matches /{1}/; tail: {2}" -f $label, $pattern, ($tail -join ' || ')); $script:fail++ }
}

if (-not $Key) { throw '缺少 API Key：请设置环境变量 DEEPSEEK_API_KEY 或用 -Key 传入' }

Write-Output "== 1. 拉起 HdcCtl 并连接 hdc =="
Wake
HdShell ("tconn {0}:{1}" -f $Phone, $Port) | Out-Null
HdShell "aa force-stop $Bundle" | Out-Null
HdShell "aa start -a EntryAbility -b $Bundle" | Out-Null
Start-Sleep -Seconds 2
if (Tap-Control 'Button' '连接') { Start-Sleep -Seconds 4 }
Expect-Log '状态: 已连接' 'hdc 连接 + 鉴权'

Write-Output "== 2. 进入 AI 页并配置 Key =="
Tap-Control 'Text' 'AI' | Out-Null
Start-Sleep -Milliseconds 900
if (-not (Find-Control 'TextInput' 'DeepSeek API Key（sk-…）')) {
  Tap-Control 'Text' 'API 配置' | Out-Null
  Start-Sleep -Milliseconds 900
}
$keyBox = Find-Control 'TextInput' 'DeepSeek API Key（sk-…）'
Check ($null -ne $keyBox) 'AI 页有 API Key 输入框'
if ($keyBox) {
  Tap ([int]$keyBox[0]) ([int]$keyBox[1])
  Start-Sleep -Milliseconds 600
  HdShell ("uitest uiInput inputText {0} {1} `"{2}`"" -f $keyBox[0], $keyBox[1], $Key) | Out-Null
  Start-Sleep -Milliseconds 500
  Tap-Control 'Button' '保存配置' | Out-Null
  Start-Sleep -Milliseconds 800
  Check ($null -ne (Find-Text '就绪')) 'Key 保存后状态=就绪'
}

Write-Output "== 3. 发送消息（期望 screenshot 工具 + 回复）=="
$box = Find-Control 'TextArea' '对我说，我可以直接操作这台手机…'
Check ($null -ne $box) 'AI 页有输入框'
if ($box) {
  Tap ([int]$box[0]) ([int]$box[1])
  Start-Sleep -Milliseconds 500
  HdShell ("uitest uiInput inputText {0} {1} `"{2}`"" -f $box[0], $box[1], $Prompt) | Out-Null
  Start-Sleep -Milliseconds 500
  Tap-Control 'Button' '发送' | Out-Null
}
$sawTool = $false
$sawThinking = $false
for ($i = 0; $i -lt 40; $i++) {
  Start-Sleep -Seconds 2
  if (-not $sawTool -and (Find-Text '✓ screenshot')) { $sawTool = $true; Write-Output '  .. 工具卡片 screenshot 已出现' }
  if (-not $sawThinking -and (Find-Text '💭')) { $sawThinking = $true; Write-Output '  .. 思考流已出现' }
  if (Find-Text '完成 ·')) { break }
  if (Find-Text '⚠') { break }
}
Check $sawTool '模型调用 MCP 工具 screenshot' ''
Check $sawThinking '流式思考(reasoning_content)渲染' ''
Check ($null -ne (Find-Text '完成 ·')) 'AI 会话完成状态' ((Find-Text '完成 ·'))
$err = Find-Text '⚠'
Check ($null -eq $err) '无错误提示' ($err)
Expect-Log '\[AI\] (完成|已停止)' 'AI 日志'
Check (-not [bool]((Log-Lines) | Where-Object { $_ -match 'AI 出错|HTTP 4|HTTP 5' })) '日志无 API 错误'

Write-Output "== 4. 停止按钮 + 新对话 =="
Tap-Control 'Button' '新对话' | Out-Null
Start-Sleep -Milliseconds 900
Check ($null -ne (Find-Text '直接对我说')) '新对话清空上下文回到引导页'

Write-Output ("`nRESULT: PASS={0} FAIL={1}" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
