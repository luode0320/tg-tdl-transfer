$ErrorActionPreference = 'Stop'

# 导出目标条数语义测试：验证"只导出最近 N 条"在有类型筛选时指"筛选后 N 条"。
# 全程使用 test/fake-tdl 的确定性数据集（200 天、每天 1 条、偶数 id 为 .txt），不依赖网络与登录态。
$root = Split-Path -Parent $PSScriptRoot
$guiPath = Join-Path $root 'app\run-gui.ps1'
$content = Get-Content -LiteralPath $guiPath -Raw -Encoding UTF8

# 1. 抽出后台任务脚本（含 Invoke-SegmentedExport 与本地类型判定）。
$jobStart = $content.IndexOf('function New-TdlJobScript {')
$jobEnd = $content.IndexOf('function New-BatchForwardJobScript {', $jobStart)
if ($jobStart -lt 0 -or $jobEnd -lt 0) {
    throw 'cannot locate New-TdlJobScript'
}
$jobText = $content.Substring($jobStart, $jobEnd - $jobStart)
$tempJob = Join-Path $env:TEMP 'tdl-gui-jobscript-typetarget.ps1'
[System.IO.File]::WriteAllText($tempJob, $jobText, [System.Text.UTF8Encoding]::new($true))
. $tempJob

# 2. 抽出界面层的类型判定，用于"两处规则一致"的回归用例。
$outerStart = $content.IndexOf('function Test-ExportMessageType {')
$outerEnd = $content.IndexOf('function Apply-ExportTypeFilter {', $outerStart)
if ($outerStart -lt 0 -or $outerEnd -lt 0) {
    throw 'cannot locate Test-ExportMessageType'
}
$tempOuter = Join-Path $env:TEMP 'tdl-gui-outertype.ps1'
[System.IO.File]::WriteAllText($tempOuter, $content.Substring($outerStart, $outerEnd - $outerStart), [System.Text.UTF8Encoding]::new($true))
. $tempOuter

# 3. 抽出后台任务内的同名规则副本。
$localStart = $jobText.IndexOf('function Test-ExportMessageTypeLocal {')
$localEnd = $jobText.IndexOf('function Invoke-SegmentedExport {', $localStart)
if ($localStart -lt 0 -or $localEnd -lt 0) {
    throw 'cannot locate Test-ExportMessageTypeLocal'
}
$tempLocal = Join-Path $env:TEMP 'tdl-gui-localtype.ps1'
[System.IO.File]::WriteAllText($tempLocal, $jobText.Substring($localStart, $localEnd - $localStart), [System.Text.UTF8Encoding]::new($true))
. $tempLocal

$jobScript = New-TdlJobScript
$fakeTdl = Join-Path $root 'test\fake-tdl\fake-tdl.exe'
if (-not (Test-Path -LiteralPath $fakeTdl)) {
    throw "missing fake tdl: $fakeTdl"
}

# fake-tdl 数据集：2023-11-14 起每天 1 条，共 200 条。
$baseSeconds = 1700000000
$endSeconds = $baseSeconds + 199 * 86400
$workDir = Join-Path $env:TEMP 'tdl-export-type-target'
if (Test-Path -LiteralPath $workDir) {
    Remove-Item -LiteralPath $workDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $workDir | Out-Null
$activePidPath = Join-Path $workDir 'active-tdl.pid'

$script:FailCount = 0
$script:CaseIndex = 0

function Assert-Condition {
    param([bool] $Condition, [string] $Name)

    if ($Condition) {
        Write-Output ("  PASS  {0}" -f $Name)
    }
    else {
        $script:FailCount++
        Write-Output ("  FAIL  {0}" -f $Name)
    }
}

function Invoke-FakeExport {
    param([int] $MaxMessages, [string[]] $TypeFilters, [int] $SegmentMax = 20000, [long] $EndOverride = 0, [switch] $KeepOutput)

    $tag = if (@($TypeFilters).Count -eq 0) { 'all' } else { (@($TypeFilters) -join '-') }
    $output = Join-Path $workDir ("out-{0}-{1}.json" -f $MaxMessages, $tag)
    if (-not $KeepOutput) {
        Remove-Item -LiteralPath $output -Force -ErrorAction SilentlyContinue
    }
    $rangeEnd = if ($EndOverride -gt 0) { $EndOverride } else { $endSeconds }

    $spec = [pscustomobject]@{
        Chat         = '123456789'
        StartSeconds = [long]0
        EndSeconds   = [long]$rangeEnd
        MaxMessages  = $MaxMessages
        TypeFilters  = @($TypeFilters)
    }
    $lines = @(& $jobScript -Tdl $fakeTdl -Storage 'type=bolt,path=unused' -Namespace 'default' `
        -ProxyArguments @() -TdlArguments @() -OutputFile $output -ActivePidPath $activePidPath `
        -ExportSpec $spec -SourceId '123456789' -SourceName 'fake' `
        -SegmentMaxMessages $SegmentMax -SegmentMaxSeconds 0)

    $messages = @()
    $complete = $null
    if (Test-Path -LiteralPath $output) {
        $payload = Get-Content -LiteralPath $output -Raw -Encoding UTF8 | ConvertFrom-Json
        $messages = @($payload.messages)
        $complete = [bool]$payload.checkpoint.complete
    }
    return [pscustomobject]@{
        Lines    = $lines
        Log      = ($lines -join "`n")
        Messages = $messages
        Count    = $messages.Count
        Complete = $complete
    }
}

Write-Output '===== TEST 1: 最近 10 条 + 类型 txt => 输出 10 条 txt ====='
$t1 = Invoke-FakeExport -MaxMessages 10 -TypeFilters @('txt')
$txtHits = @($t1.Messages | Where-Object { [string]$_.file -match '\.txt$' }).Count
Write-Output ("  messages {0} / txt {1} / complete {2}" -f $t1.Count, $txtHits, $t1.Complete)
Assert-Condition ($t1.Count -eq 10) '筛选后正好 10 条（不是原始 10 条里混图片）'
Assert-Condition ($txtHits -eq 10) '10 条全部为 .txt'
Assert-Condition ($t1.Log -match '已达到目标命中条数 10') '日志报告达到目标命中条数'
Assert-Condition ($t1.Log -match '导出口径') '日志说明本次口径为筛选后条数'
$scanned = [int]([regex]::Match($t1.Log, '原始扫描 (\d+) 条').Groups[1].Value)
Write-Output ("  原始扫描 {0} 条" -f $scanned)
Assert-Condition ($scanned -gt 10) '为凑够命中数，原始扫描条数大于目标数'

Write-Output ''
Write-Output '===== TEST 2: 最近 10 条 + 不筛选 => 行为保持旧语义 ====='
$t2 = Invoke-FakeExport -MaxMessages 10 -TypeFilters @()
$jpgHits = @($t2.Messages | Where-Object { [string]$_.file -match '\.jpg$' }).Count
Write-Output ("  messages {0} / jpg {1}" -f $t2.Count, $jpgHits)
Assert-Condition ($t2.Count -eq 10) '无筛选仍输出 10 条'
Assert-Condition ($jpgHits -gt 0) '无筛选取原始最近 10 条（含图片）'
Assert-Condition (-not ($t2.Log -match '导出口径')) '无筛选时不打印筛选口径'

Write-Output ''
Write-Output '===== TEST 3: 最近 100 条 + 类型 txt => 跨段补导到 100 条 ====='
$t3 = Invoke-FakeExport -MaxMessages 100 -TypeFilters @('txt')
$txtHits3 = @($t3.Messages | Where-Object { [string]$_.file -match '\.txt$' }).Count
Write-Output ("  messages {0} / txt {1}" -f $t3.Count, $txtHits3)
Assert-Condition ($t3.Count -eq 100) '跨多段补导后凑满 100 条'
Assert-Condition ($txtHits3 -eq 100) '100 条全部为 .txt'
Assert-Condition ($t3.Log -match '原始扫描 200 条，类型筛选后 100 条') '日志如实报告扫描量与筛选结果'

Write-Output ''
Write-Output '===== TEST 4: 目标 1000 条 + 类型 epub（数据中不存在）=> 如实报告不足 ====='
$t4 = Invoke-FakeExport -MaxMessages 1000 -TypeFilters @('epub')
Write-Output ("  messages {0}" -f $t4.Count)
Assert-Condition ($t4.Count -eq 0) '没有任何命中时不伪造记录'
Assert-Condition ($t4.Log -match '类型筛选后 0 条') '日志明确写出筛选后为 0'

Write-Output ''
Write-Output '===== TEST 5: 界面层与后台任务内类型规则一致 ====='
$probeFile = Join-Path $workDir 'probe-all.json'
& $fakeTdl chat export --input "0,$endSeconds" --output $probeFile --chat 123456789 | Out-Null
$probeMessages = @((Get-Content -LiteralPath $probeFile -Raw -Encoding UTF8 | ConvertFrom-Json).messages)
Write-Output ("  probe messages {0}" -f $probeMessages.Count)
$filterSets = @(@(), @('txt'), @('epub'), @('video'), @('novel'), @('text'), @('mp4'), @('txt', 'epub'))
$mismatch = 0
foreach ($set in $filterSets) {
    foreach ($message in $probeMessages) {
        $outer = Test-ExportMessageType $message $set
        $inner = Test-ExportMessageTypeLocal $message $set
        if ($outer -ne $inner) {
            $mismatch++
            if ($mismatch -le 3) {
                Write-Output ("    mismatch filter=[{0}] id={1} file={2} outer={3} inner={4}" -f ($set -join ','), $message.id, $message.file, $outer, $inner)
            }
        }
    }
}
Write-Output ("  mismatches {0}" -f $mismatch)
Assert-Condition ($mismatch -eq 0) '两处类型判定逐条一致（8 组筛选 x 200 条）'

Write-Output ''
Write-Output '===== TEST 6: 单段上限中断时不裁剪，保留续导基底 ====='
# 窗口上界压到倒数第 2 条（id=199，图片），单段上限设为 1，首段即触发中断。
$partialEnd = $baseSeconds + 198 * 86400
$t6 = Invoke-FakeExport -MaxMessages 99 -TypeFilters @('txt') -SegmentMax 1 -EndOverride $partialEnd
$rawJpg6 = @($t6.Messages | Where-Object { [string]$_.file -match '\.jpg$' }).Count
Write-Output ("  messages {0} / jpg {1} / complete {2}" -f $t6.Count, $rawJpg6, $t6.Complete)
Assert-Condition ($t6.Complete -eq $false) '中断态标记为未完成'
Assert-Condition ($rawJpg6 -gt 0) '未裁剪类型，原始记录仍在（否则续导会丢数据）'
Assert-Condition ($t6.Log -match '达到单段上限') '日志说明因单段上限中断'

Write-Output ''
Write-Output '===== TEST 7: 从断点续导后仍能凑满筛选后的 99 条 ====='
$t7 = Invoke-FakeExport -MaxMessages 99 -TypeFilters @('txt') -SegmentMax 20000 -EndOverride $partialEnd -KeepOutput
$txtHits7 = @($t7.Messages | Where-Object { [string]$_.file -match '\.txt$' }).Count
Write-Output ("  messages {0} / txt {1} / complete {2}" -f $t7.Count, $txtHits7, $t7.Complete)
Assert-Condition ($t7.Log -match '检测到上次未完成的导出') '识别到上次未完成并续导'
Assert-Condition ($t7.Count -eq 99) '续导后凑满 99 条'
Assert-Condition ($txtHits7 -eq 99) '99 条全部为 .txt'

Write-Output ''
if ($script:FailCount -eq 0) {
    Write-Output 'RESULT: ALL PASS'
    exit 0
}
Write-Output ("RESULT: {0} FAIL" -f $script:FailCount)
exit 1
