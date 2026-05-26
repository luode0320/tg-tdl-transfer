. "$PSScriptRoot\_common.ps1"

$chat = Read-Required '源聊天/群组/频道的 username、ID 或 domain'
$defaultName = 'source-chat.json'
$name = Read-Host "输出文件名 [$defaultName]"
if ([string]::IsNullOrWhiteSpace($name)) {
    $name = $defaultName
}

$output = Join-Path $Script:DataDir $name

Write-Host ''
Write-Host '导出模式:'
Write-Host '1. 导出全部消息'
Write-Host '2. 只导出最近 N 条消息'
$mode = Read-Host '请选择 [1]'

Write-Host ''
Write-Host "正在导出: $chat"
Write-Host "输出文件: $output"
Write-Host ''

if ($mode -eq '2') {
    $count = Read-Required '要导出最近多少条消息'
    Invoke-Tdl chat export --chat $chat --type last --input ([int]$count) --all --with-content --output $output
}
else {
    Invoke-Tdl chat export --chat $chat --all --with-content --output $output
}

Pause-IfInteractive

