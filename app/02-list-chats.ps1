. "$PSScriptRoot\_common.ps1"

$output = Join-Path $Script:DataDir 'chats.txt'
Write-Host '正在列出聊天、群组和频道...'
Write-Host "输出文件: $output"
Write-Host ''

Invoke-Tdl chat ls | Tee-Object -FilePath $output
Pause-IfInteractive

