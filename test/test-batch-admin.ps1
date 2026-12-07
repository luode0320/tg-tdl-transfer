# 批量设管理员专项测试
# 覆盖三层：Go 子命令与参数、GUI 入口与参数拼装、命令行的联网前参数校验。
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:passCount = 0
$script:failCount = 0
function Assert-That {
    param([string] $Name, [scriptblock] $Body)
    try {
        if (& $Body) { $script:passCount++; Write-Output ("{0,-52} PASS" -f $Name) }
        else { $script:failCount++; Write-Output ("{0,-52} FAIL" -f $Name) }
    }
    catch {
        $script:failCount++
        Write-Output ("{0,-52} FAIL ({1})" -f $Name, $_.Exception.Message)
    }
}

$root = Split-Path -Parent $PSScriptRoot
$mainGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\main.go') -Raw -Encoding UTF8
$adminsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\channel_admins.go') -Raw -Encoding UTF8
$adminGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\admin.go') -Raw -Encoding UTF8
$adminRightsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\admin_rights.go') -Raw -Encoding UTF8
$channelsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\channels.go') -Raw -Encoding UTF8
$gui = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8

# 1. Go 侧：子命令与参数。
Assert-That 'Go 注册 addadmins 子命令' { $mainGo -match 'case "addadmins", "setadmins":' }
Assert-That 'Go 定义 --channels 参数' { $adminsGo -match 'fs\.String\("channels"' }
Assert-That 'Go 定义 --channels-file 参数' { $adminsGo -match 'fs\.String\("channels-file"' }
Assert-That 'Go 定义 --admins 参数' { $adminsGo -match 'fs\.String\("admins"' }
Assert-That 'Go 复用权限预设与覆盖' {
    $adminsGo -match 'PresetRights\(AdminPreset\(\*preset\)\)' -and $adminsGo -match 'ApplyRightsOverrides'
}
Assert-That 'Go 支持 --dry-run 且只读' {
    $adminsGo -match 'dryRun\s*=\s*fs\.Bool\("dry-run"' -and $adminsGo -match 'if \*dryRun \{'
}

# 2. 关键实现点：用户解析缓存必须跨频道复用，否则 N×M 请求会触发限流。
Assert-That 'Go 提供 SetAdminsTo（可复用解析缓存）' { $adminGo -match 'func SetAdminsTo\(' }
Assert-That 'SetAdminsTo 接收 lookup 参数' { $adminGo -match 'lookup map\[string\]\*ResolvedUser' }
Assert-That '批量循环在频道之间复用同一个 lookup' {
    # 1. SetAdminsTo 现在多一个 logf 参数（回显权限下调提示），断言只锚定 lookup 复用这条主线。
    $adminsGo -match 'lookup := map\[string\]\*ResolvedUser\{\}' -and
    $adminsGo -match 'SetAdminsTo\(ctx, client, ref\.Input, adminList, adminRights, \*rank, lookup'
}

# 3. 频道解析：必须能拿到 access_hash，且支持 ID / @用户名 / 标题三种输入。
Assert-That 'Go 通过 messages.getDialogs 建立频道索引' { $channelsGo -match 'MessagesGetDialogs' }
Assert-That 'Go 支持 -100 前缀 ID' { $channelsGo -match 'TrimPrefix\(numeric, "100"\)' }
Assert-That 'Go 拒绝邀请链接（无法定位）' { $channelsGo -match '邀请链接，无法直接定位频道' }
Assert-That 'Go 限制单次频道数量' { $channelsGo -match 'maxChannelBatch\s*=\s*\d+' }

# 4. GUI 侧：入口、频道来源、参数拼装。
Assert-That 'GUI 有「批量设管理员」按钮' { $gui -match '\$batchAdminButton\.Text = ''批量设管理员''' }
Assert-That 'GUI 绑定按钮到 Show-BatchAdminDialog' { $gui -match '\$batchAdminButton\.Add_Click\(\{\s*Show-BatchAdminDialog' }
Assert-That 'GUI 提供聊天列表勾选器' { $gui -match 'function Show-ChatPickerDialog' }
Assert-That 'GUI 勾选器复用 chats.txt 解析' { $gui -match 'Get-ChatListRows' }
Assert-That 'GUI 用临时文件传频道列表（避免命令行超长）' {
    ($gui -match 'tgm-channels-\{0\}\.txt') -and ($gui -match 'channels-file.*\$tempFile')
}
Assert-That 'GUI 调用 addadmins 子命令' { $gui -match "'channel', 'addadmins'" }
Assert-That 'GUI 写操作前二次确认' { $gui -match '确认批量设置' }
Assert-That 'GUI 只在全成功时关闭对话框（失败可重试）' { $gui -match 'if \(\$badItems\.Count -eq 0\) \{' }

# 4.1 权限授予不能超过自身权限（2026-12-06 实测：管理员身份的频道 full 档位全部 RIGHT_FORBIDDEN）。
Assert-That 'Go 提供 IntersectGrantable 裁剪' { $adminRightsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\admin_rights.go') -Raw -Encoding UTF8; $adminRightsGo -match 'func IntersectGrantable\(' }
Assert-That 'Go 在 RIGHT_FORBIDDEN 时按自身权限重试一次' {
    $adminGo -match 'isRightForbiddenError\(err\) && !probedFallback' -and
    ([regex]::Matches($adminGo, 'editAdminRights\(ctx, api, target, resolved\.Input, effective, rank\)')).Count -ge 2
}
Assert-That 'Go 用 getParticipant 查自身权限' { $adminGo -match 'Participant:\s+&tg\.InputPeerSelf\{\}' }
Assert-That 'Go 创建者按权限上界（16 位）处理' { $adminGo -match '\*tg\.ChannelParticipantCreator' -and $adminGo -match 'return AllRights\(\), nil' }
Assert-That 'Go 结果结构带 downgraded' {
    $adminGo -match 'Downgraded \[\]string\s+`json:"downgraded,omitempty"`' -and
    $adminsGo -match 'Downgraded \[\]string\s+`json:"downgraded,omitempty"`'
}
Assert-That 'Go 日志回显被下调的权限' { $adminsGo -match '已按可授予范围下发' }
Assert-That 'GUI 回显被下调的权限（中文名）' {
    $gui -match 'function ConvertTo-AdminRightLabels' -and $gui -match '少授：'
}
Assert-That 'GUI 汇总提示改用创建者账号' { $gui -match '请改用频道创建者账号执行' }

# 4.2 默认只下发频道可授予的 13 项（2026-12-06 对照实验：16 项失败、13 项成功）。
Assert-That 'Go 定义频道不支持的三项' {
    $adminRightsGo -match 'channelUnsupportedRights' -and
    $adminRightsGo -match '"pin_messages":\s+true' -and
    $adminRightsGo -match '"anonymous":\s+true' -and
    $adminRightsGo -match '"manage_topics":\s+true'
}
Assert-That 'Go FullRights 跳过频道不支持的项' {
    $adminRightsGo -match 'full 档位 = 频道可授予' -or $adminRightsGo -match '频道可授予的全部 13 项'
}
Assert-That 'Go standard 档位不含置顶消息' {
    $standardBlock = ($adminRightsGo -split 'case PresetStandard:')[1]
    $standardBlock -notmatch 'PinMessages'
}
Assert-That 'GUI 与 Go 共用同一份频道不支持清单' {
    $gui -match '\$script:ChannelUnsupportedRightKeys = @\(''pin_messages'', ''anonymous'', ''manage_topics''\)'
}
Assert-That 'GUI 完整管理档位不勾选频道不支持的项' {
    ([regex]::Matches($gui, 'default \{ \$channelRightKeys \}')).Count -ge 2 -and
    $gui -notmatch "default \{ \`\$true \}"
}

# 5. 试运行必须完全本地化：读会话之前就返回，否则一次校验也会被限流拖住。
$addAdminsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\channel_admins.go') -Raw -Encoding UTF8
Assert-That 'Go 试运行在读取会话之前返回（不联网）' {
    $dryIndex = $addAdminsGo.IndexOf('if *dryRun {')
    $sessionIndex = $addAdminsGo.IndexOf('LoadTdlSession(')
    $dryIndex -gt 0 -and $sessionIndex -gt $dryIndex
}
Assert-That 'Go 读取对话列表带限流重试' {
    $channelsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\channels.go') -Raw -Encoding UTF8
    $channelsGo -match 'withFloodWaitRetry\(ctx, 3, "读取对话列表"'
}
Assert-That 'Go 翻页带 offset_date（否则服务端重放第一页）' {
    $channelsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\channels.go') -Raw -Encoding UTF8
    $channelsGo -match 'OffsetDate:\s+offsetDate'
}
Assert-That 'Go 按 peer 类型补 access_hash 构造游标' {
    $channelsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\channels.go') -Raw -Encoding UTF8
    $channelsGo -match 'userHashes\[p\.UserID\]' -and $channelsGo -match 'case \*tg\.PeerUser:'
}
Assert-That 'Go 目标找齐即停止翻页' {
    $channelsGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\channels.go') -Raw -Encoding UTF8
    $channelsGo -match 'wanted != nil && wanted\(channels\)'
}

# 5. 命令行实测：以下都是联网前的参数校验，不产生任何网络请求。
$tgm = Join-Path $root 'tools\tgm\tgm.exe'
if (Test-Path -LiteralPath $tgm) {
    function Invoke-TgmQuiet {
        param([string[]] $TgmArgs)
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $output = & $tgm @TgmArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
        return @{ Code = $code; Output = $output }
    }

    Assert-That '缺 --admins 时返回 2' {
        (Invoke-TgmQuiet @('channel', 'addadmins', '--channels', '123')).Code -eq 2
    }
    Assert-That '缺频道时返回 2' {
        (Invoke-TgmQuiet @('channel', 'addadmins', '--admins', '@a')).Code -eq 2
    }
    Assert-That '频道为邀请链接时返回 2' {
        (Invoke-TgmQuiet @('channel', 'addadmins', '--channels', 'https://t.me/+abc', '--admins', '@a')).Code -eq 2
    }
    Assert-That '管理员格式非法时返回 2' {
        (Invoke-TgmQuiet @('channel', 'addadmins', '--channels', '123', '--admins', 'not a user')).Code -eq 2
    }
    Assert-That '错误信息可读（非 panic）' {
        $r = Invoke-TgmQuiet @('channel', 'addadmins', '--channels', '123')
        $r.Output -notmatch 'panic:' -and $r.Output -match '错误'
    }
    Assert-That '试运行不联网（纯本地秒级返回）' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-TgmQuiet @('channel', 'addadmins', '--channels', '小说保存11', '--admins', '@luode0320', '--dry-run')
        $watch.Stop()
        $r.Code -eq 0 -and $r.Output -match '本地校验通过' -and $watch.Elapsed.TotalSeconds -lt 10
    }
    Assert-That '试运行输出可下载频道类别' {
        $r = Invoke-TgmQuiet @('channel', 'addadmins', '--channels', '-1001234567890', '--admins', '@a', '--dry-run')
        $r.Output -match '识别为 频道 ID：1234567890'
    }
    Assert-That '纯 @用户名 跳过对话列表拉取' {
        $r = Invoke-TgmQuiet @('channel', 'addadmins', '--channels', '@nonexistent_xyz_123', '--admins', '@a')
        $r.Output -match '跳过对话列表拉取'
    }
}
else {
    Write-Output ("[SKIP] 未找到 {0}，跳过命令行实测" -f $tgm)
}

Write-Output ("`n总计 {0} 项，失败 {1} 项" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
