# 批量频道名称展开测试（PowerShell 侧规则 + 与 Go 侧交叉校验）
# 目的：界面预览用的是 Expand-ChannelTitlesLocal，实际创建用的是 tools/tgm 的 ExpandChannelTitles，
#       两者规则必须完全一致，否则会出现"预览 3 个、实建 5 个"。这里同时验证两处并比对结果。

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:pass = 0
$script:fail = 0
function Assert-True([bool]$condition, [string]$name, [string]$detail = '') {
    if ($condition) {
        $script:pass++
        Write-Output ("[PASS] {0}" -f $name)
    }
    else {
        $script:fail++
        Write-Output ("[FAIL] {0} {1}" -f $name, $detail)
    }
}

$root = Split-Path -Parent $PSScriptRoot

# 1. 从主脚本中抽出 Expand-ChannelTitlesLocal 的源码，在一个干净作用域里定义它。
#    直接 dot-source 整个 run-gui.ps1 会启动窗体和消息循环，无法在测试里使用。
$guiPath = Join-Path $root 'app\run-gui.ps1'
$guiSource = [System.IO.File]::ReadAllText($guiPath, [System.Text.Encoding]::UTF8)
$startMarker = 'function Expand-ChannelTitlesLocal {'
$startIndex = $guiSource.IndexOf($startMarker)
# 1. 用下一个函数声明作为结束边界，避免把整段界面代码一并抽出来。
$endIndex = $guiSource.IndexOf('function Show-NewChannelDialog', $startIndex)
Assert-True ($startIndex -ge 0) '主脚本中能找到 Expand-ChannelTitlesLocal'
Assert-True ($endIndex -gt $startIndex) '能找到函数结束标记'
$functionSource = $guiSource.Substring($startIndex, $endIndex - $startIndex)
. ([scriptblock]::Create($functionSource))

# 2. PowerShell 侧用例，与 tools/tgm/batch_test.go 保持同一批语义。
function Compare-Titles($actual, $expected) {
    if ($actual.Count -ne $expected.Count) { return $false }
    for ($i = 0; $i -lt $expected.Count; $i++) {
        if ($actual[$i] -ne $expected[$i]) { return $false }
    }
    return $true
}

$cases = @(
    @{ Input = '小说保存 13-15'; Expected = @('小说保存 13', '小说保存 14', '小说保存 15') },
    @{ Input = '小说保存13-15'; Expected = @('小说保存13', '小说保存14', '小说保存15') },
    @{ Input = '小说保存 13'; Expected = @('小说保存 13') },
    @{ Input = '小说保存'; Expected = @('小说保存') },
    @{ Input = '测试 3-3'; Expected = @('测试 3') },
    @{ Input = '2024 年度总结'; Expected = @('2024 年度总结') },
    @{ Input = '小说 十三到十五'; Expected = @('小说 十三到十五') },
    @{ Input = '小说 13a'; Expected = @('小说 13a') },
    @{ Input = '小说 1-2,备份'; Expected = @('小说 1', '小说 2', '备份') },
    @{ Input = '小说 1-2,小说 2-3'; Expected = @('小说 1', '小说 2', '小说 3') },
    @{ Input = '章节 01-03'; Expected = @('章节 01', '章节 02', '章节 03') },
    @{ Input = '章节 7-9'; Expected = @('章节 7', '章节 8', '章节 9') },
    @{ Input = '13-15'; Expected = @('13', '14', '15') },
    @{ Input = '小说 保存 13-14'; Expected = @('小说 保存 13', '小说 保存 14') }
)

foreach ($case in $cases) {
    $r = Expand-ChannelTitlesLocal $case.Input
    Assert-True ($null -eq $r.Error) ("[{0}] 无错误" -f $case.Input) ("实际：{0}" -f $r.Error)
    Assert-True (Compare-Titles $r.Titles $case.Expected) ("[{0}] 展开正确" -f $case.Input) ("期望 {0}，实际 {1}" -f ($case.Expected -join '|'), ($r.Titles -join '|'))
}

# 3. 错误场景：倒序、超上限、空输入。
$badCases = @(
    @{ Input = '小说 15-13'; Name = '区间倒序报错' },
    @{ Input = '小说 1-100'; Name = '超过上限报错' },
    @{ Input = '';          Name = '空输入报错' },
    @{ Input = '   ';       Name = '纯空白报错' }
)
foreach ($case in $badCases) {
    $r = Expand-ChannelTitlesLocal $case.Input
    Assert-True (-not [string]::IsNullOrEmpty($r.Error)) $case.Name ("实际未报错，得到 {0}" -f ($r.Titles -join '|'))
}

# 4. 边界：49 个通过、51 个拒绝，不差一。
Assert-True ((Expand-ChannelTitlesLocal 'x 1-49').Titles.Count -eq 49) '49 个应通过'
Assert-True (-not [string]::IsNullOrEmpty((Expand-ChannelTitlesLocal 'x 1-51').Error)) '51 个应被拒绝'

# 5. 与 Go 侧交叉校验：用 tgm --dry-run --json 拿到 titles，逐条比对。
$tgmPath = Join-Path $root 'tools\tgm\tgm.exe'
if (Test-Path -LiteralPath $tgmPath) {
    $crossCases = @('小说保存 13-15', '小说 1-2,备份', '章节 01-03', '测试 3-3', '小说保存', '13-15')
    foreach ($input in $crossCases) {
        # 1. tgm 把日志写 stderr，PowerShell 会把原生命令的 stderr 当成错误记录；
        #    这里临时放宽 ErrorActionPreference，避免 NoEcho 噪音影响断言。
        $previousEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $json = & $tgmPath channel create --title $input --dry-run --json 2>$null
        $ErrorActionPreference = $previousEap
        $goTitles = @()
        $psTitles = @((Expand-ChannelTitlesLocal $input).Titles)
        if (-not [string]::IsNullOrWhiteSpace($json)) {
            try {
                $parsed = $json | ConvertFrom-Json
                $goTitles = @($parsed.titles | Where-Object { $null -ne $_ })
            }
            catch {
                Write-Output ("[FAIL] [{0}] Go 输出无法解析：{1}" -f $input, $_.Exception.Message)
                $script:fail++
                continue
            }
        }
        Assert-True (Compare-Titles $goTitles $psTitles) ("[{0}] Go 与 PowerShell 展开一致" -f $input) ("Go={0} / PS={1}" -f ($goTitles -join '|'), ($psTitles -join '|'))
    }
}
else {
    Write-Output ("[SKIP] 未找到 {0}，跳过跨语言一致性校验（请先在 tools\tgm 执行 go build -o tgm.exe .）" -f $tgmPath)
}

Write-Output ''
Write-Output ("RESULT: pass={0} fail={1}" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
