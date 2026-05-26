. "$PSScriptRoot\_common.ps1"

$defaultName = 'saved-messages.json'
$name = Read-Host "输出文件名 [$defaultName]"
if ([string]::IsNullOrWhiteSpace($name)) {
    $name = $defaultName
}

$output = Join-Path $Script:DataDir $name

Write-Host ''
Write-Host '正在导出 Saved Messages（收藏夹）...'
Write-Host "输出文件: $output"
Write-Host ''

Invoke-Tdl chat export --all --with-content --output $output
Pause-IfInteractive

