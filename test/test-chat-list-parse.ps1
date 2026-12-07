# chats.txt 表格解析专项测试
# 背景：2026-12-06 15:31 「https://t.me/huanshexiaoshuo 检索失败」。
#   频道确实在 chats.txt 第 55 行，但 ConvertFrom-ChatListLine 按「2+ 空格」切列，
#   而 tdl chat ls 的长值会截断成「...」并挤满整列，列间只剩 1 个空格 —— 610 行里 604 行如此。
#   结果 Id 吞掉类型（"2407421013 channel"）、用户名并进名称列，按用户名检索永远落空。
# 覆盖函数：ConvertFrom-ChatListLine / Get-DisplayWidth / Test-ChatUsernameToken / Get-ChatQueryValue
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:passCount = 0
$script:failCount = 0
function Assert-That {
    param([string] $Name, [scriptblock] $Body)
    try {
        if (& $Body) { $script:passCount++; Write-Output ("{0,-58} PASS" -f $Name) }
        else { $script:failCount++; Write-Output ("{0,-58} FAIL" -f $Name) }
    }
    catch {
        $script:failCount++
        Write-Output ("{0,-58} FAIL ({1})" -f $Name, $_.Exception.Message)
    }
}

$root = Split-Path -Parent $PSScriptRoot
$guiPath = Join-Path $root 'app\run-gui.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$tokens, [ref]$errors)
$want = @('Get-DisplayWidth', 'Test-ChatUsernameToken', 'ConvertFrom-ChatListLine', 'Get-ChatQueryValue', 'Format-ChatOption')
$loaded = @()
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if (($want -contains $fn.Name) -and ($loaded -notcontains $fn.Name)) {
        . ([scriptblock]::Create($fn.Extent.Text))
        $loaded += $fn.Name
    }
}
Assert-That '五个被测函数都能从脚本中抽出' { $loaded.Count -eq 5 }

# 1. 显示宽度：中文/全角/emoji 记 2 列，ASCII 记 1 列。
Assert-That 'ASCII 宽度按字符数' { (Get-DisplayWidth 'abc123') -eq 6 }
Assert-That '中文宽度按 2 列' { (Get-DisplayWidth '黄色成人小说') -eq 12 }
Assert-That 'emoji 按 2 列（不是按代理对算成 1 列）' { (Get-DisplayWidth '🍌') -eq 2 }
Assert-That '带变体选择符的 emoji 按 2 列' { (Get-DisplayWidth '⭕️') -eq 2 }
Assert-That '中英混排累加' { (Get-DisplayWidth '黄色成人小说 同人...') -eq 20 }

# 2. 表头与空行返回 null。
Assert-That '表头返回 null' { $null -eq (ConvertFrom-ChatListLine 'ID         Type     VisibleName          Username             Topics') }
Assert-That '空行返回 null' { $null -eq (ConvertFrom-ChatListLine '   ') }
Assert-That '非表格行返回 null' { $null -eq (ConvertFrom-ChatListLine '一些无关的说明文字') }

# 3. 真实失败样本：名称被截断挤满整列，列间只剩 1 个空格。
$truncated = ConvertFrom-ChatListLine '2407421013 channel  黄色成人小说 同人... huanshexiaoshuo      -'
Assert-That '截断名称行：ID 不再吞掉类型' { $truncated.Id -eq '2407421013' -and $truncated.Type -eq 'channel' }
Assert-That '截断名称行：用户名从名称列分离出来' { $truncated.Username -eq 'huanshexiaoshuo' }
Assert-That '截断名称行：名称保留截断形态' { $truncated.VisibleName -eq '黄色成人小说 同人...' }
Assert-That '截断名称行：Topics 取到占位 -' { $truncated.Topics -eq '-' }

# 4. 常规列宽样本：列间有 2+ 空格。
$spaced = ConvertFrom-ChatListLine '8963666418 private  AI书库 · 搜小说      aibook0320_bot       -'
Assert-That '常规列宽行：四列全部正确' {
    $spaced.Id -eq '8963666418' -and $spaced.Type -eq 'private' -and
    $spaced.VisibleName -eq 'AI书库 · 搜小说' -and $spaced.Username -eq 'aibook0320_bot'
}

# 5. 无用户名（用户名列是 '-'），名称里含普通英文单词，不能被误当成用户名。
$noUser = ConvertFrom-ChatListLine '2148541792 group    深圳学院             -                    -'
Assert-That '无用户名：用户名保持 -' { $noUser.Username -eq '-' }
Assert-That '无用户名：名称完整保留' { $noUser.VisibleName -eq '深圳学院' }
$enName = ConvertFrom-ChatListLine '1311265326 channel  SG Hub - Best of ... -                    -'
Assert-That '英文名称行：单空格连字符不误切' { $enName.VisibleName -eq 'SG Hub - Best of ...' -and $enName.Username -eq '-' }
$shortEn = ConvertFrom-ChatListLine '824520230  private  Twitter Video Down   TwitterDownloaderBot -'
Assert-That '短英文名称 + 用户名可分离' { $shortEn.VisibleName -eq 'Twitter Video Down' -and $shortEn.Username -eq 'TwitterDownloaderBot' }

# 6. Topics 列表行：话题列表不能被并进用户名。
$withTopics = ConvertFrom-ChatListLine '1692083690 group    PokePay Official     PokePay_Finance      336483: 防騙指南, 172257: Verification'
Assert-That 'Topics 列表：用户名不被话题污染' { $withTopics.Username -eq 'PokePay_Finance' }
Assert-That 'Topics 列表：话题完整保留' { $withTopics.Topics -match '防騙指南' -and $withTopics.Topics -match 'Verification' }

# 7. 用户名被截断（xxx...）时仍然识别成用户名，不留在名称里。
$truncUser = ConvertFrom-ChatListLine '1759495254 channel  X-颜控 精神小妹Bl... jingshenxiaomei_B... -'
Assert-That '截断用户名：从名称列分离' { $truncUser.Username -eq 'jingshenxiaomei_B...' }
Assert-That '截断用户名：名称不被污染' { $truncUser.VisibleName -eq 'X-颜控 精神小妹Bl...' }

# 8. 用户名形状判定。
Assert-That '合法用户名通过' { Test-ChatUsernameToken 'huanshexiaoshuo' }
Assert-That '无用户名占位 - 通过' { Test-ChatUsernameToken '-' }
Assert-That '截断用户名通过' { Test-ChatUsernameToken 'abcd...' }
Assert-That '中文名称不通过' { -not (Test-ChatUsernameToken '黄色成人小说') }
Assert-That '太短不通过' { -not (Test-ChatUsernameToken 'abc') }
Assert-That '空值不通过' { -not (Test-ChatUsernameToken '') }

# 9. 端到端：真实 chats.txt 每一行都要解析出独立 ID 与类型（旧实现 610 行里 604 行 ID 带空格）。
$chatsPath = Join-Path $root 'app\data\chats.txt'
if (Test-Path -LiteralPath $chatsPath) {
    $dataLines = @(Get-Content -LiteralPath $chatsPath -Encoding UTF8 |
        Select-Object -Skip 1 |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $rows = @($dataLines | ForEach-Object { ConvertFrom-ChatListLine $_ } | Where-Object { $null -ne $_ })
    Assert-That '真实 chats.txt 全部行都能解析' { $rows.Count -eq $dataLines.Count -and $rows.Count -gt 100 }
    Assert-That '真实 chats.txt 没有 ID 吞掉类型的行' { @($rows | Where-Object { $_.Id -match '\s' }).Count -eq 0 }
    Assert-That '真实 chats.txt 没有非法用户名的行' {
        @($rows | Where-Object { $_.Username -ne '-' -and -not (Test-ChatUsernameToken $_.Username) }).Count -eq 0
    }
    $target = @($rows | Where-Object { $_.Username -eq 'huanshexiaoshuo' })
    Assert-That '按用户名能命中 huanshexiaoshuo（本次故障频道）' { $target.Count -eq 1 -and $target[0].Id -eq '2407421013' }
    # 旧实现下带用户名的下拉项摘不出 ID，导致「查频道」对已命中的项仍判成无法解析。
    Assert-That '带用户名的下拉项能摘出 ID' {
        $option = Format-ChatOption $target[0]
        (Get-ChatQueryValue $option) -eq '2407421013'
    }
}
else {
    $script:failCount++
    Write-Output ("{0,-58} FAIL（找不到 chats.txt）" -f '真实 chats.txt 全部行都能解析')
}

Write-Output ''
Write-Output ("总计 {0} 项，失败 {1} 项" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
