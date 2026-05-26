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
Write-Host '转发模式:'
Write-Host '1. direct - 保留 Telegram 原始转发来源'
Write-Host '2. clone  - 尽量复制/重发内容'
$modeChoice = Read-Host '请选择 [1]'
$mode = 'direct'
if ($modeChoice -eq '2') {
    $mode = 'clone'
}

$silentChoice = Read-Host '是否静默发送？y/N'
$silent = $silentChoice -match '^(y|Y)'

Write-Host ''
Write-Host '接下来会把消息发送到目标聊天。'
Write-Host "来源: $export"
Write-Host "目标: $target"
Write-Host "模式: $mode"
if ($silent) {
    Write-Host '静默发送: 是'
}
else {
    Write-Host '静默发送: 否'
}
Write-Host ''

$confirm = Read-Host '请输入 FORWARD 确认继续'
if ($confirm -ne 'FORWARD') {
    Write-Host '已取消。'
    Pause-IfInteractive
    exit
}

if ($silent) {
    Invoke-Tdl forward --from $export --to $target --mode $mode --silent
}
else {
    Invoke-Tdl forward --from $export --to $target --mode $mode
}

Pause-IfInteractive

