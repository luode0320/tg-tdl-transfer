. "$PSScriptRoot\_common.ps1"

Write-Host '登录方式：二维码登录'
Write-Host '请用手机 Telegram 扫描 tdl 显示的二维码。'
Write-Host ''

Invoke-Tdl login -T qr
Pause-IfInteractive

