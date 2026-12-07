# 输入框粘贴断行专项测试
# 覆盖函数：Split-ChannelInputLines / Split-AdminInputLines / ConvertTo-SplitInputText
# 行为约定：逗号、分号、顿号、制表符（Excel 复制）视为分隔；紧贴粘贴的 -100 频道 ID、
#   @用户名、t.me 链接自动断行；频道标题里的空格与普通连字符、完整 t.me URL 不被拆坏。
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
$guiPath = Join-Path $root 'app\run-gui.ps1'
$guiText = Get-Content -LiteralPath $guiPath -Raw -Encoding UTF8

# 1. 从 run-gui.ps1 的 AST 里抽取被测函数，避免为了测试去启动整个 GUI。
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$tokens, [ref]$errors)
$want = @('Split-ChannelInputLines', 'Split-AdminInputLines', 'ConvertTo-SplitInputText')
$loaded = @()
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if (($want -contains $fn.Name) -and ($loaded -notcontains $fn.Name)) {
        . ([scriptblock]::Create($fn.Extent.Text))
        $loaded += $fn.Name
    }
}

Assert-That '三个断行函数都能从脚本中抽出' { $loaded.Count -eq 3 }
Assert-That '断行函数已挂到两个对话框的三个输入框' {
    ([regex]::Matches($guiText, 'ConvertTo-SplitInputText -Text \$sender\.Text')).Count -ge 3
}

Assert-That '逗号分隔的 -100 ID 逐条断行' {
    $text = (1..20 | ForEach-Object { "-10037367834$_" }) -join ','
    (@(Split-ChannelInputLines $text)).Count -eq 20
}
Assert-That '紧贴粘贴的 -100 ID 自动断开' {
    $lines = @(Split-ChannelInputLines '-1003736783454-1005805688445-1005846521898')
    $lines.Count -eq 3 -and $lines[0] -eq '-1003736783454' -and $lines[2] -eq '-1005846521898'
}
Assert-That '紧贴粘贴的 @用户名 自动断开' {
    $lines = @(Split-ChannelInputLines '@bookmall_bot@luode0320')
    $lines.Count -eq 2 -and $lines[1] -eq '@luode0320'
}
Assert-That '换行、逗号、空格混排' {
    $lines = @(Split-ChannelInputLines "-1001111111111, -1002222222222`r`n-1003333333333")
    $lines.Count -eq 3
}
Assert-That '制表符（Excel 复制）拆行' {
    (@(Split-ChannelInputLines "-1001111111111`t-1002222222222")).Count -eq 2
}
Assert-That '标题里的短连字符不拆' {
    $lines = @(Split-ChannelInputLines '章节-1001')
    $lines.Count -eq 1 -and $lines[0] -eq '章节-1001'
}
Assert-That '标题里的空格保留' {
    $lines = @(Split-ChannelInputLines '小说 保存1')
    $lines.Count -eq 1 -and $lines[0] -eq '小说 保存1'
}
Assert-That '完整 t.me URL 不被拆坏' {
    $lines = @(Split-ChannelInputLines 'https://t.me/somechannel')
    $lines.Count -eq 1 -and $lines[0] -eq 'https://t.me/somechannel'
}
Assert-That '管理员数字 ID 不被拆开' {
    $lines = @(Split-AdminInputLines '123456789')
    $lines.Count -eq 1 -and $lines[0] -eq '123456789'
}
Assert-That '管理员逗号、URL、@ 混排' {
    (@(Split-AdminInputLines '@a_bot,https://t.me/b_bot@c_bot')).Count -eq 3
}
Assert-That 'ConvertTo-SplitInputText 保留末尾换行（回车不被吃掉）' {
    (ConvertTo-SplitInputText -Text "-1001111111111,`r`n" -Channels) -eq "-1001111111111`r`n"
}
Assert-That '已是规范格式时原样返回（避免光标跳动）' {
    $text = "-1001111111111`r`n-1002222222222"
    (ConvertTo-SplitInputText -Text $text -Channels) -eq $text
}
Assert-That '空文本返回空' {
    (@(Split-ChannelInputLines '')).Count -eq 0 -and (ConvertTo-SplitInputText -Text '') -eq ''
}
Assert-That '运行入口按断行结果取条目（不再按空行切）' {
    $text = $guiText
    $text -match 'foreach \(\$line in \(Split-ChannelInputLines \$channelsInput\.Text\)\)' -and
    $text -match 'foreach \(\$line in \(Split-AdminInputLines \$adminsInput\.Text\)\)'
}

Write-Output ''
Write-Output ("总计 {0} 项，失败 {1} 项" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
