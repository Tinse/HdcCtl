$ErrorActionPreference = 'Stop'
$sourcePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'build.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -ne 0) { throw 'build.ps1 无法解析' }
$definition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-HdcInstallSuccess' }, $true)
if ($null -eq $definition) { throw '缺少安装结果检查函数' }
Invoke-Expression $definition.Extent.Text
$connectDefinition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-HdcConnectSuccess' }, $true)
if ($null -eq $connectDefinition) { throw '缺少连接结果检查函数' }
Invoke-Expression $connectDefinition.Extent.Text
Assert-HdcInstallSuccess '[Info]App install path:x msg:install bundle successfully. AppMod finish' 0
foreach ($case in @(
  @{ output = '[Info]App install path:x msg:error: failed to install bundle. code:9568320 error: no signature file. AppMod finish'; code = 0 },
  @{ output = '[Fail] installation failed'; code = 0 },
  @{ output = 'AppMod finish'; code = 0 },
  @{ output = 'install bundle successfully'; code = 1 }
)) {
  $rejected = $false
  try { Assert-HdcInstallSuccess $case.output $case.code } catch { $rejected = $true }
  if (-not $rejected) { throw '错误或未确认的安装结果被接受' }
}
Assert-HdcConnectSuccess 'Connect OK' 0
Assert-HdcConnectSuccess '[Info]Target is connected, repeat operation' 0
foreach ($output in @('[Fail]Connect failed', '', 'Connect OK error: failed')) {
  $rejected = $false
  try { Assert-HdcConnectSuccess $output 0 } catch { $rejected = $true }
  if (-not $rejected) { throw '错误或未确认的连接结果被接受' }
}
Write-Output 'HDC install result validation: PASS'
