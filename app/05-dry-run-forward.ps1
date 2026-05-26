. "$PSScriptRoot\_common.ps1"

$defaultExport = Get-DefaultExportPath
$export = Read-Host "导出的 JSON 路径 [$defaultExport]"
if ([string]::IsNullOrWhiteSpace($export)) {
    $export = $defaultExport
}

if (-not (Test-Path -LiteralPath $export)) {
    throw "找不到导出的 JSON: $export"
}

$target = Read-Required '目标群组/频道的 username 或 ID'

Write-Host ''
Write-Host '当前是试转发，不会真正发送消息。'
Write-Host "来源: $export"
Write-Host "目标: $target"
Write-Host ''

Invoke-Tdl forward --from $export --to $target --dry-run
Pause-IfInteractive

