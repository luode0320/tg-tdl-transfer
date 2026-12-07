# 子进程流式读取回归测试
# 覆盖：进程退出瞬间管道里仍有大量 stdout 时，Receive-ProcessStreaming 是否把剩余行全部取回。
# 背景：2026-12-06 03:30 批量设管理员日志在 JSON 中途截断，GUI 误报“未收到有效结果”。
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Windows.Forms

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

# 1. 用 AST 抽取真实函数定义，避免测试里复制一份逻辑后与产品代码漂移。
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref]$tokens, [ref]$errors)
$wanted = @('Add-Log', 'Add-ProcessLine', 'Receive-ProcessStreaming')
$loaded = @()
foreach ($fn in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if ($wanted -contains $fn.Name -and $loaded -notcontains $fn.Name) {
        . ([scriptblock]::Create($fn.Extent.Text))
        $loaded += $fn.Name
    }
}

Assert-That '已从 run-gui.ps1 抽取三个日志/流式函数' { $loaded.Count -eq 3 }

# 2. 日志窗口置空：Add-Log 会在开头直接返回，测试不会污染真实 gui.log。
$logBox = $null
$script:MaxLogCharacters = 120000
$script:KeepLogCharacters = 80000
$script:GuiLogPath = Join-Path ([System.IO.Path]::GetTempPath()) 'probe-gui.log'

# 3. 造一个“先狂写 stdout、随后立刻退出”的子进程，模拟 tgm 收尾一次性输出整段 JSON。
#    子脚本只含 ASCII，避免无 BOM 的 UTF-8 被 PowerShell 5.1 按 GBK 解析后语法错乱。
$childScript = Join-Path ([System.IO.Path]::GetTempPath()) ("probe-stream-{0}.ps1" -f [Guid]::NewGuid().ToString('N'))
$childText = @'
[Console]::Out.WriteLine('{')
[Console]::Out.WriteLine('  "seqs": [')
for ($i = 1; $i -le 3000; $i++) {
    $comma = if ($i -lt 3000) { ',' } else { '' }
    [Console]::Out.WriteLine('    {"seq": ' + $i + ', "note": "padding padding padding padding"}' + $comma)
}
[Console]::Out.WriteLine('  ],')
[Console]::Out.WriteLine('  "tail": true')
[Console]::Out.WriteLine('}')
'@
[System.IO.File]::WriteAllText($childScript, $childText, (New-Object System.Text.UTF8Encoding($false)))

$shellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$childArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$childScript`""

try {
    # 4. 先确认子进程本身输出 3005 行，排除“子进程没跑起来”的假失败。
    $directLines = @(& $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $childScript 2>$null | Where-Object { $_ -ne '' })
    Assert-That '子进程本身输出 3005 行' { $directLines.Count -eq 3005 }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $shellExe
    $psi.Arguments = $childArgs
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $process = [System.Diagnostics.Process]::Start($psi)
    $stdout = Receive-ProcessStreaming $process $null
    $process.WaitForExit()

    $lines = @($stdout -split "`r?`n" | Where-Object { $_ -ne '' })
    $tailOk = $lines.Count -ge 1 -and $lines[$lines.Count - 1] -eq '}'
    Write-Output ("流式捕获行数 = {0} / 期望 3005" -f $lines.Count)

    # 5. 关键断言：3000 条记录一行都不能少，末行必须完整，整体必须是可解析 JSON。
    Assert-That 'stdout 3005 行全部取回' { $lines.Count -eq 3005 }
    Assert-That '最后一行为完整 JSON 收尾' { $tailOk }
    Assert-That '拼接结果可被 ConvertFrom-Json 解析且记录齐全' {
        $parsed = ($stdout | ConvertFrom-Json)
        $parsed.tail -eq $true -and @($parsed.seqs).Count -eq 3000
    }
}
finally {
    if (Test-Path -LiteralPath $childScript) { Remove-Item -LiteralPath $childScript -Force }
}

Write-Output ''
Write-Output ("共 {0} 项，通过 {1} 项，失败 {2} 项" -f ($script:passCount + $script:failCount), $script:passCount, $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
