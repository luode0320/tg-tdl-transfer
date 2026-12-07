# tdl 调用链路契约测试
# 覆盖：Invoke-TdlUtf8 唯一实现、结果经脚本变量回传、stderr 异步读防死锁、静默心跳、诊断日志。
# 端到端部分用 test/fake-tdl 替身：它先往 stderr 灌 12KB 再写 stdout，能直接暴露管道死锁。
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
$guiPath = Join-Path $root 'app\run-gui.ps1'
$gui = Get-Content -LiteralPath $guiPath -Raw -Encoding UTF8

# 1. 切出 New-TdlJobScript 区间（普通命令 + 导出共用）。
$start = $gui.IndexOf('function New-TdlJobScript')
$end = $gui.IndexOf('function New-BatchForwardJobScript')
Assert-That '已定位 New-TdlJobScript 区间' { $start -ge 0 -and $end -gt $start }
$jobScript = $gui.Substring($start, $end - $start)

# 2. 同名函数唯一：两次定义互相覆盖是「日志空白 + 退出码为空」的根源。
Assert-That 'Invoke-TdlUtf8 在任务脚本内唯一' { ([regex]::Matches($jobScript, 'function Invoke-TdlUtf8 \{')).Count -eq 1 }
Assert-That '转发批量版已改名 Invoke-TdlBatchUtf8' { $gui.Contains('function Invoke-TdlBatchUtf8 {') }
Assert-That '转发批量调用点同步改名' { $gui.Contains('Invoke-TdlBatchUtf8 $Tdl $tdlArguments $BatchTimeoutSeconds') }

# 3. 结果回传：不能用管道返回，否则日志会被调用方赋值吞掉。
Assert-That '结果写入 $script:TdlLastResult' { $jobScript.Contains('$script:TdlLastResult = [pscustomobject]@{') }
Assert-That '函数内不再 return 对象' { -not $jobScript.Contains('return [pscustomobject]@{') }
Assert-That '导出调用点不再直接赋值' { -not $jobScript.Contains('$segmentResult = Invoke-TdlUtf8') }
Assert-That '列表调用点不再直接赋值' { -not $jobScript.Contains('$result = Invoke-TdlUtf8') }
Assert-That '导出调用点透传字符串日志' { $jobScript.Contains('Invoke-TdlUtf8 $Tdl $arguments $segmentTimeout | ForEach-Object { if ($_ -is [string]) { Write-Output $_ } }') }
Assert-That '列表调用点透传字符串日志' { $jobScript.Contains('Invoke-TdlUtf8 $Tdl $arguments $listTimeoutSeconds | ForEach-Object { if ($_ -is [string]) { Write-Output $_ } }') }

# 4. stderr 必须异步读：只读 stdout 时，tdl 写满 4KB 管道缓冲会永久阻塞。
Assert-That 'stderr 用异步行读取' { $jobScript.Contains('$pendingErrTask = $process.StandardError.ReadLineAsync()') }
Assert-That 'stderr 不再同步 ReadToEnd' { -not $jobScript.Contains('$process.StandardError.ReadToEnd()') }
Assert-That '不再依赖 FileStream.DataAvailable（该属性不存在）' { -not $jobScript.Contains('$baseStream.DataAvailable') }
Assert-That 'stdout 用 ReadAsync 轮询' { $jobScript.Contains('$readTask = $baseStream.ReadAsync($byteBuffer, 0, $byteBuffer.Length)') -and $jobScript.Contains('if (-not $readTask.IsCompleted)') }
Assert-That '每轮循环先排空 stderr' { $jobScript.Contains('while ($pendingErrTask.IsCompleted)') }
Assert-That '收尾带迭代保护' { $jobScript.Contains('$drainGuard -lt 1000') }

# 5. 静默心跳 + 诊断信息：卡住时能看到进程是否还活着、命令行到底长什么样。
Assert-That '静默 15 秒输出心跳' { $jobScript.Contains('[心跳] tdl 静默 {0} 秒，仍在运行（已有输出 {1} 行）') }
Assert-That '启动前打印完整命令行' { $jobScript.Contains('诊断：完整命令行 tdl {0}') }
Assert-That '启动前打印工作目录' { $jobScript.Contains('诊断：工作目录 {0}') }
Assert-That '启动前校验会话文件' { $jobScript.Contains('诊断：未找到会话文件 {0}，tdl 会要求重新登录然后卡住') }

# 6. 端到端：把 New-TdlJobScript 定义注入当前范围，用假 tdl 实跑一次 chat ls。
$fakeTdl = Join-Path $PSScriptRoot 'fake-tdl\fake-tdl.exe'
if (-not (Test-Path -LiteralPath $fakeTdl)) {
    $script:skipCount += 5
    Write-Output '未找到 fake-tdl.exe，跳过端到端部分（可用 go build 生成）。'
}
else {
    $definition = $jobScript
    # 去掉区间尾部可能残留的注释头，保证能直接用 Invoke-Expression 定义函数。
    [void][scriptblock]::Create($definition)
    Invoke-Expression $definition
    $block = New-TdlJobScript

    $outFile = Join-Path ([System.IO.Path]::GetTempPath()) ('tgm-fake-chats-{0}.txt' -f $PID)
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $streamed = @(& $block $fakeTdl 'type=bolt,path=C:\fake' 'default' @() @('chat', 'ls') $outFile $null $null $null $null 0 0)
        $stopwatch.Stop()
        $result = $script:TdlLastResult
        $allText = ($streamed | ForEach-Object { [string]$_ }) -join "`n"

        # 6.1 不死锁：替身有 12KB stderr，若只读 stdout 会卡到超时。
        Assert-That '端到端：进程未因 stderr 写满而阻塞' { $stopwatch.Elapsed.TotalSeconds -lt 30 }
        Assert-That '端到端：退出码为 0' { $null -ne $result -and $result.ExitCode -eq 0 }
        Assert-That '端到端：未触发超时' { $null -ne $result -and -not $result.TimedOut }        # 6.2 两个流都收到内容。
        Assert-That '端到端：stdout 拿到表格行' { $null -ne $result -and $result.StdOut -match 'smH小说' }
        Assert-That '端到端：stderr 12KB 全部读回' {
            $null -ne $result -and ($result.StdErr -split "`r?`n" | Where-Object { $_ -match 'fake-tdl stderr' }).Count -ge 300
        }
        # 6.3 日志实时透传且带 tdl 前缀；落盘文件是不带前缀的原文。
        Assert-That '端到端：日志带 tdl 前缀' { $allText -match 'tdl：fake-tdl stderr 进度行 000' }
        Assert-That '端到端：落盘文件首行是表头' {
            (Get-Content -LiteralPath $outFile -TotalCount 1) -match '^﻿?ID\s+Type'
        }
        Assert-That '端到端：落盘文件无 tdl 前缀' { -not ((Get-Content -LiteralPath $outFile -Raw) -match 'tdl：') }
    }
    catch {
        $script:failCount++
        Write-Output ("{0,-52} FAIL ({1})" -f '端到端：整体执行', $_.Exception.Message)
    }
    finally {
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }

    # 7. 真实 tdl 走同一条链路：这正是「刷新聊天列表」卡死的原命令（609 行输出 > 4KB 管道）。
    $realTdl = Join-Path $root 'app\bin\tdl.exe'
    $realStorage = 'type=bolt,path=' + (Join-Path $root 'app\.tdl\data')
    if (-not (Test-Path -LiteralPath $realTdl)) {
        $script:skipCount += 4
        Write-Output '未找到真实 tdl.exe，跳过真实链路验证。'
    }
    else {
        $realOut = Join-Path ([System.IO.Path]::GetTempPath()) ('tgm-real-chats-{0}.txt' -f $PID)
        $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            [void]@(& $block $realTdl $realStorage 'default' @() @('chat', 'ls') $realOut $null $null $null $null 0 0)
            $sw2.Stop()
            $real = $script:TdlLastResult
            $realLines = @(($real.StdOut -split "`r?`n") | Where-Object { $_.Trim().Length -gt 0 })
            Assert-That '真实 tdl：60 秒内完成且未超时' { -not $real.TimedOut -and $sw2.Elapsed.TotalSeconds -lt 60 }
            Assert-That '真实 tdl：退出码为 0' { $real.ExitCode -eq 0 }
            Assert-That '真实 tdl：StdOut 抓到完整对话列表' { $realLines.Count -gt 100 }
            Assert-That '真实 tdl：落盘首行是表头' { (Get-Content -LiteralPath $realOut -TotalCount 1) -match '^﻿?ID\s+Type' }
        }
        catch {
            $script:failCount++
            Write-Output ("{0,-52} FAIL ({1})" -f '真实 tdl：整体执行', $_.Exception.Message)
        }
        finally {
            Remove-Item -LiteralPath $realOut -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Output ''
Write-Output ('共 {0} 项，失败 {1} 项，跳过 {2} 项' -f ($script:passCount + $script:failCount + $script:skipCount), $script:failCount, $script:skipCount)
if ($script:failCount -gt 0) { exit 1 }
