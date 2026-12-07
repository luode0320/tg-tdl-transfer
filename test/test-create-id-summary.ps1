# 批量创建频道「结束时汇总打印频道 ID」专项测试
# 覆盖：Go 侧一行一个输出成功 ID、失败项不入清单、部分失败单独提示、GUI 侧 ID 行不加时间戳。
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
$mainGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\main.go') -Raw -Encoding UTF8
$gui = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$finishBody = [regex]::Match($mainGo, 'func finishBatch\([\s\S]*?\r?\n\}').Value

Assert-That '已截取到 finishBatch 函数体' { $finishBody.Length -gt 400 }

# 1. Go 侧：收尾阶段必须有一行一个的 ID 清单。
Assert-That '存在「创建成功的频道 ID」汇总标题' { $finishBody -match '创建成功的频道 ID' }
Assert-That '标题带数量且说明一行一个' { $finishBody -match '共 %d 个，一行一个' }
Assert-That 'ID 单独成行输出（logf "%d"）' { $finishBody -match 'logf\("%d", c\.ChannelID\)' }
Assert-That '清单只在有成功频道时输出' {
    $finishBody -match 'if okCount > 0 \{[\s\S]{0,400}创建成功的频道 ID'
}
Assert-That '清单口径与「成功」一致（ID 非 0 且无错误）' {
    $block = [regex]::Match($finishBody, '创建成功的频道 ID[\s\S]{0,300}').Value
    $block -match 'c\.ChannelID != 0 && c\.Error == ""'
}
Assert-That '汇总块位于逐条明细之后' {
    $detailIndex = $finishBody.IndexOf('[部分失败]')
    $summaryIndex = $finishBody.IndexOf('创建成功的频道 ID')
    $detailIndex -ge 0 -and $summaryIndex -gt $detailIndex
}
Assert-That '部分失败另有提示且计入独立计数' {
    $finishBody -match 'partialCount\+\+' -and $finishBody -match '另有 %d 个频道已创建但后续步骤失败'
}
Assert-That '不再用总数减成功数误算部分失败' { -not ($finishBody -match 'len\(output\.Channels\) - okCount') }

# 2. Go 单测：覆盖全成功、混合、全失败、中断四种场景。
$testGoPath = Join-Path $root 'tools\tgm\finish_batch_test.go'
Assert-That '新增 finish_batch_test.go' { Test-Path -LiteralPath $testGoPath }
if (Test-Path -LiteralPath $testGoPath) {
    $testGo = Get-Content -LiteralPath $testGoPath -Raw -Encoding UTF8
    Assert-That '单测覆盖全成功逐行输出' { $testGo -match 'func TestFinishBatchPrintsIdsOnePerLine' }
    Assert-That '单测覆盖失败项不入清单' { $testGo -match 'func TestFinishBatchSkipsFailedChannels' }
    Assert-That '单测覆盖全失败不出清单' { $testGo -match 'func TestFinishBatchNoSuccessNoIdBlock' }
    Assert-That '单测覆盖中断仍列已建 ID' { $testGo -match 'func TestFinishBatchKeepsIdsAfterInterrupt' }
}

# 3. GUI 侧：纯 ID 行不带时间戳，保证框选后可直接复用。
Assert-That 'Add-Log 新增 -NoTimestamp 开关' { $gui -match 'function Add-Log \{\s*param\(\[string\] \$Text, \[switch\] \$NoTimestamp\)' }
Assert-That '-NoTimestamp 时不拼接时间戳' {
    $gui -match 'if \(\$NoTimestamp\) \{[\s\S]{0,160}Environment\]::NewLine'
}
Assert-That '默认仍保留时间戳前缀' { $gui -match '\[\{0\}\] \{1\}\{2\}' }
Assert-That '新增 Add-ProcessLine 统一入口' { $gui -match 'function Add-ProcessLine \{' }
Assert-That '纯数字行判定为频道 ID' { $gui -match '\^\\d\{6,\}\$' }
Assert-That 'ID 行调用 Add-Log -NoTimestamp' { $gui -match 'Add-Log \$trimmed -NoTimestamp' }
Assert-That '流式读取改用 Add-ProcessLine' { $gui -match 'Add-ProcessLine \$line' }
Assert-That '不再直接 Add-Log \$line.Trim 绕过判定' { -not ($gui -match 'Add-Log \$line\.Trim\(\)') }
Assert-That 'Add-ProcessLine 定义先于调用' {
    $defIndex = $gui.IndexOf('function Add-ProcessLine {')
    $callIndex = $gui.IndexOf('Add-ProcessLine $line')
    $defIndex -ge 0 -and $callIndex -gt $defIndex
}

# 4. 实测：finishBatch 单测必须真跑通。
$goDir = Join-Path $root 'tools\tgm'
if (Test-Path -LiteralPath (Join-Path $goDir 'go.mod')) {
    Push-Location $goDir
    try {
        $testOutput = & go test -run 'TestFinishBatch' . 2>&1 | Out-String
    }
    finally {
        Pop-Location
    }
    Assert-That '实测 go test TestFinishBatch 通过' { $testOutput -match '^ok\s' }
}

Write-Output ''
Write-Output ('共 {0} 项，失败 {1} 项，跳过 0 项' -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
