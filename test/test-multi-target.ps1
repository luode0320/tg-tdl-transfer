# 多目标并发转发测试
# 覆盖三件事：
#   1. 界面与任务链路的静态约定（按钮、模式映射、会话副本、PID 收集、历史键、跳过识别）；
#   2. 轮询分发：消息按模分配，目标之间不重复、条数相差不超过 1；
#   3. 每个目标都发全部 + 真并发：用 fake-tdl 的 S/E 调用日志还原实际并行度。
# 全程使用 test/fake-tdl，不依赖网络与登录态。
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
$content = Get-Content -LiteralPath $guiPath -Raw -Encoding UTF8

$jobStart = $content.IndexOf('function New-MultiTargetForwardJobScript {')
$jobEnd = $content.IndexOf('$form = New-Object System.Windows.Forms.Form', $jobStart)
if ($jobStart -lt 0 -or $jobEnd -le $jobStart) {
    throw '未找到多目标转发任务脚本'
}
$jobText = $content.Substring($jobStart, $jobEnd - $jobStart)
$tempJob = Join-Path $env:TEMP 'tdl-gui-multitarget-job.ps1'
[System.IO.File]::WriteAllText($tempJob, $jobText, (New-Object System.Text.UTF8Encoding($true)))
. $tempJob
$jobScript = New-MultiTargetForwardJobScript

# ---------------------------------------------------------------- 静态约定
# 2026-12-06 23:15 回归：作业脚本变量漏初始化会让 Start-GuiJob 收到 null ScriptBlock，
#   点击「开始转发」直接抛 ThreadException（crash.log: 无法将参数绑定到参数 ScriptBlock）。
Assert-That '多目标作业脚本变量已初始化' { $content -match '\$multiTargetForwardJobScript\s*=\s*New-MultiTargetForwardJobScript' }
Assert-That '多目标按钮使用已初始化的作业脚本' { $content -match 'Start-GuiJob ''多目标转发'' \$multiTargetForwardJobScript' }
Assert-That '多目标转发按钮存在' { $content -match '\$multiTargetButton\.Text = ''多目标转发''' }
Assert-That '按钮打开多目标对话框' { $content -match '\$multiTargetButton\.Add_Click\(\{\s*Show-MultiTargetDialog' }
Assert-That '界面可选两种分发方式' {
    $content -match '每个目标都发全部（消息重复）' -and $content -match '轮询分发（消息不重复）'
}
# 2026-12-07 默认值回归：默认必须选中「轮询分发（消息不重复）」（索引 1），
#   索引 0 是广播语义，会让同一批消息重复发到每个目标。
Assert-That '分发方式默认选中轮询（消息不重复）' { $content -match '\$targetModeBox\.SelectedIndex = 1' }
Assert-That '分发方式默认索引不是 0' { -not ($content -match '\$targetModeBox\.SelectedIndex = 0') }
Assert-That '界面把选择映射为 fanout/roundrobin' {
    $content -match "\`$splitMode = if \(\`$targetModeBox\.SelectedIndex -eq 1\) \{ 'roundrobin' \} else \{ 'fanout' \}"
}
Assert-That '轮询切分按目标数取模' {
    $jobText -match 'for \(\$index = \$TargetIndex; \$index -lt \$items\.Count; \$index \+= \$TargetCount\)'
}
Assert-That '每个目标复制独立会话副本' {
    $jobText -match 'Copy-Item -LiteralPath \$sessionFile' -and $jobText -match '"type=bolt,path=\$storageDir"'
}
Assert-That '并发上限按目标数裁剪' {
    $jobText -match '\$MaxParallel = \[Math\]::Min\(\[int\]\$MaxParallel, \$targetList\.Count\)'
}
Assert-That '同一目标串行、不同目标并行' {
    $jobText -match '@\(\$running\.ToArray\(\) \| Where-Object \{ \$_\.TargetIndex -eq \$planIndex \}\)\.Count -gt 0'
}
Assert-That 'PID 文件按行记录全部并发进程' {
    $jobText -match '\$pidText = \(\$running\.ToArray\(\) \| ForEach-Object \{ \$_\.Process\.Id \}\) -join "`r`n"'
}
Assert-That '停止任务时逐个清理 PID' {
    $content -match 'foreach \(\$line in \(\$pidText -split "\[`r`n\]\+"\)\)'
}
Assert-That '每个目标独立历史键' { $jobText -match '\$historyKey = "\{0\}\|\{1\}" -f \$payload\.id, \$target' }
Assert-That '超时重试一次后跳过' {
    $jobText -match 'if \(\$timedOut -and -not \$batch\.Retried\)' -and $jobText -match '\$plan\.NextIndex--'
}
Assert-That '多目标限流退避：超时先判定为限流' {
    $jobText -match '\$consecutiveTimeouts\+\+' -and $jobText -match 'Get-FloodWaitBackoffSeconds \$consecutiveTimeouts'
}
Assert-That '多目标限流退避：暂停期间不发起请求' {
    $jobText -match 'function Wait-FloodBackoff \{' -and $jobText -match 'Wait-FloodBackoff \$backoffSeconds'
}
Assert-That '多目标显式限流信号也走退避' {
    $jobText -match '\$floodSignal = Test-FloodWaitSignal \$rawLines'
}
Assert-That '多目标成功批次清零退避' { $jobText -match '\$consecutiveTimeouts = 0' }
Assert-That 'GUI 能识别带目标前缀的跳过行' { $content -match 'if \(\$lineText\.Contains\(''\[跳过\]''\)\)' }
Assert-That '目标清单去重' { $jobText -match 'if \(\$seenTargets\.ContainsKey\(\$key\)\)' }

# ---------------------------------------------------------------- 行为验证
$fakeTdl = Join-Path $root 'test\fake-tdl\fake-tdl.exe'
if (-not (Test-Path -LiteralPath $fakeTdl)) {
    throw "缺少 fake-tdl：$fakeTdl（在 test\fake-tdl 下执行 go build -o fake-tdl.exe .）"
}

function New-Fixture {
    param([string] $Name, [int] $MessageCount)

    $dir = Join-Path $env:TEMP ("multi-target-" + $Name)
    if (Test-Path -LiteralPath $dir) {
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
    $dataDir = Join-Path $dir 'data'
    $storageDir = Join-Path $dir 'storage'
    New-Item -ItemType Directory -Force -Path $dataDir, $storageDir | Out-Null
    # 1. 会话副本只做文件复制，不校验内容；写一个占位文件即可验证隔离链路。
    [System.IO.File]::WriteAllText((Join-Path $storageDir 'default'), 'fake-session', (New-Object System.Text.UTF8Encoding($false)))

    $messages = @()
    for ($index = 1; $index -le $MessageCount; $index++) {
        $messages += [ordered]@{ id = $index; type = 'messageText'; date = (1700000000 + $index) }
    }
    $payload = [ordered]@{ id = 99887766; messages = $messages }
    $exportPath = Join-Path $dir 'source.json'
    [System.IO.File]::WriteAllText($exportPath, ($payload | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))

    return [pscustomobject]@{
        Dir        = $dir
        DataDir    = $dataDir
        StorageDir = $storageDir
        ExportPath = $exportPath
        CallLog    = (Join-Path $dir 'calls.log')
    }
}

function Invoke-MultiJob {
    param(
        $Fixture,
        [string] $Targets,
        [string] $SplitMode,
        [int] $BatchSize,
        [int] $MaxParallel,
        [int] $TimeoutSeconds = 8,
        [int] $SleepMs = 600,
        [int] $Total = 0
    )

    $env:FAKE_TDL_CALL_LOG = $Fixture.CallLog
    $env:FAKE_TDL_FORWARD_SLEEP_MS = [string]$SleepMs
    $script:effectiveTotal = if ($Total -gt 0) { $Total } else { 10 }

    $job = Start-Job -ScriptBlock $jobScript -ArgumentList @(
        $fakeTdl, 'type=bolt,path=stub', $Fixture.StorageDir, 'default', $Fixture.DataDir, $Fixture.ExportPath,
        $Targets, $SplitMode, $script:effectiveTotal, $BatchSize, 'clone', $false, $false, $false, 0, $false,
        @(), (Join-Path $Fixture.Dir 'active-tdl.pid'), $TimeoutSeconds, $MaxParallel, 1000, 0,
        # 2026-12-06 限流退避参数与 tdl 速率控制（退避基数 0 表示测试里不真的等待）。
        0, 0, 2, 1, 1, 0
    )
    # 1. 任务卡住时不能无限等：超时先取缓冲区再强停，避免整套测试被一个挂死的任务拖垮。
    $finished = Wait-Job -Job $job -Timeout 90
    $output = if ($finished) { @(Receive-Job -Job $job -ErrorAction SilentlyContinue) } else { @(Receive-Job -Job $job -Keep -ErrorAction SilentlyContinue) }
    $state = $job.State
    if (-not $finished) {
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        $state = 'Stopped'
    }
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); State = $state }
}

function Get-WorkerRoot {
    param($Fixture)
    $dirs = @(Get-ChildItem -LiteralPath $Fixture.DataDir -Directory -Filter 'multi-forward-*' | Sort-Object Name)
    if ($dirs.Count -eq 0) { return $null }
    return $dirs[$dirs.Count - 1].FullName
}

function Get-TargetIds {
    param($Fixture, [string] $TargetFolder)

    $workerRoot = Get-WorkerRoot $Fixture
    if (-not $workerRoot) { return @() }
    $folder = Join-Path $workerRoot $TargetFolder
    if (-not (Test-Path -LiteralPath $folder)) { return @() }
    $ids = @()
    foreach ($file in @(Get-ChildItem -LiteralPath $folder -File -Filter 'batch-*.json' | Sort-Object Name)) {
        $payload = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        $ids += @($payload.messages | ForEach-Object { [int]$_.id })
    }
    return $ids
}

function Get-BatchFileCount {
    param($Fixture, [string] $TargetFolder)

    $workerRoot = Get-WorkerRoot $Fixture
    if (-not $workerRoot) { return 0 }
    $folder = Join-Path $workerRoot $TargetFolder
    if (-not (Test-Path -LiteralPath $folder)) { return 0 }
    return @(Get-ChildItem -LiteralPath $folder -File -Filter 'batch-*.json').Count
}

function Get-MaxConcurrency {
    param([string] $Path)

    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $events = @()
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $parts = $line -split '\|'
        if ($parts.Count -lt 4) { continue }
        $delta = if ($parts[0] -eq 'S') { 1 } else { -1 }
        $events += [pscustomobject]@{ Time = [long]$parts[3]; Delta = $delta }
    }
    # 1. 同一毫秒内先算「开始」再算「结束」，避免把紧邻交接误判成串行。
    $sorted = @($events | Sort-Object -Property @{ Expression = 'Time' }, @{ Expression = 'Delta'; Descending = $true })
    $current = 0
    $max = 0
    foreach ($event in $sorted) {
        $current += $event.Delta
        if ($current -gt $max) { $max = $current }
    }
    return $max
}

# 场景 1：轮询分发（3 个目标、10 条、每批 2 条、并发 3）。
$fixtureA = New-Fixture 'roundrobin' 10
$resultA = Invoke-MultiJob -Fixture $fixtureA -Targets "@alpha_chan`n@beta_chan`n@gamma_chan" -SplitMode 'roundrobin' -BatchSize 2 -MaxParallel 3 -Total 10
$idsA1 = @(Get-TargetIds $fixtureA 'target-01')
$idsA2 = @(Get-TargetIds $fixtureA 'target-02')
$idsA3 = @(Get-TargetIds $fixtureA 'target-03')

Assert-That '轮询：目标1 拿到第 1/4/7/10 条' { (($idsA1 | Sort-Object -Property { [int]$_ }) -join ',') -eq '1,4,7,10' }
Assert-That '轮询：目标2 拿到第 2/5/8 条' { (($idsA2 | Sort-Object -Property { [int]$_ }) -join ',') -eq '2,5,8' }
Assert-That '轮询：目标3 拿到第 3/6/9 条' { (($idsA3 | Sort-Object -Property { [int]$_ }) -join ',') -eq '3,6,9' }
Assert-That '轮询：三目标并集 10 条且不重复' {
    $union = @($idsA1 + $idsA2 + $idsA3)
    $union.Count -eq 10 -and @($union | Select-Object -Unique).Count -eq 10
}
Assert-That '轮询：每目标批次文件数正确' {
    (Get-BatchFileCount $fixtureA 'target-01') -eq 2 -and (Get-BatchFileCount $fixtureA 'target-02') -eq 2
}
Assert-That '每个目标都有独立会话副本' {
    $workerRoot = Get-WorkerRoot $fixtureA
    (Test-Path -LiteralPath (Join-Path $workerRoot 'storage-01\default')) -and
    (Test-Path -LiteralPath (Join-Path $workerRoot 'storage-03\default'))
}
Assert-That '轮询：历史按目标分别落盘' {
    $history = Get-Content -LiteralPath (Join-Path $fixtureA.DataDir 'forward-history.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    @($history.'99887766|@alpha_chan').Count -eq 4 -and @($history.'99887766|@beta_chan').Count -eq 3
}
Assert-That '轮询：日志带目标前缀' { $resultA.Text -match '\[目标1 @alpha_chan\] 第 1/2 批' }

# 场景 2：每个目标都发全部（2 个目标、10 条、每批 5 条、并发 2）——同时验证真实并行度。
$fixtureB = New-Fixture 'fanout' 10
$resultB = Invoke-MultiJob -Fixture $fixtureB -Targets "@alpha_chan`n@beta_chan" -SplitMode 'fanout' -BatchSize 5 -MaxParallel 2 -Total 10
$idsB1 = @(Get-TargetIds $fixtureB 'target-01')
$idsB2 = @(Get-TargetIds $fixtureB 'target-02')

Assert-That '扇出：目标1 收到全部 10 条' { (($idsB1 | Sort-Object -Property { [int]$_ }) -join ',') -eq '1,2,3,4,5,6,7,8,9,10' }
Assert-That '扇出：目标2 收到全部 10 条' { (($idsB2 | Sort-Object -Property { [int]$_ }) -join ',') -eq '1,2,3,4,5,6,7,8,9,10' }
Assert-That '扇出：每目标各自 2 批' {
    (Get-BatchFileCount $fixtureB 'target-01') -eq 2 -and (Get-BatchFileCount $fixtureB 'target-02') -eq 2
}
Assert-That '扇出：两个目标确实并发执行' { (Get-MaxConcurrency $fixtureB.CallLog) -ge 2 }
Assert-That '扇出：历史两个目标都记满 10 条' {
    $history = Get-Content -LiteralPath (Join-Path $fixtureB.DataDir 'forward-history.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    @($history.'99887766|@alpha_chan').Count -eq 10 -and @($history.'99887766|@beta_chan').Count -eq 10
}

# 场景 3：批内挂起触发超时 -> 重试一次 -> 跳过该批继续（2 个目标、8 条、每批 2 条、超时 2 秒）。
$fixtureC = New-Fixture 'timeout' 8
$env:FAKE_TDL_HANG_IDS = '3'
$resultC = Invoke-MultiJob -Fixture $fixtureC -Targets "@alpha_chan`n@beta_chan" -SplitMode 'fanout' -BatchSize 2 -MaxParallel 2 -TimeoutSeconds 2 -SleepMs 100 -Total 8
Remove-Item Env:FAKE_TDL_HANG_IDS -ErrorAction SilentlyContinue
$idsC1 = @(Get-TargetIds $fixtureC 'target-01')

Assert-That '超时：日志出现跳过标记' { $resultC.Text -match '\[跳过\]' }
Assert-That '超时：限流判定提示出现' {
    $resultC.Text -match '判定为限流'
}
Assert-That '超时：重试提示只出现一次' {
    ([regex]::Matches($resultC.Text, '限流窗口已过，重新执行当前批次')).Count -eq 2
}
Assert-That '超时：跳过后续批次仍然跑完' {
    (Get-BatchFileCount $fixtureC 'target-01') -eq 4 -and $resultC.Text -match '第 4/4 批完成'
}
Assert-That '超时：有跳过时以非零状态收尾' { $resultC.State -eq 'Failed' }
Assert-That '超时：跳过批次不写入历史' {
    $history = Get-Content -LiteralPath (Join-Path $fixtureC.DataDir 'forward-history.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $saved = @($history.'99887766|@alpha_chan')
    $saved.Count -eq 6 -and ($saved -notcontains '3' -and $saved -notcontains '4')
}

Remove-Item Env:FAKE_TDL_CALL_LOG -ErrorAction SilentlyContinue
Remove-Item Env:FAKE_TDL_FORWARD_SLEEP_MS -ErrorAction SilentlyContinue

Write-Output ''
Write-Output ("共 {0} 项，失败 {1} 项。" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
