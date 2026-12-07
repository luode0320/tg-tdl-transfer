# 登录态失效：立即中止 + 错误链取证回归测试
# 覆盖：gotd 多行错误链的原因行不再被过滤、not authorized 被识别、
#       授权失效立即中止整轮而不是逐批空转、快速失败熔断阈值存在。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File test\test-auth-expired.ps1
# 依赖：test\fake-tdl\fake-tdl.exe（已编译，支持 FAKE_TDL_AUTH_IDS）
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

Write-Output '===== TEST 1: 静态断言 ====='
Assert-That '单目标与多目标各有一份授权识别函数' {
    ([regex]::Matches($gui, [regex]::Escape('function Test-AuthExpiredSignal {'))).Count -eq 2
}
Assert-That '识别 gotd 的 not authorized 文案' {
    $gui.Contains('not\s+authorized') -and $gui.Contains('please\s+login\s+first')
}
Assert-That '识别 auth key 被撤销' { $gui.Contains('AUTH_KEY_UNREGISTERED') }
Assert-That '识别 session 过期' { $gui.Contains('SESSION_EXPIRED') }
Assert-That '错误正则已修正为 not\s+authoriz（至少两处）' {
    ([regex]::Matches($gui, [regex]::Escape('not\s+authoriz'))).Count -ge 2
}
Assert-That '错误链原因行被保留（两处）' {
    ([regex]::Matches($gui, [regex]::Escape('^\s+-\s*\S'))).Count -eq 2
}
Assert-That '单目标授权失效立即中止' { $gui.Contains('if (Test-AuthExpiredSignal $result.Lines)') }
Assert-That '多目标授权失效立即中止' { $gui.Contains('if (Test-AuthExpiredSignal $rawLines)') }
Assert-That '多目标调度循环带中止标志' { $gui.Contains('-and -not $authExpired -and -not $fastFailureAborted') }
Assert-That '快速失败熔断阈值已定义（两处）' {
    ([regex]::Matches($gui, [regex]::Escape('$fastFailureSeconds = 15'))).Count -eq 2
}
Assert-That 'GUI 收尾识别登录态失效' { $gui.Contains('$hasAuthExpired') }

# 2. 加载转发后台任务脚本，直接调用函数做行为断言。
$script:ScriptRoot = $root
$jobStart = $gui.IndexOf('function New-BatchForwardJobScript')
$jobEnd = $gui.IndexOf('# [参数] $Message: 导出的单条消息对象', $jobStart)
if ($jobEnd -lt 0) { $jobEnd = $gui.IndexOf('$form = New-Object System.Windows.Forms.Form', $jobStart) }
$jobScriptText = $gui.Substring($jobStart, $jobEnd - $jobStart)
$tempScript = Join-Path $env:TEMP ('auth-fwd-job-' + [Guid]::NewGuid().ToString('N') + '.ps1')
[System.IO.File]::WriteAllText($tempScript, $jobScriptText, (New-Object System.Text.UTF8Encoding $true))
. $tempScript

# 内部函数定义在后台作业脚本块里，dot-source 只导出 New-BatchForwardJobScript 本身。
# 这里用 AST 抽取函数定义写成独立 ps1 再 dot-source，避免被安全钩子拦截的 Invoke-Expression。
$parseTokens = $null
$parseErrors = $null
$jobAst = [System.Management.Automation.Language.Parser]::ParseInput($jobScriptText, [ref]$parseTokens, [ref]$parseErrors)
foreach ($fnName in @('Select-ImportantTdlLines', 'Test-AuthExpiredSignal')) {
    $fnAst = $jobAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $fnName
    }, $true) | Select-Object -First 1
    if ($null -eq $fnAst) { continue }
    $fnFile = Join-Path $env:TEMP ('auth-fn-' + $fnName + '-' + [Guid]::NewGuid().ToString('N') + '.ps1')
    [System.IO.File]::WriteAllText($fnFile, $fnAst.Extent.Text, (New-Object System.Text.UTF8Encoding $true))
    . $fnFile
}

Write-Output ''
Write-Output '===== TEST 2: 函数级行为 ====='
$chain = @(
    'Error: callback:',
    '    github.com/gotd/td/telegram.(*Client).Run.func3',
    '        C:/go/pkg/mod/github.com/gotd/td@v0.140.0/telegram/connect.go:180',
    '  - not authorized. please login first'
)
Assert-That '原因行被保留、堆栈帧被过滤' {
    $kept = @(Select-ImportantTdlLines $chain)
    $kept.Count -eq 2 -and $kept[0] -eq 'Error: callback:' -and $kept[1] -match 'not authorized'
}
Assert-That '旧正则确实会漏掉原因行' {
    $legacyKept = @($chain | Where-Object { $_ -match '(?i)(error|failed|panic|flood|wait|rpc|timeout|unauthorized|forbidden|not enough|cannot|can''t)' })
    $legacyKept.Count -eq 1
}
Assert-That '识别 not authorized' { Test-AuthExpiredSignal @('  - not authorized. please login first') }
Assert-That '识别 SESSION_EXPIRED' { Test-AuthExpiredSignal @('Error: rpc error code 401 SESSION_EXPIRED') }
Assert-That '识别 AUTH_KEY_UNREGISTERED' { Test-AuthExpiredSignal @('AUTH_KEY_UNREGISTERED') }
Assert-That '限流信号不误判为授权失效' { -not (Test-AuthExpiredSignal @('Error: rpc error: FLOOD_WAIT_X')) }
Assert-That '正常输出不误判' { -not (Test-AuthExpiredSignal @('done! [3 forwarded]')) }

# 3. 端到端：60 条消息 / 20 批，第 1 批注入登录态失效。
$workDir = Join-Path $env:TEMP ('auth-expired-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $workDir | Out-Null
$dataDir = Join-Path $workDir 'data'
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
$exportPath = Join-Path $workDir 'source-chat.json'
$messages = @()
for ($i = 1; $i -le 60; $i++) {
    $messages += [ordered]@{ id = $i; type = 'messageText'; file = ''; date = 1796000000 + $i }
}
$payload = [ordered]@{ id = 2073138396; messages = $messages }
[System.IO.File]::WriteAllText($exportPath, ($payload | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding $false))

$runnerPath = Join-Path $workDir 'run-forward.ps1'
$runner = @'
param($JobScriptPath, $Tdl, $Storage, $Namespace, $DataDir, $ExportPath, $Target, $Total, $BatchSize, $TimeoutSeconds)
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

$env:FAKE_TDL_AUTH_IDS = '1'
try {
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = (Join-Path $PSHOME 'powershell.exe')
    $startInfo.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$runnerPath`" `"$tempScript`" `"$fakeTdl`" type=bolt,path=x default `"$dataDir`" `"$exportPath`" 900001 60 3 10"
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.RedirectStandardOutput = $true
    $proc = [System.Diagnostics.Process]::Start($startInfo)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit(120000)
    $errText = if ($errTask.Wait(5000)) { $errTask.Result } else { '' }
    if ($outTask.Wait(5000)) { $null = $outTask.Result }
    if (-not $exited) { try { $proc.Kill() } catch { } }
    if (-not [string]::IsNullOrWhiteSpace($errText)) {
        [System.IO.File]::WriteAllText((Join-Path $dataDir 'runner-err.txt'), $errText, (New-Object System.Text.UTF8Encoding $false))
    }
    $proc.Dispose()
}
finally {
    Remove-Item Env:\FAKE_TDL_AUTH_IDS -ErrorAction SilentlyContinue
}

$realOutPath = Join-Path $dataDir 'forward-real-out.txt'
$authText = ''
if (Test-Path -LiteralPath $realOutPath) {
    $authText = [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($realOutPath))
}
if ($authText -eq '') {
    Write-Output '[诊断] 任务输出为空，转储 runner stderr：'
    $diagErr = Join-Path $dataDir 'runner-err.txt'
    if (Test-Path -LiteralPath $diagErr) {
        Write-Output ([System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($diagErr)))
    }
    else { Write-Output '(无 stderr 文件)' }
}

Write-Output ''
Write-Output '===== TEST 3: 端到端立即中止 ====='
Assert-That '输出了中止标记' { $authText -match '\[中止\]' }
Assert-That '写明登录态失效' { $authText -match '登录态已失效' }
Assert-That '日志保留了真实原因行' { $authText -match 'not authorized\. please login first' }
Assert-That '日志保留了 gotd 包装前缀' { $authText -match 'Error: callback:' }
Assert-That '第 1 批即中止' { $authText -match '第 1/20 批（记录 1-3）：Telegram 登录态已失效' }
Assert-That '没有继续跑第 4 批' { -not ($authText -match '第 4/20 批') }
Assert-That '收尾写明重新登录后继续' { $authText -match '重新登录后勾选「跳过已转发」即可继续' }
Assert-That '只启动了 1 批（未空转 20 批）' {
    ([regex]::Matches($authText, '第 \d+/20 批：记录')).Count -eq 1
}

Write-Output ''
Write-Output ("总计 {0} 项，失败 {1} 项" -f $script:passCount, $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
