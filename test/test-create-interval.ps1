# 批量创建频道间隔专项测试
# 覆盖：间隔参数默认值、只在批量且非最后一个时等待、等待可中断、超时预算补偿、GUI 节奏提示。
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:passCount = 0
$script:failCount = 0
$script:skipCount = 0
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
$mainGo = Get-Content -LiteralPath (Join-Path $root 'tools\tgm\main.go') -Raw -Encoding UTF8
$gui = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$intervalBody = [regex]::Match($mainGo, 'func waitBetweenChannels\([\s\S]*?\r?\n\}').Value

Assert-That '已截取到 waitBetweenChannels 函数体' { $intervalBody.Length -gt 150 }

# 1. 参数：默认 3 秒，且允许 0 关闭。
Assert-That 'Go 定义 --interval 且默认 3 秒' { $mainGo -match 'fs\.Int\("interval",\s*3,' }
Assert-That '帮助说明 0 表示不等待' { $mainGo -match '0 表示不等待' }
Assert-That 'dry-run 输出 interval 便于校验' { $mainGo -match '"interval":\s*\*intervalSec' }

# 2. 等待位置：只在批量、且不是最后一个频道之后。
Assert-That '仅在批量且非最后一个时等待' { $mainGo -match 'if batch && i < len\(titles\)-1 \{' }
Assert-That '调用 waitBetweenChannels 传入 ctx' { $mainGo -match 'waitBetweenChannels\(ctx, \*intervalSec, logf\)' }
Assert-That '等待返回 false 时中断整批' { $mainGo -match 'if !waitBetweenChannels\([\s\S]{0,80}return ctx\.Err\(\)' }

# 3. 等待必须可中断：用 timer + select，不能裸 time.Sleep。
Assert-That '等待使用 timer + select ctx.Done' {
    $intervalBody -match 'time\.NewTimer' -and $intervalBody -match 'case <-ctx\.Done\(\):'
}
Assert-That '等待不使用不可中断的 time.Sleep' { -not ($intervalBody -match 'time\.Sleep') }
Assert-That '间隔为 0 时直接返回 true' { $intervalBody -match 'if seconds <= 0 \{\s*return true' }

# 4. 超时预算：批量时把间隔总时长加进整体超时，避免间隔吃掉创建时间。
Assert-That '整体超时补偿间隔总时长' { $mainGo -match '\*timeoutSec \+= \(len\(titles\) - 1\) \* \*intervalSec' }

# 5. GUI 侧提示批量节奏，避免等待期间误判卡死。
Assert-That 'GUI 提示逐个创建与 3 秒间隔' { $gui -match '逐个进行，每个完成后间隔 3 秒再建下一个' }
Assert-That 'GUI 提示仅在批量且非 dry-run 时输出' { $gui -match 'if \(\$isBatch -and \(-not \$dryRunCheck\.Checked\)\) \{\s*Add-Log \("批量创建' }

# 6. 每个频道建好就把 ID 打进日志；批量额外带进度序号。
Assert-That 'Go 批量日志带序号与 ID' { $mainGo -match 'logf\("\[%d/%d\] 频道已创建：%s（ID %d）"' }
Assert-That 'Go 单频道日志保留原格式' { $mainGo -match 'logf\("频道已创建：%s（ID %d）", created\.Title, created\.ID\)' }

# 7. 日志实时性：GUI 必须逐行读子进程 stderr，而不是等整批结束才一次性 ReadToEnd。
$streamBody = [regex]::Match($gui, 'function Receive-ProcessStreaming \{[\s\S]*?\r?\n\}').Value
Assert-That '已截取到流式读取函数体' { $streamBody.Length -gt 500 }
Assert-That '流式函数逐行异步读取 stdout/stderr' {
    $streamBody -match '\$Process\.StandardError\.ReadLineAsync\(\)' -and
    $streamBody -match '\$Process\.StandardOutput\.ReadLineAsync\(\)'
}
Assert-That '流式函数只在任务完成时取结果' { $streamBody -match 'while \(\$pendingErrTask\.IsCompleted\)' }
Assert-That '流式函数保持消息泵' { $streamBody -match '\[System\.Windows\.Forms\.Application\]::DoEvents\(\)' }
Assert-That '流式函数关窗时终止子进程' { $streamBody -match 'if \(\$Dialog -and \$Dialog\.IsDisposed\) \{[\s\S]{0,120}\$Process\.Kill\(\)' }
Assert-That '流式函数退出后以 Wait 收尾剩余行' {
    ([regex]::Matches($streamBody, 'while \(\$null -ne \$pending(Out|Err)Task\)')).Count -ge 2 -and
    ([regex]::Matches($streamBody, '\$pending(Out|Err)Task\.Wait\(')).Count -ge 2
}
Assert-That '创建与批量管理员均复用流式函数' { ([regex]::Matches($gui, 'Receive-ProcessStreaming \$process \$dialog')).Count -eq 2 }
Assert-That 'GUI 不再同步 ReadToEnd 读子进程输出' { -not ($gui -match '\$(stdout|stderr)\s*=\s*\$process\.Standard(Output|Error)\.ReadToEnd\(\)') }
Assert-That 'GUI finally 对已释放控件兜底' { $gui -match 'try \{ \$createButton\.Enabled = \$true \} catch \{ \}' }

# 8. 实测：dry-run 不因间隔变慢，参数可覆盖。
$tgmPath = Join-Path $root 'tools\tgm\tgm.exe'
if (Test-Path -LiteralPath $tgmPath) {
    # 1. dry-run 会把日志写到 stderr，这里临时放宽偏好并丢弃，避免被当成测试失败。
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $defaultJson = & $tgmPath channel create --title '测试 1-3' --dry-run --json 2>$null | Out-String
        $stopwatch.Stop()
        $zeroJson = & $tgmPath channel create --title '测试 1-3' --dry-run --json --interval 0 2>$null | Out-String
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }

    Assert-That '实测 dry-run 默认 interval=3' { $defaultJson -match '"interval":\s*3' }
    Assert-That '实测 --interval 0 生效' { $zeroJson -match '"interval":\s*0' }
    Assert-That '实测 dry-run 不做真实等待（<5 秒）' { $stopwatch.Elapsed.TotalSeconds -lt 5 }
}
else {
    $script:skipCount += 3
    Write-Output ("{0,-52} SKIP（未找到 tgm.exe）" -f '实测三项')
}

Write-Output ''
Write-Output ("共 {0} 项，通过 {1} 项，失败 {2} 项，跳过 {3} 项" -f ($script:passCount + $script:failCount + $script:skipCount), $script:passCount, $script:failCount, $script:skipCount)
if ($script:failCount -gt 0) { exit 1 }
