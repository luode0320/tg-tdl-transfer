# 粘贴群组/频道链接检索专项测试
# 覆盖函数：ConvertFrom-ChatLink / Resolve-ChatLinkInput / Get-ChatComboFilterText
# 行为约定：t.me 公开链接、带消息 ID 的链接、t.me/c/ 内部链接、@用户名、tg:// 链接、-100 前缀 ID
#   都能归一成 tdl 可用的标识；命中本地 chats.txt 时换成「名称 | 类型 | ID @用户名」下拉项。
#   兼容粘贴变形：无协议头、?single 等查询参数、末尾斜杠、# 片段、ID 尾随符号。
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:passCount = 0
$script:failCount = 0
function Assert-That {
    param([string] $Name, [scriptblock] $Body)
    try {
        if (& $Body) { $script:passCount++; Write-Output ("{0,-56} PASS" -f $Name) }
        else { $script:failCount++; Write-Output ("{0,-56} FAIL" -f $Name) }
    }
    catch {
        $script:failCount++
        Write-Output ("{0,-56} FAIL ({1})" -f $Name, $_.Exception.Message)
    }
}

$root = Split-Path -Parent $PSScriptRoot
$guiPath = Join-Path $root 'app\run-gui.ps1'
$guiText = Get-Content -LiteralPath $guiPath -Raw -Encoding UTF8

# 1. 只抽取被测函数；聊天列表与格式化函数用测试桩替代，避免读真实 chats.txt。
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$tokens, [ref]$errors)
$want = @('ConvertFrom-ChatLink', 'Resolve-ChatLinkInput', 'Get-ChatComboFilterText', 'Get-ChatQueryValue')
$loaded = @()
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if (($want -contains $fn.Name) -and ($loaded -notcontains $fn.Name)) {
        . ([scriptblock]::Create($fn.Extent.Text))
        $loaded += $fn.Name
    }
}

$script:fakeRows = @(
    [pscustomobject]@{ Id = '5612842315'; Type = 'channel'; VisibleName = '小说保存 2'; Username = '-'; Topics = '-' },
    [pscustomobject]@{ Id = '8963666418'; Type = 'private'; VisibleName = 'AI书库 · 搜小说'; Username = 'aibook0320_bot'; Topics = '-' }
)
function Get-ChatListRows { return $script:fakeRows }
function Format-ChatOption {
    param($Row)
    $name = if ([string]::IsNullOrWhiteSpace($Row.VisibleName)) { '-' } else { $Row.VisibleName }
    $username = if ([string]::IsNullOrWhiteSpace($Row.Username) -or $Row.Username -eq '-') { '' } else { " @$($Row.Username)" }
    return ("{0} | {1} | {2}{3}" -f $name, $Row.Type, $Row.Id, $username)
}

Assert-That '四个链接解析函数都能从脚本中抽出' { $loaded.Count -eq 4 }
Assert-That '两个下拉框的 TextChanged 都接了粘贴解析' {
    ([regex]::Matches($guiText, 'Update-ChatComboFromPaste \$(source|target)Box')).Count -ge 2
}

# 2. ConvertFrom-ChatLink：各类链接的归一化结果。
$caseLink = ConvertFrom-ChatLink 'https://t.me/aibook0320_bot'
Assert-That '公开链接归一到 @用户名' {
    $null -ne $caseLink -and $caseLink.Kind -eq 'username' -and $caseLink.Value -eq '@aibook0320_bot'
}
$caseMsgLink = ConvertFrom-ChatLink 'https://t.me/aibook0320_bot/1284'
Assert-That '带消息 ID 的链接去掉消息段' { $caseMsgLink.Value -eq '@aibook0320_bot' }
$caseBareLink = ConvertFrom-ChatLink 't.me/aibook0320_bot'
Assert-That '不带协议头的 t.me 链接同样识别' { $caseBareLink.Value -eq '@aibook0320_bot' }
$caseAt = ConvertFrom-ChatLink ' @aibook0320_bot '
Assert-That '@用户名 前后空格被裁剪' { $caseAt.Kind -eq 'username' -and $caseAt.Value -eq '@aibook0320_bot' }
$caseTg = ConvertFrom-ChatLink 'tg://resolve?domain=aibook0320_bot'
Assert-That 'tg://resolve 链接归一到 @用户名' { $caseTg.Value -eq '@aibook0320_bot' }
$casePrivate = ConvertFrom-ChatLink 'https://t.me/c/5612842315/42'
Assert-That 't.me/c 内部链接换成裸 ID' { $casePrivate.Kind -eq 'id' -and $casePrivate.Value -eq '5612842315' }
$casePrefixed = ConvertFrom-ChatLink '-1005612842315'
Assert-That '-100 前缀 ID 换成裸 ID' { $casePrefixed.Kind -eq 'id' -and $casePrefixed.Value -eq '5612842315' }
$caseInvite = ConvertFrom-ChatLink 'https://t.me/+AbCdEf1234'
Assert-That '邀请链接标记为 invite' { $caseInvite.Kind -eq 'invite' }
$caseName = ConvertFrom-ChatLink '小说保存'
Assert-That '中文名称不误判（返回 null）' { $null -eq $caseName }
$caseEmpty = ConvertFrom-ChatLink '   '
Assert-That '空文本返回 null' { $null -eq $caseEmpty }
$caseMulti = ConvertFrom-ChatLink "https://t.me/aibook0320_bot`r`nhttps://t.me/otherchan"
Assert-That '多行粘贴只取第一行' { $caseMulti.Value -eq '@aibook0320_bot' -and $caseMulti.Note -match '2 行' }

# 2.1 粘贴变体：协议头被吃掉、带查询参数、带井号、末尾斜杠都要能识别。
$caseNoScheme = ConvertFrom-ChatLink 't.me/aibook0320_bot'
Assert-That '无协议头 t.me 链接可识别' { $null -ne $caseNoScheme -and $caseNoScheme.Value -eq '@aibook0320_bot' }
$caseTgMe = ConvertFrom-ChatLink 'telegram.me/aibook0320_bot'
Assert-That 'telegram.me 无协议头可识别' { $null -ne $caseTgMe -and $caseTgMe.Value -eq '@aibook0320_bot' }
$caseQuery = ConvertFrom-ChatLink 'https://t.me/aibook0320_bot?single'
Assert-That '带 ?single 查询参数可识别' { $null -ne $caseQuery -and $caseQuery.Value -eq '@aibook0320_bot' }
$caseStart = ConvertFrom-ChatLink 'https://t.me/aibook0320_bot/1284?start=abc'
Assert-That '消息段+查询参数可识别' { $null -ne $caseStart -and $caseStart.Value -eq '@aibook0320_bot' }
$caseSlash = ConvertFrom-ChatLink 'https://t.me/aibook0320_bot/'
Assert-That '末尾斜杠可识别' { $null -ne $caseSlash -and $caseSlash.Value -eq '@aibook0320_bot' }
$caseHash = ConvertFrom-ChatLink 'https://t.me/c/5612842315#42'
Assert-That 't.me/c 带井号可识别' { $null -ne $caseHash -and $caseHash.Kind -eq 'id' -and $caseHash.Value -eq '5612842315' }
$caseNoSchemeC = ConvertFrom-ChatLink 't.me/c/5612842315/7'
Assert-That '无协议头内部链接可识别' { $null -ne $caseNoSchemeC -and $caseNoSchemeC.Value -eq '5612842315' }
$caseIdTail = ConvertFrom-ChatLink '5612842315-'
Assert-That 'ID 粘上尾巴也能剥出' { $null -ne $caseIdTail -and $caseIdTail.Value -eq '5612842315' }

# 3. Resolve-ChatLinkInput：命中列表时换成带 ID 的下拉项，未命中时保留可解析标识。
$hit = Resolve-ChatLinkInput 'https://t.me/aibook0320_bot'
Assert-That '命中用户名换成下拉项（含 ID）' { $hit.Matched -and $hit.Text -eq 'AI书库 · 搜小说 | private | 8963666418 @aibook0320_bot' }
$hitById = Resolve-ChatLinkInput 'https://t.me/c/5612842315/7'
Assert-That '命中内部链接换成下拉项' { $hitById.Matched -and $hitById.Text -eq '小说保存 2 | channel | 5612842315' }
$miss = Resolve-ChatLinkInput 'https://t.me/unknownchan'
Assert-That '未命中保留原始链接并提示在线解析' { (-not $miss.Matched) -and $miss.Text -eq 'https://t.me/unknownchan' -and $miss.Note -match '在线解析' }
$missReal = Resolve-ChatLinkInput 'https://t.me/huanshexiaoshuo'
Assert-That '未命中时链接原样回填（不被替换成 @用户名）' { (-not $missReal.Matched) -and $missReal.Text -eq 'https://t.me/huanshexiaoshuo' }
$missAt = Resolve-ChatLinkInput '@unknownchan'
Assert-That '未命中的 @用户名原样保留' { (-not $missAt.Matched) -and $missAt.Text -eq '@unknownchan' }
$missId = Resolve-ChatLinkInput '-1009999999999'
Assert-That '未命中的 ID 直接填入' { (-not $missId.Matched) -and $missId.Text -eq '9999999999' }
$invite = Resolve-ChatLinkInput 'https://t.me/+AbCdEf1234'
Assert-That '邀请链接给出可执行提示' { (-not $invite.Matched) -and $invite.Note -match '邀请链接' -and $invite.Note -match '数字 ID' }

# 4. 过滤词：输入链接时下拉列表按 @用户名/ID 过滤，而不是筛成空。
$filterUser = Get-ChatComboFilterText 'https://t.me/aibook0320_bot'
Assert-That '过滤词取 @用户名' { $filterUser -eq '@aibook0320_bot' }
$filterId = Get-ChatComboFilterText 'https://t.me/c/5612842315/7'
Assert-That '过滤词取裸 ID' { $filterId -eq '5612842315' }
$filterRaw = Get-ChatComboFilterText '小说保存'
Assert-That '普通文本原样作过滤词' { $filterRaw -eq '小说保存' }
$filterHalf = Get-ChatComboFilterText 't.me/'
Assert-That '半截链接原样作过滤词（不清空）' { $filterHalf -eq 't.me/' }

# 5. Get-ChatQueryValue：下拉项先摘 ID，链接/@用户名/ID 归一成可查询值，普通文字返回空。
$qOption = Get-ChatQueryValue '小说保存 2 | channel | 5612842315'
Assert-That '下拉项摘出 ID' { $qOption -eq '5612842315' }
$qOptionTopics = Get-ChatQueryValue '小说保存 2 | channel | 5612842315,Topics'
Assert-That '下拉项带 Topics 也能摘出 ID' { $qOptionTopics -eq '5612842315' }
$qLink = Get-ChatQueryValue 'https://t.me/huanshexiaoshuo'
Assert-That '链接归一成 @用户名' { $qLink -eq '@huanshexiaoshuo' }
$qName = Get-ChatQueryValue '小说保存'
Assert-That '普通文字返回空（无法在线解析）' { $qName -eq '' }
Assert-That '两个下拉框都挂了失焦自动解析' {
    ([regex]::Matches($guiText, 'Invoke-ChatComboAutoResolve \$(source|target)Box')).Count -ge 2
}

Write-Output ''
Write-Output ("总计 {0} 项，失败 {1} 项" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
