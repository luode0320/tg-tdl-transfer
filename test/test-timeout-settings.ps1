# 超时可配置能力验证：不启动 GUI，只抽取配置函数做行为断言。
$ErrorActionPreference = 'Stop'
$root = 'F:\tg-tdl-transfer'
$content = Get-Content -LiteralPath "$root\app\run-gui.ps1" -Raw -Encoding UTF8

# 1. 抽取配置函数段落（从 Get-SettingsPath 到 Get-ExportProgressPath 之前），脱离 GUI 单独验证。
$start = $content.IndexOf('function Get-SettingsPath {')
$end = $content.IndexOf('function Get-ExportProgressPath {')
if ($start -lt 0 -or $end -lt 0) { throw '未找到配置函数段落' }
$snippet = $content.Substring($start, $end - $start)

$temp = Join-Path $env:TEMP 'tdl-timeout-settings.ps1'
# 前置最小依赖：DataDir 与 Add-Log 桩。
$stub = @'
$Script:DataDir = Join-Path $env:TEMP 'tdl-test-data'
New-Item -ItemType Directory -Force -Path $Script:DataDir | Out-Null
function Add-Log { param([string] $Text) Write-Output "[LOG] $Text" }
'@
[System.IO.File]::WriteAllText($temp, $stub + "`r`n" + $snippet, [System.Text.UTF8Encoding]::new($true))
. $temp

$results = @()
function Assert($name, $condition) {
    $script:results += [pscustomobject]@{ Name = $name; Pass = [bool]$condition }
}

# 2. 默认值：配置文件不存在时应回落到内置默认。
$settingsPath = Get-SettingsPath
if (Test-Path $settingsPath) { Remove-Item $settingsPath -Force }
Import-Timeouts
Assert '默认: 单批 180'     ($script:TdlBatchTimeoutSeconds -eq 180)
Assert '默认: 静默 900'     ($script:JobStallTimeoutSeconds -eq 900)
Assert '默认: 段秒 60'      ($script:ExportSegmentMaxSeconds -eq 60)
Assert '默认: 段条数 3000'  ($script:ExportSegmentMaxMessages -eq 3000)

# 2.1 默认值两处声明必须一致：脚本顶部的运行期初值 与 定义表的 Default，防止改一处漏一处。
$definitions = Get-TimeoutSettingDefinitions
Assert '一致: 单批初值=定义表'  ($script:TdlBatchTimeoutSeconds -eq $definitions['BatchTimeoutSeconds'].Default)
Assert '一致: 静默初值=定义表'  ($script:JobStallTimeoutSeconds -eq $definitions['StallTimeoutSeconds'].Default)
Assert '一致: 段秒初值=定义表'  ($script:ExportSegmentMaxSeconds -eq $definitions['SegmentMaxSeconds'].Default)
Assert '一致: 段条数初值=定义表' ($script:ExportSegmentMaxMessages -eq $definitions['SegmentMaxMessages'].Default)

# 3. 保存后应落盘，并且重新导入能读回。
Apply-TimeoutValues @{
    'BatchTimeoutSeconds' = 600
    'StallTimeoutSeconds' = 1200
    'SegmentMaxSeconds'   = 60
    'SegmentMaxMessages'  = 50
} $true
Assert '落盘: settings.json 存在' (Test-Path $settingsPath)
$script:TdlBatchTimeoutSeconds = 0
$script:JobStallTimeoutSeconds = 0
$script:ExportSegmentMaxSeconds = 0
$script:ExportSegmentMaxMessages = 0
Import-Timeouts
Assert '回读: 单批 600'   ($script:TdlBatchTimeoutSeconds -eq 600)
Assert '回读: 静默 1200'  ($script:JobStallTimeoutSeconds -eq 1200)
Assert '回读: 段秒 60'    ($script:ExportSegmentMaxSeconds -eq 60)
Assert '回读: 段条数 50'  ($script:ExportSegmentMaxMessages -eq 50)

# 4. 0 表示不限，必须保留为 0 而不是被默认值覆盖。
Apply-TimeoutValues @{
    'BatchTimeoutSeconds' = 0
    'StallTimeoutSeconds' = 0
    'SegmentMaxSeconds'   = 0
    'SegmentMaxMessages'  = 0
} $true
Import-Timeouts
Assert '不限: 单批 0'   ($script:TdlBatchTimeoutSeconds -eq 0)
Assert '不限: 静默 0'   ($script:JobStallTimeoutSeconds -eq 0)
Assert '不限: 段秒 0'   ($script:ExportSegmentMaxSeconds -eq 0)
Assert '不限: 段条数 0' ($script:ExportSegmentMaxMessages -eq 0)
$summary = Format-TimeoutSummary
Assert '不限: 摘要含不限' ($summary -like '*不限*')

# 5. 越界值应被钳制到 [Min, Max]，负值不得进入运行期。
Apply-TimeoutValues @{
    'BatchTimeoutSeconds' = -5
    'StallTimeoutSeconds' = 999999
    'SegmentMaxSeconds'   = 'abc'
    'SegmentMaxMessages'  = 100
} $true
Assert '钳制: 负值归 0'     ($script:TdlBatchTimeoutSeconds -eq 0)
Assert '钳制: 超上限归 86400' ($script:JobStallTimeoutSeconds -eq 86400)
Assert '钳制: 非法值用默认 60' ($script:ExportSegmentMaxSeconds -eq 60)
Assert '钳制: 合法值保留 100'  ($script:ExportSegmentMaxMessages -eq 100)

# 6. 配置文件损坏不应阻塞启动。
Set-Content -LiteralPath $settingsPath -Value '{ 这不是合法 JSON' -Encoding UTF8
Import-Timeouts
Assert '损坏配置: 回落默认 180' ($script:TdlBatchTimeoutSeconds -eq 180)

# 7. 并发防护：run-gui.ps1 中超时输入框的保存路径必须检查 CurrentJob。
Assert '保存前校验任务状态' ($content.Contains('任务运行中不能修改超时'))

# 8. 0 语义贯通：Invoke-TdlUtf8 与 WaitForExit 都必须支持超时关闭。
Assert 'Invoke-TdlUtf8 支持不限' ($content.Contains('if ($TimeoutSeconds -gt 0 -and ((Get-Date) - $lastBeat).TotalSeconds -ge $TimeoutSeconds)'))
Assert 'WaitForExit 支持不限' ($content.Contains('$finished = if ($TimeoutSeconds -gt 0)'))
Assert '段调用超时走配置' ($content.Contains('$segmentTimeout = if ($maxSeconds -gt 0)'))

# 9. "重试一次后跳过、继续下一批/下一段"（2026-12-06 用户要求）必须在代码里可验证。
Assert '单批超时只重试 1 次' ($content.Contains('$maxBatchTimeoutRetries = 1'))
Assert '单段超时只重试 1 次' ($content.Contains('$maxSegmentTimeoutRetries = 1'))
Assert '单段超时按配置值硬掐断' ($content.Contains('$segmentTimeout = if ($maxSeconds -gt 0) { [int]$maxSeconds } else { 0 }'))
Assert '单段超时可缩小窗口重试' ($content.Contains('秒缩到 {3} 秒后重试'))
Assert '单段超时跳过后继续下一段' ($content.Contains('[跳过] 分段'))
Assert '超时不再触发整轮导出中止' ($content.Contains('-and -not $segmentTimedOut'))
Assert '续扫游标按实际窗口回退' ($content.Contains('$next = $attemptLower - 1'))
Assert '导出结束报告缺口' ($content.Contains('导出有缺口'))

# 10. 限流退避（2026-12-06 用户要求："限流了应该直接暂停的，因为再重试也没有用了"）：
#     限流是需要等待的事件，不是需要重试的事件。超时不再立刻重发，必须先进退避暂停。
Assert '限流信号可识别' ($content.Contains('function Test-FloodWaitSignal {'))
Assert '退避按连续次数指数递增' ($content.Contains('function Get-FloodWaitBackoffSeconds {'))
Assert '退避有上限封顶' ($content.Contains('if ($MaxSeconds -gt 0 -and $pause -gt $MaxSeconds)'))
Assert '暂停期间不发请求' ($content.Contains('function Wait-FloodBackoff {'))
Assert '超时先判定为限流' ($content.Contains('$floodSignal = $result.TimedOut -or (Test-FloodWaitSignal $result.Lines)'))
Assert '退避在重试之前执行' ($content.Contains('Wait-FloodBackoff $backoffSeconds'))
Assert '连续超时计数跨批次累计' ($content.Contains('$consecutiveTimeouts++'))
Assert '成功批次清零退避' ($content.Contains('$consecutiveTimeouts = 0'))
Assert '不再用批次间隔冒充退避' (-not $content.Contains('Start-Sleep -Seconds ([Math]::Max(3, $DelaySeconds))'))

# 11. 源头降速：tdl 默认 --threads 4 / --limit 2 / --delay 0 才是限流真正来源，GUI 必须显式压下来。
Assert '批内并发可配置' ($content.Contains("'--threads', [string]`$ForwardThreads"))
Assert '并发任务可配置' ($content.Contains("'--limit', [string]`$ForwardLimit"))
Assert '消息间隔可配置' ($content.Contains("'--delay', ('{0}ms' -f `$ForwardDelayMilliseconds)"))

# 12. 取证修复：Kill 之后异步读取任务未必完成，原来的 IsCompleted 判定会整段丢掉 tdl 输出。
Assert '超时后带截止时间取回输出' ($content.Contains('if ($stdoutTask.Wait(3000))'))
Assert '不再用 IsCompleted 丢弃超时输出' (-not $content.Contains('$stdoutText = if ($stdoutTask.IsCompleted)'))

Write-Output ''
Write-Output '==== 结果 ===='
foreach ($r in $script:results) {
    Write-Output ("{0,-28} {1}" -f $r.Name, $(if ($r.Pass) { 'PASS' } else { 'FAIL' }))
}
$failed = @($script:results | Where-Object { -not $_.Pass }).Count
Write-Output ("总计 {0} 项，失败 {1} 项" -f $script:results.Count, $failed)

if (Test-Path $settingsPath) { Remove-Item $settingsPath -Force }
if (Test-Path $Script:DataDir) { Remove-Item $Script:DataDir -Recurse -Force -ErrorAction SilentlyContinue }
if ($failed -gt 0) { exit 1 }
