. "$PSScriptRoot\_common.ps1"

$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $compiler)) {
    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
}
if (-not (Test-Path -LiteralPath $compiler)) {
    throw '找不到 .NET Framework C# 编译器 csc.exe，无法生成 exe。'
}

$source = Join-Path $Script:Root 'launcher-gui.cs'
$projectRoot = Split-Path -Parent $Script:Root
$output = Join-Path $projectRoot 'tdl-transfer-gui.exe'

& $compiler /nologo /target:winexe /platform:anycpu /codepage:65001 /out:$output /reference:System.Windows.Forms.dll $source
if ($LASTEXITCODE -ne 0) {
    throw "exe 编译失败，退出码：$LASTEXITCODE"
}

Write-Host "已生成: $output"
