# 单批超时/失败跳过行为测试
# 覆盖：超时重试有限次后跳过、非超时失败跳过、跳过批次不写入历史、收尾汇总、GUI 侧不误报「完成」。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File test\test-forward-skip-batch.ps1
# 依赖：test\fake-tdl\fake-tdl.exe（已编译）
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
$gui = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$fakeTdl = Join-Path $root 'test\fake-tdl\fake-tdl.exe'
if (-not (Test-Path -LiteralPath $fakeTdl)) {
    Write-Output "缺少 $fakeTdl，请先在 test\fake-tdl 下执行 go build -o fake-tdl.exe ."
    exit 1
}

# 1. 只截取转发后台任务脚本并加载，避免加载整个 GUI。
$script:ScriptRoot = $root
$jobStart = $gui.IndexOf('function New-BatchForwardJobScript')
$jobEnd = $gui.IndexOf('# [参数] $Message: 导出的单条消息对象', $jobStart)
if ($jobEnd -lt 0) { $jobEnd = $gui.IndexOf('$form = New-Object System.Windows.Forms.Form', $jobStart) }
$jobScriptText = $gui.Substring($jobStart, $jobEnd - $jobStart)
$tempScript = Join-Path $env:TEMP ('fwd-job-' + [Guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($tempScript, $jobScriptText, (New-Object System.Text.UTF8Encoding $true))
. $tempScript
$jobScript = New-BatchForwardJobScript

$script:passCount += 1
Write-Output ("{0,-52} PASS" -f '已加载转发任务脚本')

# 2. 构造 5 批 × 3 条的导出数据：被注入的批次用 message id 标识。
$workDir = Join-Path $env:TEMP ('fwd-skip-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $workDir | Out-Null
$dataDir = Join-Path $workDir 'data'
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
$exportPath = Join-Path $workDir 'source-chat.json'

$messages = @()
for ($i = 1; $i -le 30; $i++) {
    $messages += [ordered]@{ id = $i; type = 'messageText'; file = ''; date = 1796000000 + $i }
}
$payload = [ordered]@{ id = 2073138396; messages = $messages }
[System.IO.File]::WriteAllText($exportPath, ($payload | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding $false))

# [参数] $HangIds/$FailIds：注入挂起或失败的 message id；$TimeoutSeconds：单批硬超时。
#   $BatchSize/$Total：每批条数与转发条数；默认 5 批 × 3 条，供断言使用。
# [返回] 任务输出行数组。
# 注意：#5. 挂起批次会让进程被 Kill，任务脚本必须以子进程方式执行，否则 trap 语义会波及本测试进程。
function Invoke-Forward {
    param(
        [string] $HangIds = '',
        [string] $FailIds = '',
        [int] $TimeoutSeconds = 4,
        [int] $BatchSize = 3,
        [int] $Total = 15
    )

    $runnerPath = Join-Path $workDir 'run-forward.ps1'
    # 注意：#5. 任务脚本自身调用 [Environment]::Exit 标记部分完成，外部管道重定向会在子进程退出时
    #   卡住（实测 Start-Process -Wait 与 *> 均会挂住），因此由 runner 自己把输出写进文件。
    $runner = @'
param($JobScriptPath, $Tdl, $Storage, $Namespace, $DataDir, $ExportPath, $Target, $Total, $BatchSize, $TimeoutSeconds)
# 注意：不能与外层测试脚本的同名变量共用作用域（实测 $BatchSize 会被外层覆盖），
#   这里先用带前缀的局部变量接住参数，再显式绑定，避免参数绑定受动态作用域影响。
$rTotal = [int]$Total
$rBatchSize = [int]$BatchSize
$rTimeout = [int]$TimeoutSeconds
$outPath = Join-Path $DataDir 'forward-real-out.txt'
. $JobScriptPath
$jobScript = New-BatchForwardJobScript
function Write-Out([string] $Message) { [System.IO.File]::AppendAllText($outPath, $Message + "`r`n", (New-Object System.Text.UTF8Encoding $false)) }
try {
    & $jobScript -Tdl $Tdl -Storage $Storage -Namespace $Namespace -DataDir $DataDir `
        -ExportPath $ExportPath -Target $Target -Total $rTotal -BatchSize $rBatchSize -Mode 'clone' `
        -DryRun $false -Reverse $false -Silent $false -DelaySeconds 0 `
        -SkipHistory $false -ClearHistory $false -ProxyArguments @() `
        -ActivePidPath (Join-Path $DataDir 'active.pid') -BatchTimeoutSeconds $rTimeout `
        -SegmentSize 1000 -SegmentDelaySeconds 0 `
        -FloodWaitBaseSeconds 0 -FloodWaitMaxSeconds 0 -FloodWaitThreshold 2 `
        -ForwardThreads 1 -ForwardLimit 1 -ForwardDelayMilliseconds 0 6>&1 | ForEach-Object { Write-Out $_.ToString() }
}
catch {
    Write-Out ("任务异常：" + $_.Exception.Message)
}
'@
    [System.IO.File]::WriteAllText($runnerPath, $runner, (New-Object System.Text.UTF8Encoding $true))

    $historyPath = Join-Path $dataDir 'forward-history.json'
    $realOutPath = Join-Path $dataDir 'forward-real-out.txt'
    Remove-Item -LiteralPath $historyPath, $realOutPath -Force -ErrorAction SilentlyContinue
    $env:FAKE_TDL_HANG_IDS = $HangIds
    $env:FAKE_TDL_FAIL_IDS = $FailIds
    try {
        # 直接用 ProcessStartInfo 起子进程（不重定向、不等待句柄），避免任何管道回收问题。
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = (Join-Path $PSHOME 'powershell.exe')
        $startInfo.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$runnerPath`" `"$tempScript`" `"$fakeTdl`" type=bolt,path=x default `"$dataDir`" `"$exportPath`" 900001 $Total $BatchSize $TimeoutSeconds"
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.RedirectStandardOutput = $true
        # 必须同时读走 stdout/stderr：只读一端会让被测进程写满管道后永久阻塞，
        # 表现为"任务卡在第 2 批"（fake-tdl 此时在等 GUI 读它的进度行）。
        $proc = [System.Diagnostics.Process]::Start($startInfo)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit(120000)
        $errText = if ($errTask.Wait(5000)) { $errTask.Result } else { '' }
        if ($outTask.Wait(5000)) { $null = $outTask.Result }
        if (-not $exited) {
            try { $proc.Kill() } catch { }
            $script:HarnessWarnings += '[警告] 子进程 120 秒未退出，已强制结束。'
        }
        if (-not [string]::IsNullOrWhiteSpace($errText)) {
            [System.IO.File]::WriteAllText((Join-Path $dataDir 'runner-err.txt'), $errText, (New-Object System.Text.UTF8Encoding $false))
        }
        $proc.Dispose()
    }
    finally {
        Remove-Item Env:\FAKE_TDL_HANG_IDS -ErrorAction SilentlyContinue
        Remove-Item Env:\FAKE_TDL_FAIL_IDS -ErrorAction SilentlyContinue
    }
    # 用原始字节按 UTF-8 解码：脚本写出的文件无 BOM，Get-Content 会按 GBK 解读导致中文断言失真。
    if (-not (Test-Path -LiteralPath $realOutPath)) { return @() }
    $bytes = [System.IO.File]::ReadAllBytes($realOutPath)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    return @($text -split "`r?`n" | Where-Object { $_ -ne '' })
}

# 3. 全部成功：作为对照组。
$okLines = Invoke-Forward
if ($okLines.Count -eq 0) {
    Write-Output '[诊断] 第一轮任务输出为空，转储 runner stderr：'
    $diagErr = Join-Path $dataDir 'runner-err.txt'
    if (Test-Path -LiteralPath $diagErr) {
        Write-Output ([System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($diagErr)))
    }
    else { Write-Output '(无 stderr 文件)' }
}
$okText = $okLines -join "`n"
Write-Output '===== TEST 1: 无异常时全部批次成功 ====='
Assert-That '5 批全部执行' { ($okLines | Where-Object { $_ -match '^第 \d+/5 批：记录' }).Count -eq 5 }
Assert-That '无跳过标记' { -not ($okText -match '\[跳过\]') }
Assert-That '历史写入 15 条' {
    $h = Get-Content -LiteralPath (Join-Path $dataDir 'forward-history.json') -Raw | ConvertFrom-Json
    @($h.'2073138396|900001').Count -eq 15
}
Assert-That '汇总报成功 15 条' { $okText -match '转发结束：成功 15 条，无跳过批次。' }

# 4. 第 2 批（id 4）挂起：重试 1 次后跳过，其余批次继续。
$hangLines = Invoke-Forward -HangIds '4' -TimeoutSeconds 3
$hangText = $hangLines -join "`n"
Write-Output ''
Write-Output '===== TEST 2: 单批超时 → 限流退避后重试 1 次 → 跳过并继续 ====='
Assert-That '超时被判定为限流' { $hangText -match '第 2/5 批超过 3 秒未完成（连续第 1 批），判定为限流。' }
Assert-That '出现重试提示' { $hangText -match '第 2/5 批：限流窗口已过，重新执行当前批次，第 1/1 次重试。' }
Assert-That '重试次数被限定为 1' { ([regex]::Matches($hangText, '第 1/1 次重试')).Count -eq 1 }
Assert-That '超时批次被跳过' { $hangText -match '\[跳过\] 第 2/5 批（记录 4-6）' }
Assert-That '跳过原因含超时' { $hangText -match '超过 3 秒未完成（重试 1 次）' }
Assert-That '其余批次继续执行' {
    ($hangLines | Where-Object { $_ -match '^第 [1|3|4|5]/5 批：记录' }).Count -eq 4
}
Assert-That '超时批次不写入历史' {
    $h = Get-Content -LiteralPath (Join-Path $dataDir 'forward-history.json') -Raw | ConvertFrom-Json
    $ids = @($h.'2073138396|900001' | ForEach-Object { [int]$_ })
    ($ids -notcontains 4) -and ($ids -notcontains 5) -and ($ids -notcontains 6)
}
Assert-That '已成功的 12 条写入历史' {
    $h = Get-Content -LiteralPath (Join-Path $dataDir 'forward-history.json') -Raw | ConvertFrom-Json
    @($h.'2073138396|900001').Count -eq 12
}
Assert-That '收尾汇总标注跳过' { $hangText -match '转发结束：成功 12 条，跳过 1 批共 3 条（记录 4-6）。' }
Assert-That '提示可用跳过已转发补发' { $hangText -match '跳过批次未写入转发历史' }

# 5. 非超时失败（FLOOD_WAIT）现在按限流处理：退避暂停后重试，仍失败才跳过，而不是整轮抛出终止。
$failLines = Invoke-Forward -FailIds '11' -TimeoutSeconds 20
$failText = $failLines -join "`n"
Write-Output ''
Write-Output '===== TEST 3: 限流失败 → 退避暂停后重试 → 仍失败才跳过 ====='
Assert-That '限流失败被识别' { $failText -match '第 4/5 批报出限流错误（退出码 1' }
Assert-That '限流触发重试' { $failText -match '第 4/5 批：限流窗口已过，重新执行当前批次，第 1/1 次重试。' }
Assert-That '失败批次最终被跳过' { $failText -match '\[跳过\] 第 4/5 批（记录 10-12）' }
Assert-That '跳过原因写明限流' { $failText -match 'Telegram 限流，重试 1 次仍未恢复' }
Assert-That '后续第 5 批仍继续' { ($failLines | Where-Object { $_ -match '^第 5/5 批：记录' }).Count -eq 1 }
Assert-That '失败批次不写入历史' {
    $h = Get-Content -LiteralPath (Join-Path $dataDir 'forward-history.json') -Raw | ConvertFrom-Json
    $ids = @($h.'2073138396|900001' | ForEach-Object { [int]$_ })
    ($ids -notcontains 11) -and ($ids -notcontains 12)
}
Assert-That '汇总报成功 12 条' { $failText -match '转发结束：成功 12 条，跳过 1 批共 3 条（记录 10-12）。' }

# 6. GUI 侧：跳过批次必须被识别，且不得再显示「完成：分批转发」。
Write-Output ''
Write-Output '===== TEST 4: GUI 侧不把「有跳过批次」误报为完成 ====='
$tickStart = $gui.IndexOf('$jobTimer.Add_Tick({')
$tickEnd = $gui.IndexOf('$loginButton.Add_Click', $tickStart)
$jobRange = $gui.Substring($tickStart, $tickEnd - $tickStart)
# 1. 多目标转发的行以「[目标N] [跳过]」开头，前缀匹配会漏判，因此统一改用包含匹配。
Assert-That '识别 [跳过] 行' { $jobRange.Contains("`$lineText.Contains('[跳过]')") }
Assert-That '有跳过时单独提示' { $jobRange.Contains('任务已结束但存在跳过的批次') }
Assert-That '完成提示放在 else 分支' {
    $idx = $jobRange.IndexOf('if ($hasSkippedBatch)')
    $idx -ge 0 -and $jobRange.Substring($idx, 400) -match 'else \{\s*Add-Log "完成：\$script:CurrentJobName"'
}
Assert-That 'GUI 侧不再有「批转发失败」硬失败判定' { -not $jobRange.Contains('批转发失败，退出码') }

Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $tempScript -Force -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("共 {0} 项，失败 {1} 项。" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
