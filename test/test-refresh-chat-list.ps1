# 刷新聊天列表（tdl chat ls）专项测试
# 覆盖：Invoke-TdlUtf8 唯一实现与返回对象契约、列表命令超时/重试、StdOut 落盘、孤儿 tdl 进程清理。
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

# 1. 只截取 New-TdlJobScript（普通命令 + 导出共用）这一段的函数体，避免把分批转发的同名函数算进来。
$jobScriptStart = $gui.IndexOf('function New-TdlJobScript')
$jobScriptEnd = $gui.IndexOf('function New-BatchForwardJobScript')
Assert-That '已定位 New-TdlJobScript 区间' { $jobScriptStart -ge 0 -and $jobScriptEnd -gt $jobScriptStart }
$jobScript = $gui.Substring($jobScriptStart, $jobScriptEnd - $jobScriptStart)

# 2. 同名函数只能有一个：历史上两次定义曾把返回对象覆盖成整数，导致「退出码为空、日志无输出」。
$invokeCount = ([regex]::Matches($jobScript, 'function Invoke-TdlUtf8')).Count
Assert-That 'New-TdlJobScript 内 Invoke-TdlUtf8 唯一定义' { $invokeCount -eq 1 }

# 3. 返回对象契约：四个字段都要有，调用方才不会拿到 $null 属性。
Assert-That '返回对象含 ExitCode/TimedOut/StdOut/Lines' {
    $jobScript.Contains('ExitCode = $exitCode') -and
    $jobScript.Contains('TimedOut = $timeoutHit') -and
    $jobScript.Contains('StdOut   = (@($stdoutLines) -join') -and
    $jobScript.Contains('Lines    = @(@($stdoutLines) + @($stderrLines))')
}
Assert-That '原始输出单独累积，日志仍带 tdl 前缀' {
    $jobScript.Contains('[void]$stdoutLines.Add($lineText)') -and
    $jobScript.Contains('Write-Output ("tdl：{0}" -f $lineText)')
}
Assert-That 'stderr 也进结构化结果' { $jobScript.Contains('[void]$stderrLines.Add($errText)') }

# 4. 导出路径按对象取退出码，不能再用整数语义。
Assert-That '导出路径取 .ExitCode' { $jobScript.Contains('$exitCode = $segmentResult.ExitCode') }

# 5. 普通命令路径：不重复打印、StdOut 无前缀落盘、空退出码有可读文案。
Assert-That '普通路径不再遍历 $result.Lines 重复打印' { -not $jobScript.Contains('foreach ($line in $result.Lines)') }
Assert-That '普通路径用 StdOut 写输出文件' { $jobScript.Contains('$result.StdOut | Set-Content -LiteralPath $OutputFile -Encoding UTF8') }
Assert-That '空退出码给出可读说明' { $jobScript.Contains("未取得（进程被强制终止）") }

# 6. 列表命令的容错：120 秒静默上限（正常 9 秒）+ 失败重试一次。
Assert-That '列表命令静默上限 120 秒' { $jobScript.Contains('$listTimeoutSeconds = 120') }
Assert-That '列表命令最多尝试 2 次' { $jobScript.Contains('$maxAttempts = 2') }
Assert-That '重试前等待 3 秒' { $jobScript.Contains('Start-Sleep -Seconds 3') }
Assert-That '重试日志说明次数与退出码' { $jobScript.Contains('次执行失败（退出码：{2}），3 秒后重试。') }
Assert-That '静默超时有独立提示' { $jobScript.Contains('次执行静默超过 {2} 秒未完成，已终止。') }

# 7. 残留进程清理：PID 文件丢失时按可执行文件路径兜底，只清本项目 tdl.exe。
Assert-That '新增按路径的孤儿进程清理' {
    $gui.Contains("Get-Process -Name 'tdl'") -and $gui.Contains('$orphanPath -ne $Script:Tdl')
}
Assert-That '孤儿清理被跳过条件保护' { $gui.Contains('[string]::IsNullOrWhiteSpace($orphanPath) -or $orphanPath -ne $Script:Tdl') }

# 8. 实测：tdl chat ls 能正常出表（失败则跳过，避免离线环境假失败）。
$tdlPath = Join-Path $root 'app\bin\tdl.exe'
$storagePath = Join-Path $root 'app\.tdl\data'
if ((Test-Path -LiteralPath $tdlPath) -and (Test-Path -LiteralPath $storagePath)) {
    $tableText = & $tdlPath --storage "type=bolt,path=$storagePath" --ns default chat ls --disable-progress-ps 2>$null | Out-String
    if ([string]::IsNullOrWhiteSpace($tableText)) {
        $script:skipCount++
        Write-Output ("{0,-52} SKIP（tdl 无输出，可能离线或登录失效）" -f '实测 tdl chat ls 可列出对话')
    }
    else {
        $dataLines = @($tableText -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
        Assert-That '实测 tdl chat ls 返回表头' { $dataLines[0] -match '^ID\s+Type' }
        Assert-That '实测 tdl chat ls 有对话数据' { $dataLines.Count -gt 5 }
    }

    # 9. 落盘验证：无前缀原文写入后应保留表头，不能带「tdl：」日志前缀。
    $tempFile = Join-Path ([System.IO.Path]::GetTempPath()) 'tgm-chats-check.txt'
    try {
        $tableText | Set-Content -LiteralPath $tempFile -Encoding UTF8
        $written = Get-Content -LiteralPath $tempFile -TotalCount 1
        Assert-That '落盘内容首行是表头而非日志前缀' { $written -match '^﻿?ID\s+Type' }
        Assert-That '落盘内容不含 tdl： 前缀' { -not ((Get-Content -LiteralPath $tempFile -Raw) -match 'tdl：') }
    }
    finally {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
    }
}
else {
    $script:skipCount += 3
    Write-Output '未找到 tdl.exe 或存储目录，跳过实测部分。'
}

Write-Output ''
Write-Output ('共 {0} 项，失败 {1} 项，跳过 {2} 项' -f ($script:passCount + $script:failCount + $script:skipCount), $script:failCount, $script:skipCount)
if ($script:failCount -gt 0) { exit 1 }
