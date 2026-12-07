$ErrorActionPreference = 'Stop'

# 静音参数专项测试：验证 GUI 下发的 --mute / --mute-until 与 tgm 的静音语义一致。
# 关键语义：Telegram 里 MuteUntil=0 表示"开启通知"，永久静音是 2147483647；不能用 0 当永久。
$root = Split-Path -Parent $PSScriptRoot
$script:passCount = 0
$script:failCount = 0
function Assert-That {
    param([string] $Name, [scriptblock] $Body)
    try {
        if (& $Body) { $script:passCount++; Write-Output ("{0,-46} PASS" -f $Name) }
        else { $script:failCount++; Write-Output ("{0,-46} FAIL" -f $Name) }
    }
    catch {
        $script:failCount++
        Write-Output ("{0,-46} FAIL ({1})" -f $Name, $_.Exception.Message)
    }
}

# 1. Go 侧：永久静音哨兵值必须存在且被正确使用。
$notifyGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\notify.go') -Raw -Encoding UTF8
Assert-That 'Go 定义永久静音哨兵 2147483647' { $notifyGo -match 'permanentMuteUntil\s*=\s*2147483647' }
Assert-That 'Go 勾选静音时写入 MuteUntil' { $notifyGo -match 'settings\.SetMuteUntil\(muteUntil\)' }
Assert-That 'Go 不静音时写 0（开启通知）' { $notifyGo -match 'settings\.SetMuteUntil\(0\)' }
Assert-That 'Go 支持 --mute 参数' {
    $mainGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\main.go') -Raw -Encoding UTF8
    $mainGo -match 'mute\s*=\s*fs\.Bool\("mute"'
}
Assert-That 'Go 支持 --mute-until 参数' {
    $mainGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\main.go') -Raw -Encoding UTF8
    $mainGo -match 'muteUntil\s*=\s*fs\.String\("mute-until"'
}
Assert-That 'Go 在设管理员之前应用静音' {
    $mainGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\main.go') -Raw -Encoding UTF8
    # 1. 静音逻辑在 createOneChannel 内，入参从 notifyOpts 改为 in.Notify（批量重构）。
    $notifyIndex = $mainGo.IndexOf('applyNotifySettings(ctx, client, channel, in.Notify)')
    $adminIndex = $mainGo.IndexOf('logf("正在设置管理员')
    $notifyIndex -gt 0 -and $adminIndex -gt $notifyIndex
}

# 2. GUI 侧：静音复选框默认勾选，且参数拼装逻辑正确。
$content = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$dialogStart = $content.IndexOf('function Show-NewChannelDialog {')
$dialogEnd = $content.IndexOf('$newChannelButton.Add_Click', $dialogStart)
$dialogBody = $content.Substring($dialogStart, $dialogEnd - $dialogStart)

Assert-That '界面存在静音复选框' { $dialogBody -match '\$muteCheck = New-Object System\.Windows\.Forms\.CheckBox' }
Assert-That '静音复选框默认勾选' { $dialogBody -match '\$muteCheck\.Checked = \$true' }
Assert-That '界面提供永久静音选项' { $dialogBody -match '\$muteForeverCheck' }
Assert-That '界面提供静音到期时间选择' { $dialogBody -match '\$muteUntilInput = New-Object System\.Windows\.Forms\.DateTimePicker' }
Assert-That '勾选静音下发 --mute' { $dialogBody -match "if \(\`$muteCheck\.Checked\) \{\s*\n\s*\`$arguments \+= '--mute'" }
Assert-That '非永久时下发 --mute-until' { $dialogBody -match "--mute-until', \`$muteUntilInput\.Value\.ToString" }
Assert-That '结果回显包含通知状态' { $dialogBody -match '\$result\.notify' }

Write-Output ("`n总计 {0} 项，失败 {1} 项" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
