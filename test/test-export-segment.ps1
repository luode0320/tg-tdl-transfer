$ErrorActionPreference = 'Stop'

# 分段导出集成测试：验证进度回传、分段落盘、checkpoint 完整性、断点续导。
$root = Split-Path -Parent $PSScriptRoot
$content = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$start = $content.IndexOf('function New-TdlJobScript {')
$end = $content.IndexOf('function New-BatchForwardJobScript {', $start)
if ($start -lt 0 -or $end -lt 0) {
    throw 'cannot locate New-TdlJobScript'
}
$tempFile = Join-Path $env:TEMP 'tdl-gui-jobscript.ps1'
[System.IO.File]::WriteAllText($tempFile, $content.Substring($start, $end - $start), [System.Text.UTF8Encoding]::new($true))
. $tempFile

$jobScript = New-TdlJobScript
$Tdl = Join-Path $root 'app\bin\tdl.exe'
$Storage = "type=bolt,path=" + (Join-Path $root 'app\.tdl\data')
$DataDir = Join-Path $root 'app\data'
$activePidPath = Join-Path $DataDir 'active-tdl.pid'
$output = Join-Path $DataDir '_integration.json'

# 1. 目标频道若已无可导出消息（bot 清空历史或停更），后续断言无法成立，跳过而不是报 FAIL。
$probeFile = Join-Path $env:TEMP 'tdl-probe-last.json'
$previousPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    & $Tdl --storage $Storage --ns default chat export --chat '8963666418' --type last --input 1 --output $probeFile 2>$null | Out-Null
}
finally {
    $ErrorActionPreference = $previousPreference
}
$probeCount = 0
if (Test-Path -LiteralPath $probeFile) {
    try {
        $probeCount = @((Get-Content -LiteralPath $probeFile -Raw -Encoding UTF8 | ConvertFrom-Json).messages).Count
    }
    catch {
        $probeCount = 0
    }
}
if ($probeCount -eq 0) {
    Write-Output 'SKIP: 目标频道 8963666418 当前没有可导出消息（历史被清空或已停更），集成用例整体跳过。'
    exit 0
}

function Invoke-TestExport {
    param([string] $Chat, [long] $StartSeconds, [long] $EndSeconds, [int] $MaxMessages, [int] $SegmentMax)

    Remove-Item -LiteralPath $output -Force -ErrorAction SilentlyContinue
    $spec = [pscustomobject]@{
        Chat = $Chat
        StartSeconds = $StartSeconds
        EndSeconds = $EndSeconds
        MaxMessages = $MaxMessages
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lines = @(& $jobScript -Tdl $Tdl -Storage $Storage -Namespace 'default' -ProxyArguments @() -TdlArguments @() `
        -OutputFile $output -ActivePidPath $activePidPath -ExportSpec $spec `
        -SourceId $Chat -SourceName 'test' -SegmentMaxMessages $SegmentMax -SegmentMaxSeconds 1800)
    $sw.Stop()
    $progress = @($lines | Where-Object { ([string]$_).StartsWith('§PROGRESS§') })
    $messages = @()
    if (Test-Path -LiteralPath $output) {
        $json = Get-Content -LiteralPath $output -Raw -Encoding UTF8 | ConvertFrom-Json
        $messages = @($json.messages)
        $complete = [bool]$json.checkpoint.complete
    }
    else {
        $complete = $null
    }
    return [pscustomobject]@{
        Seconds = [int]$sw.Elapsed.TotalSeconds
        LineCount = $lines.Count
        ProgressCount = $progress.Count
        MessageCount = $messages.Count
        Complete = $complete
        Lines = $lines
        Messages = $messages
    }
}

$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

Write-Output '===== TEST 1: 3-day window ====='
$t1 = Invoke-TestExport '8963666418' ([long]($now - 3 * 86400)) ([long]$now) 0 20000
Write-Output ("elapsed {0}s / lines {1} / progress {2} / messages {3} / complete={4}" -f $t1.Seconds, $t1.LineCount, $t1.ProgressCount, $t1.MessageCount, $t1.Complete)
$ids = @($t1.Messages | ForEach-Object { $_.id })
$uniqueIds = @($ids | Sort-Object -Unique)
Write-Output ("unique ids: {0} of {1} => {2}" -f $uniqueIds.Count, $ids.Count, $(if ($ids.Count -eq $uniqueIds.Count) { 'PASS' } else { 'FAIL' }))
$sorted = @($t1.Messages | ForEach-Object { $_.date })
$isSorted = $true
for ($i = 1; $i -lt $sorted.Count; $i++) {
    if ($sorted[$i] -gt $sorted[$i - 1]) { $isSorted = $false; break }
}
Write-Output ("desc order => {0}" -f $(if ($isSorted) { 'PASS' } else { 'FAIL' }))

Write-Output ''
Write-Output '===== TEST 2: last N (N=20) ====='
$t2 = Invoke-TestExport '8963666418' ([long]($now - 3 * 86400)) ([long]$now) 20 20000
Write-Output ("elapsed {0}s / messages {1} / complete={2} => {3}" -f $t2.Seconds, $t2.MessageCount, $t2.Complete, $(if ($t2.MessageCount -le 20 -and $t2.MessageCount -gt 0) { 'PASS' } else { 'FAIL' }))

Write-Output ''
Write-Output '===== TEST 3: resume (segment max 5) ====='
$t3a = Invoke-TestExport '8963666418' ([long]($now - 30 * 86400)) ([long]$now) 0 5
Write-Output ("first pass: messages {0} / complete={1} => {2}" -f $t3a.MessageCount, $t3a.Complete, $(if ($t3a.Complete -eq $false -and $t3a.MessageCount -ge 5) { 'PASS' } else { 'FAIL' }))
$spec = [pscustomobject]@{ Chat = '8963666418'; StartSeconds = [long]($now - 30 * 86400); EndSeconds = [long]$now; MaxMessages = 0 }
$linesResume = @(& $jobScript -Tdl $Tdl -Storage $Storage -Namespace 'default' -ProxyArguments @() -TdlArguments @() `
    -OutputFile $output -ActivePidPath $activePidPath -ExportSpec $spec `
    -SourceId '8963666418' -SourceName 'test' -SegmentMaxMessages 5 -SegmentMaxSeconds 1800)
$resumeNotice = @($linesResume | Where-Object { ([string]$_) -match '检测到上次未完成的导出' })
$resumeSegments = @($linesResume | Where-Object { ([string]$_) -match '已补齐上次导出位置之前的缺口|连续 .* 个空窗口|已到历史尽头' })
$jsonR = Get-Content -LiteralPath $output -Raw -Encoding UTF8 | ConvertFrom-Json
$countAfter = @($jsonR.messages).Count
Write-Output ("resume notice {0} line(s); resume finish reason {1} line(s); messages {2} (was {3})" -f $resumeNotice.Count, $resumeSegments.Count, $countAfter, $t3a.MessageCount)
Write-Output ("resume => {0}" -f $(if ($resumeNotice.Count -ge 1 -and $countAfter -ge $t3a.MessageCount) { 'PASS' } else { 'FAIL' }))
Write-Output '-- resume lines --'
foreach ($l in @($linesResume | Select-Object -First 8)) { Write-Output ("  {0}" -f $l) }

Write-Output ''
Write-Output '===== TEST 4: first lines sample ====='
foreach ($line in @($t1.Lines | Select-Object -First 16)) { Write-Output ("  {0}" -f $line) }
