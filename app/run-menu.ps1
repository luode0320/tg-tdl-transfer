. "$PSScriptRoot\_common.ps1"

if ([Console]::IsInputRedirected) {
    Write-Host '交互式菜单需要在控制台中运行。请进入 app 目录后双击 start-menu.bat，或直接打开 PowerShell 后运行。'
    exit 0
}

while ($true) {
    Clear-Host
    Write-Host 'tdl Telegram 消息批量转发助手'
    Write-Host '项目目录:' $Script:Root
    Write-Host ''
    Write-Host '1. 扫码登录 Telegram'
    Write-Host '2. 列出聊天并保存到 data\chats.txt'
    Write-Host '3. 导出 Saved Messages（收藏夹）'
    Write-Host '4. 导出指定聊天/群组/频道'
    Write-Host '5. 试转发导出的 JSON（不发送）'
    Write-Host '6. 正式转发导出的 JSON'
    Write-Host '7. 分批转发导出的 JSON'
    Write-Host '8. 查看 tdl 版本'
    Write-Host '0. 退出'
    Write-Host ''

    $choice = Read-Host '请选择'

    try {
        switch ($choice) {
            '1' { & "$PSScriptRoot\01-login-qr.ps1" }
            '2' { & "$PSScriptRoot\02-list-chats.ps1" }
            '3' { & "$PSScriptRoot\03-export-saved.ps1" }
            '4' { & "$PSScriptRoot\04-export-chat.ps1" }
            '5' { & "$PSScriptRoot\05-dry-run-forward.ps1" }
            '6' { & "$PSScriptRoot\06-forward.ps1" }
            '7' { & "$PSScriptRoot\07-batch-forward.ps1" }
            '8' { Invoke-Tdl version; Pause-IfInteractive }
            '0' { break }
            default { Write-Host '未知选项。'; Pause-IfInteractive }
        }
    }
    catch {
        Write-Host ''
        Write-Host '错误:' $_.Exception.Message
        Pause-IfInteractive
    }
}

