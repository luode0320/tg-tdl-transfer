$ErrorActionPreference = 'Stop'

# 权限勾选专项测试：验证「full 档位 = 全部勾选」且界面项与 tgm 的 rightsFields 一一对应。
# 历史缺陷：界面只有 9 项、Go 侧只覆盖 10 个字段，full 档位还特意排除 manage_topics，
# 导致界面上"全部勾选"后管理员仍缺「添加新管理员」「管理私信」「管理动态」等权限。
$root = Split-Path -Parent $PSScriptRoot
$content = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8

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

# 1. 权限项已收敛为单一事实来源 $script:AdminRightDefinitions，两个对话框都用 Get-AdminRightItems 派生坐标。
#    直接从该定义块提取键名，防止有人在新对话框里另写一份清单。
$defStart = $content.IndexOf('$script:AdminRightDefinitions = @(')
$defEnd = $content.IndexOf(')', $defStart)
if ($defStart -lt 0 -or $defEnd -lt 0) { throw '未找到 $script:AdminRightDefinitions 定义块' }
$definitionBody = $content.Substring($defStart, $defEnd - $defStart)
$uiKeys = [regex]::Matches($definitionBody, "@\{ Key = '([a-z_]+)';") | ForEach-Object { $_.Groups[1].Value }
$uiKeys = @($uiKeys | Select-Object -Unique)

# 2. 新增频道对话框的函数体仍用于校验档位联动逻辑。
$dialogStart = $content.IndexOf('function Show-NewChannelDialog {')
$dialogEnd = $content.IndexOf('$newChannelButton.Add_Click', $dialogStart)
$dialogBody = $content.Substring($dialogStart, $dialogEnd - $dialogStart)

Write-Output ("界面权限项 {0} 个：{1}" -f $uiKeys.Count, ($uiKeys -join ', '))

# 2. 从 tgm 的 admin_rights.go 抽出 Go 侧字段名，两边必须完全一致。
$goPath = Join-Path $root 'tools\tgm\admin_rights.go'
$goSource = Get-Content -LiteralPath $goPath -Raw -Encoding UTF8
$goKeys = [regex]::Matches($goSource, '\{"([a-z_]+)", "') | ForEach-Object { $_.Groups[1].Value }
$goKeys = @($goKeys | Select-Object -Unique)

Write-Output ("Go 权限项 {0} 个：{1}" -f $goKeys.Count, ($goKeys -join ', '))

Assert-That '界面项数为 16（Telegram 全部布尔权限）' { $uiKeys.Count -eq 16 }
Assert-That 'Go 侧项数为 16' { $goKeys.Count -eq 16 }
Assert-That '界面与 Go 侧键名集合完全一致' {
    $diff = @(Compare-Object -ReferenceObject $goKeys -DifferenceObject $uiKeys)
    if ($diff.Count -gt 0) { Write-Output ("  差异：" + ($diff | ForEach-Object { "$($_.InputObject)[$($_.SideIndicator)]" } -join ', ')) }
    $diff.Count -eq 0
}

# 3. full 档位 = 频道可授予的 13 项：置顶消息/匿名发言/管理话题属频道不下发的位，
#    下发会让 channels.editAdmin 整单 403（2026-12-06 对照实验：16 项失败、13 项成功）。
Assert-That 'Go 侧 full 档位调用 FullRights()' { $goSource -match 'case PresetFull:\s*\n\s*//[^\n]*\n\s*return FullRights\(\)' }
Assert-That '界面 full 档位使用频道可授予键' { $dialogBody -match 'default \{ \$channelRightKeys \}' }
Assert-That '界面频道可授予键由统一清单派生' {
    $content -match '\$script:ChannelUnsupportedRightKeys = @\(''pin_messages'', ''anonymous'', ''manage_topics''\)' -and
    $content -match '\$channelRightKeys = @\(\$allRightKeys \| Where-Object \{ \$script:ChannelUnsupportedRightKeys -notcontains \$_ \}\)'
}
Assert-That '界面不再硬编码排除 manage_topics 单项' { $dialogBody -notmatch "\`$item\.Key -ne 'manage_topics'" }

# 3.1 两个对话框必须共用同一份权限定义，不允许各写一份（历史上就是这样漂移的）。
Assert-That '新增频道对话框使用 Get-AdminRightItems' { $dialogBody -match 'Get-AdminRightItems' }
Assert-That '批量设管理员对话框使用 Get-AdminRightItems' {
    $batchStart = $content.IndexOf('function Show-BatchAdminDialog {')
    if ($batchStart -lt 0) { return $false }
    $batchEnd = $content.IndexOf('$batchAdminButton.Add_Click', $batchStart)
    if ($batchEnd -lt 0) { $batchEnd = $content.Length }
    $batchBody = $content.Substring($batchStart, $batchEnd - $batchStart)
    $batchBody -match 'Get-AdminRightItems'
}
Assert-That '权限项清单只出现一次（未复制粘贴）' {
    ([regex]::Matches($content, "@\{ Key = 'change_info';")).Count -eq 1
}

# 4. 关键缺失项必须存在（截图里显示为红色的几项）。
foreach ($required in @('add_admins', 'manage_direct_messages', 'manage_other', 'post_stories', 'edit_stories', 'delete_stories', 'manage_topics')) {
    Assert-That ("界面含权限项 {0}" -f $required) { $uiKeys -contains $required }
}

# 5. Go 侧 AllRights 覆盖 ChatAdminRights 的每个布尔字段（admin_rights_test.go 反射校验），
#    FullRights 则由 rightsFields + channelUnsupportedRights 共同驱动，防止改回手写清单。
Assert-That 'FullRights 由 rightsFields 驱动' { $goSource -match 'func FullRights\(\)[\s\S]{0,400}for _, f := range rightsFields' }
Assert-That 'FullRights 跳过频道不支持的位' { $goSource -match 'func FullRights\(\)[\s\S]{0,400}channelUnsupportedRights\[f\.Name\]' }
Assert-That 'AllRights 覆盖全部 16 位' { $goSource -match 'func AllRights\(\)[\s\S]{0,300}for _, f := range rightsFields' }

Write-Output ("`n总计 {0} 项，失败 {1} 项" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
