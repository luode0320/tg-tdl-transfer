. "$PSScriptRoot\_common.ps1"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:MaxLogCharacters = 120000
$script:KeepLogCharacters = 80000
# 2026-12-06 14:10:00 单批/单段超时默认下调到 60 秒：卡住的批次与分段各重试 1 次后立即跳过，
#   不再为个别卡死窗口把整轮任务拖到几十分钟。
# 2026-12-06 单批超时默认上调到 180 秒：tdl 命中 FLOOD_WAIT 时会在进程内静默等待限流窗口，
#   60 秒就会把还在等待的 tdl 杀掉并重发，等于每次重试都重新激活限流窗口，实测出现 12 批连续超时的死循环。
#   180 秒给 tdl 走完常见限流窗口的时间，仍超时才算真卡死。
$script:TdlBatchTimeoutSeconds = 180
$script:JobStallTimeoutSeconds = 900
$script:ExportSegmentMaxMessages = 3000
$script:ExportSegmentMaxSeconds = 60
$script:ForwardSegmentSize = 1000
$script:ForwardSegmentDelaySeconds = 10
# 限流退避参数：限流是需要等待的事件，不是需要重试的事件。
# 连续多批超时即判定为限流，进入指数退避暂停（60s → 120s → 240s …… 上限 30 分钟），
# 暂停期间不发起任何 Telegram 请求，等限流窗口真正过去再继续。
$script:FloodWaitBaseSeconds = 60
$script:FloodWaitMaxSeconds = 1800
# 连续多少批超时判定为限流并进入退避暂停。
$script:FloodWaitThreshold = 2
# tdl 发送速率控制：--threads 默认 4 会让单批内 4 条消息并发冲击 Telegram，
# --delay 默认 0 表示批内零间隔。这两项才是限流的源头，GUI 侧必须显式压下来。
$script:TdlForwardThreads = 1
$script:TdlForwardDelayMilliseconds = 500
# 频道管理工具：tdl 本身只支持读取，创建频道与设置管理员由 tools/tgm 提供。
$script:TgmExe = Join-Path (Split-Path -Parent $Script:Root) 'tools\tgm\tgm.exe'
# 界面日志同步落盘路径：窗口异常消失后可据此回溯崩溃前最后一条日志。
$script:GuiLogPath = Join-Path $Script:LogDir 'gui.log'
$script:CrashLogPath = Join-Path $Script:LogDir 'crash.log'

# [参数] $Text: 写入日志窗口的文本；$NoTimestamp: 不追加时间戳前缀（用于可整块复制的纯数据行）。
# [返回] 无。
# 最近修改时间 2026-12-04 01:15:00 新增 -NoTimestamp，批量创建收尾的频道 ID 清单保持为干净的数字行。
function Add-Log {
    param([string] $Text, [switch] $NoTimestamp)

    if (-not $logBox) {
        return
    }

    # 1. tdl 的进度条会输出 ANSI 控制符和回车刷新符，写进 WinForms TextBox 后容易触发内部数组异常。
    $safeText = if ($null -eq $Text) { '' } else { [string]$Text }
    $safeText = [System.Text.RegularExpressions.Regex]::Replace($safeText, "`e\[[0-?]*[ -/]*[@-~]", '')
    $safeText = [System.Text.RegularExpressions.Regex]::Replace($safeText, '[\x00-\x08\x0B\x0C\x0E-\x1F]', '')
    if ($safeText.Length -gt 600) {
        $safeText = $safeText.Substring(0, 600) + ' ...'
    }

    try {
        # 3. -NoTimestamp 用于纯数据行：批量创建收尾会逐行打印频道 ID，带时间戳会污染复制结果。
        $line = if ($NoTimestamp) {
            "{0}{1}" -f $safeText, [Environment]::NewLine
        }
        else {
            "[{0}] {1}{2}" -f (Get-Date -Format 'HH:mm:ss'), $safeText, [Environment]::NewLine
        }
        # 4. 日志窗口滚动保留最近内容，避免清空后用户看不到刚才的批次进度。
        if (($logBox.TextLength + $line.Length) -gt $script:MaxLogCharacters) {
            $currentText = $logBox.Text
            $start = [Math]::Max(0, $currentText.Length - $script:KeepLogCharacters)
            $lineBreak = $currentText.IndexOf([Environment]::NewLine, $start)
            if ($lineBreak -ge 0) {
                $start = $lineBreak + [Environment]::NewLine.Length
            }
            $keptText = if ($start -lt $currentText.Length) { $currentText.Substring($start) } else { '' }
            $logBox.Text = ("[{0}] 日志已自动删除旧内容，仅保留最近输出，任务继续执行。{1}{2}" -f (Get-Date -Format 'HH:mm:ss'), [Environment]::NewLine, $keptText)
            $logBox.SelectionStart = $logBox.TextLength
        }
        $logBox.AppendText($line)
    }
    catch {
        $logBox.Clear()
        $logBox.AppendText(("[{0}] 日志窗口已自动恢复：{1}{2}" -f (Get-Date -Format 'HH:mm:ss'), $_.Exception.Message, [Environment]::NewLine))
    }

    # 3. 同步落盘：WinForms 界面若被未处理异常带崩，窗口消失后仍需在 logs 目录回溯当时发生了什么。
    try {
        $fileLine = "[{0}] {1}{2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $safeText, [Environment]::NewLine
        [System.IO.File]::AppendAllText($script:GuiLogPath, $fileLine, [System.Text.UTF8Encoding]::new($false))
    }
    catch {
    }
}

# [参数] $Chat: 聊天 ID 或域名（留空表示收藏夹）；$StartSeconds/$EndSeconds: 目标时间窗口；$MaxMessages: 目标条数，0 表示不限；$TypeFilters: 导出类型筛选数组。
# [返回] 分段导出使用的导出规格对象。
# 最近修改时间 2026-12-02 23:05:00 新增导出规格，把"导出什么"和"怎么分段落盘"解耦，便于两个导出按钮共用一条链路。
# 最近修改时间 2026-12-05 01:20:00 规格带上类型筛选：有筛选时 MaxMessages 指"筛选后"的条数，导出侧未达标会继续向前补导。
function New-ExportSpec {
    param(
        [string] $Chat,
        [long] $StartSeconds,
        [long] $EndSeconds,
        [int] $MaxMessages = 0,
        [string[]] $TypeFilters = @()
    )

    return [pscustomobject]@{
        Chat = $Chat
        StartSeconds = $StartSeconds
        EndSeconds = $EndSeconds
        MaxMessages = $MaxMessages
        TypeFilters = @($TypeFilters)
    }
}

# [参数] 无。
# [返回] 保存当前 GUI 后台 tdl 进程 ID 的文件路径。
# 最近修改时间 2026-05-25 00:35:00 记录 tdl 子进程，避免窗口中途退出后残留进程占用数据库。
function Get-ActiveTdlPidPath {
    return (Join-Path $Script:DataDir 'active-tdl.pid')
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-12-04 01:28:00 补一层按可执行文件路径的孤儿清理：PID 文件丢失时残留 tdl 会长期占着 bolt 库。
function Stop-TrackedTdlProcess {
    foreach ($pidPath in @((Get-ActiveTdlPidPath), (Get-LastTdlPidPath))) {
        if (-not (Test-Path -LiteralPath $pidPath)) {
            continue
        }

        $pidText = (Get-Content -LiteralPath $pidPath -Raw -Encoding UTF8).Trim()
        Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
        # 1. 多目标并发会同时记录多个 PID（每行一个），必须逐个清理：只杀第一个会留下占着会话副本的进程。
        foreach ($line in ($pidText -split "[`r`n]+")) {
            $candidate = $line.Trim()
            if ($candidate -notmatch '^\d+$') {
                continue
            }

            # 2. 只清理由本 GUI 记录过的 tdl.exe 进程，避免误杀用户手动启动的其它 PowerShell 任务。
            $process = Get-Process -Id ([int]$candidate) -ErrorAction SilentlyContinue
            if ($process -and $process.ProcessName -ieq 'tdl') {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                Add-Log "已清理上次未退出的 tdl 进程：$($process.Id)"
            }
        }
    }

    # 2. 崩溃或手工删除会让 PID 文件缺失，残留的 tdl 仍持有 bolt 数据库锁，新任务只能干等到锁超时。
    #    这里按可执行文件路径兜底，只清理本项目的 tdl.exe，不动用户其它位置的同名程序。
    foreach ($orphan in @(Get-Process -Name 'tdl' -ErrorAction SilentlyContinue)) {
        $orphanPath = $null
        try { $orphanPath = $orphan.Path } catch { $orphanPath = $null }
        if ([string]::IsNullOrWhiteSpace($orphanPath) -or $orphanPath -ne $Script:Tdl) {
            continue
        }
        Stop-Process -Id $orphan.Id -Force -ErrorAction SilentlyContinue
        Add-Log "已清理残留的 tdl 进程：$($orphan.Id)"
    }
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 23:45:00 增加手动停止入口，转发卡住时同时停止后台 Job 和当前 tdl 子进程。
function Stop-CurrentJob {
    if (-not $script:CurrentJob) {
        Add-Log '当前没有正在执行的任务。'
        return
    }

    $jobName = $script:CurrentJobName
    Add-Log "正在停止：$jobName"
    Stop-TrackedTdlProcess
    Stop-Job -Job $script:CurrentJob -ErrorAction SilentlyContinue
    Remove-Job -Job $script:CurrentJob -Force -ErrorAction SilentlyContinue
    $script:CurrentJob = $null
    $script:CurrentJobLastOutputAt = $null
    $script:PendingExportRecord = $null
    $jobTimer.Stop()
    if ($jobName -in @('导出收藏夹', '导出指定聊天')) {
        # 1. 导出是分段落盘的，停止后已完成的分段仍在导出文件里，可直接继续使用或转出。
        $progressPath = Get-ExportProgressPath
        Remove-Item -LiteralPath $progressPath -Force -ErrorAction SilentlyContinue
        Add-Log '已停止导出。已完成的分段结果保留在导出文件中，可直接用于转发；再次导出会从头覆盖该文件。'
        if (Test-Path -LiteralPath $exportPathBox.Text) {
            Add-Log "当前导出文件：$($exportPathBox.Text)"
        }
    }
    Set-UiBusy $false
    if ($jobName -notin @('导出收藏夹', '导出指定聊天')) {
        Add-Log "已停止：$jobName。已成功转发的记录会保留在历史中，下次勾选'跳过已转发'会从剩余记录继续。"
    }
}

# [参数] 无。
# [返回] 上次任务失败时 tdl 子进程 ID 的文件路径。
# 最近修改时间 2026-12-02 23:05:00 上次任务失败后进程已被清理，此时留存 PID 会在下次启动时被误杀。
function Get-LastTdlPidPath {
    return (Join-Path $Script:DataDir 'active-tdl.last.pid')
}

# [参数] $HostName: 目标主机；$Port: 目标端口；$TimeoutMilliseconds: 超时时间。
# [返回] TCP 能在超时内连通返回 true，否则 false。
# 最近修改时间 2026-05-25 00:55:00 在调用 tdl 前快速判断网络是否可用，避免网络断开时界面卡住。
function Test-TcpConnectionFast {
    param(
        [string] $HostName,
        [int] $Port,
        [int] $TimeoutMilliseconds = 3000
    )

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        # 1. 使用异步连接加短超时，避免 Test-NetConnection 在网络异常时等待过久。
        $async = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMilliseconds, $false)) {
            return $false
        }
        $client.EndConnect($async)
        return $true
    }
    catch {
        return $false
    }
    finally {
        if ($async -and $async.AsyncWaitHandle) {
            $async.AsyncWaitHandle.Close()
        }
        $client.Close()
    }
}

# [参数] 无。
# [返回] 网络或代理可连接返回 true，否则 false。
# 最近修改时间 2026-05-25 00:55:00 刷新/导出/转发前先快速检测网络，失败时立即提示用户。
function Test-TdlNetworkReady {
    $proxy = $proxyBox.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($proxy)) {
        # 1. 未设置代理时直接测试 Telegram HTTPS 入口，网络不通就不再启动 tdl。
        if (Test-TcpConnectionFast -HostName 'api.telegram.org' -Port 443) {
            return $true
        }
        Add-Log '网络检测失败：当前未填写代理，无法直连 Telegram。请填写可用代理后重试。'
        [System.Windows.Forms.MessageBox]::Show('当前网络无法直连 Telegram。请在“代理地址”填写可用代理，例如 socks5://127.0.0.1:7890，然后重试。', '网络不可用', 'OK', 'Warning') | Out-Null
        return $false
    }

    $proxyText = if ($proxy -match '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $proxy } else { "http://$proxy" }
    try {
        $uri = [System.Uri]$proxyText
    }
    catch {
        Add-Log "代理地址格式不正确：$proxy"
        [System.Windows.Forms.MessageBox]::Show('代理地址格式不正确。示例：socks5://127.0.0.1:7890 或 http://127.0.0.1:7890', '代理不可用', 'OK', 'Warning') | Out-Null
        return $false
    }

    if ([string]::IsNullOrWhiteSpace($uri.Host) -or $uri.Port -le 0) {
        Add-Log "代理地址缺少主机或端口：$proxy"
        [System.Windows.Forms.MessageBox]::Show('代理地址需要包含主机和端口。示例：socks5://127.0.0.1:7890', '代理不可用', 'OK', 'Warning') | Out-Null
        return $false
    }

    # 2. 设置代理时先检测本地/远程代理端口是否能连通，端口不通就快速失败。
    if (Test-TcpConnectionFast -HostName $uri.Host -Port $uri.Port) {
        return $true
    }
    Add-Log "代理检测失败：无法连接 $($uri.Host):$($uri.Port)。请确认代理软件已启动、端口正确。"
    [System.Windows.Forms.MessageBox]::Show("无法连接代理 $($uri.Host):$($uri.Port)。请确认代理软件已启动、端口正确后重试。", '代理不可用', 'OK', 'Warning') | Out-Null
    return $false
}

# [参数] 无。
# [返回] 超时配置文件路径。
# 最近修改时间 2026-12-02 23:30:00 超时属于运行期参数，落盘到 data/settings.json，重启后保持用户设定。
function Get-SettingsPath {
    return (Join-Path $Script:DataDir 'settings.json')
}

# [参数] 无。
# [返回] 配置项定义表：键为内部名，值含界面标签、默认值、上下限与 0 值语义。
# 最近修改时间 2026-12-02 23:30:00 集中声明所有可配置超时，避免界面、校验、落盘三处各写一套常量。
# 最近修改时间 2026-12-04 22:05:00 默认值上调：单批 180→600、静默 360→900、单段 1800→3600，减少限流等待被误判为卡死。
# 2026-12-06 14:10:00 单批与单段默认值下调到 60：超时后各重试 1 次即跳过，换来"卡死不拖整轮"。
#   单段 60 秒同时是硬上限（不再是"窗口长度的一半"的下限），窗口过宽时靠重试减半 + 跳过继续收敛。
# 2026-12-06 单批默认值回到 180：tdl 命中 FLOOD_WAIT 时会在进程内静默等待限流窗口（floodwait 中间件，
#   二进制里 middleware/floodwait 出现 17 次），60 秒会把"正在等限流窗口"的 tdl 杀掉，
#   杀掉后重发等于重新激活限流窗口，实测出现 12 批连续 124 秒的死循环。180 秒给 tdl 走完常见限流窗口。
function Get-TimeoutSettingDefinitions {
    return [ordered]@{
        'BatchTimeoutSeconds' = @{ Label = '转发单批超时(秒)'; Default = 180; Min = 0; Max = 86400; ZeroMeansUnlimited = $true;  Hint = '0 表示不限' }
        'StallTimeoutSeconds' = @{ Label = '静默超时(秒)';     Default = 900; Min = 0; Max = 86400; ZeroMeansUnlimited = $true;  Hint = '0 表示不限' }
        'SegmentMaxSeconds'   = @{ Label = '导出单段超时(秒)'; Default = 60; Min = 0; Max = 86400; ZeroMeansUnlimited = $true; Hint = '0 表示不限' }
        'SegmentMaxMessages'  = @{ Label = '导出单段条数';     Default = 3000; Min = 0; Max = 1000000; ZeroMeansUnlimited = $true; Hint = '0 表示不限' }
    }
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-12-02 23:30:00 读取 settings.json 覆盖脚本变量；文件缺失或损坏时回落到默认值，不阻塞启动。
function Import-Timeouts {
    $definitions = Get-TimeoutSettingDefinitions
    $path = Get-SettingsPath
    $stored = @{}
    if (Test-Path -LiteralPath $path) {
        try {
            $loaded = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($name in $definitions.Keys) {
                $property = $loaded.PSObject.Properties[$name]
                if ($null -ne $property) {
                    $stored[$name] = $property.Value
                }
            }
        }
        catch {
            Add-Log "读取超时配置失败，使用默认值：$($_.Exception.Message)"
        }
    }

    Apply-TimeoutValues $stored $false
}

# [参数] $Values: 键值表（可缺省）；$Persist: 是否立刻写回 settings.json。
# [返回] 无。
# 最近修改时间 2026-12-02 23:30:00 统一做范围钳制，越界值不会进入运行期，避免 0 与负数混淆。
function Apply-TimeoutValues {
    param(
        [hashtable] $Values = @{},
        [bool] $Persist = $true
    )

    $definitions = Get-TimeoutSettingDefinitions
    $resolved = [ordered]@{}
    foreach ($name in $definitions.Keys) {
        $definition = $definitions[$name]
        $value = $definition.Default
        if ($Values.ContainsKey($name) -and $null -ne $Values[$name]) {
            $parsed = 0
            if ([int]::TryParse([string]$Values[$name], [ref]$parsed)) {
                $value = $parsed
            }
        }
        $value = [Math]::Min([int]$definition.Max, [Math]::Max([int]$definition.Min, [int]$value))
        $resolved[$name] = $value
    }

    $script:TdlBatchTimeoutSeconds = [int]$resolved['BatchTimeoutSeconds']
    $script:JobStallTimeoutSeconds = [int]$resolved['StallTimeoutSeconds']
    $script:ExportSegmentMaxSeconds = [int]$resolved['SegmentMaxSeconds']
    $script:ExportSegmentMaxMessages = [int]$resolved['SegmentMaxMessages']

    if ($Persist) {
        try {
            $resolved | ConvertTo-Json | Set-Content -LiteralPath (Get-SettingsPath) -Encoding UTF8
        }
        catch {
            Add-Log "保存超时配置失败：$($_.Exception.Message)"
        }
    }
}

# [参数] 无。
# [返回] 当前超时的可读描述，用于启动日志。
# 最近修改时间 2026-12-02 23:30:00 把 0 值渲染成"不限"，用户看日志即可确认生效配置。
function Format-TimeoutSummary {
    $definitions = Get-TimeoutSettingDefinitions
    $current = @{
        'BatchTimeoutSeconds' = $script:TdlBatchTimeoutSeconds
        'StallTimeoutSeconds' = $script:JobStallTimeoutSeconds
        'SegmentMaxSeconds'   = $script:ExportSegmentMaxSeconds
        'SegmentMaxMessages'  = $script:ExportSegmentMaxMessages
    }
    $parts = @()
    foreach ($name in $definitions.Keys) {
        $value = $current[$name]
        $text = if ($value -le 0) { '不限' } else { [string]$value }
        $parts += ("{0}={1}" -f $definitions[$name].Label, $text)
    }
    return ($parts -join '；')
}

# [参数] 无。
# [返回] 当前导出进度状态文件的路径。
# 最近修改时间 2026-12-02 23:15:00 汇总后台进度与已落盘条数，界面和日志共享同一份进度快照。
function Get-ExportProgressPath {
    return (Join-Path $Script:DataDir 'export-progress.json')
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-12-02 23:15:00 每个新任务开始时清空旧进度，避免状态栏残留上一次导出的条数。
function Reset-ExportProgress {
    Remove-Item -LiteralPath (Get-ExportProgressPath) -Force -ErrorAction SilentlyContinue
    $script:ExportProgressState = $null
    if ($statusLabel -and -not $script:CurrentJob) {
        $statusLabel.Text = '空闲'
    }
}

# [参数] $Progress: 后台任务回传的 tdl 进度对象（Count/Elapsed/Rate/Done/Failed）。
# [返回] 无。
# 最近修改时间 2026-12-02 23:15:00 把 tdl 进度换算成"已导出 N 条 / 速率 / 耗时"并写入状态栏。
function Update-ExportProgressUi {
    param($Progress)

    if ($null -eq $Progress) {
        return
    }
    $segmentMessages = if ($null -ne $Progress.Count) { [int]$Progress.Count } else { 0 }
    $state = [pscustomobject]@{
        SegmentMessages = $segmentMessages
        Elapsed = [string]$Progress.Elapsed
        Rate = [string]$Progress.Rate
        Done = [bool]$Progress.Done
        Failed = [bool]$Progress.Failed
        UpdatedAt = (Get-Date).ToString('HH:mm:ss')
    }
    $script:ExportProgressState = $state
    try {
        $state | ConvertTo-Json -Compress | Set-Content -LiteralPath (Get-ExportProgressPath) -Encoding UTF8
    }
    catch {
    }

    if ($statusLabel) {
        $statusLabel.Text = Format-ExportProgressText $state
    }
    if ($progressBar -and $state.Done) {
        $progressBar.Style = 'Marquee'
    }
}

# [参数] $State: 进度快照对象。
# [返回] 适合状态栏展示的单行文本。
# 最近修改时间 2026-12-02 23:15:00 统一状态栏文案，done 与失败分别给出明确措辞。
function Format-ExportProgressText {
    param($State)

    if ($null -eq $State) {
        return "正在执行：$script:CurrentJobName"
    }
    if ($State.Failed) {
        return ("正在执行：{0}｜本段 tdl 报告异常，准备重试" -f $script:CurrentJobName)
    }
    if ($State.Done) {
        return ("正在执行：{0}｜本段已导出 {1} 条，耗时 {2}，正在落盘" -f $script:CurrentJobName, $State.SegmentMessages, $State.Elapsed)
    }
    if ($State.SegmentMessages -gt 0) {
        return ("正在执行：{0}｜本段已导出 {1} 条，已耗时 {2}（{3}）" -f $script:CurrentJobName, $State.SegmentMessages, $State.Elapsed, $State.Rate)
    }
    return "正在执行：$script:CurrentJobName｜已连接 Telegram，等待首条消息…"
}

# [参数] $Busy: 是否进入任务执行状态。
# [返回] 无。
# 最近修改时间 2026-05-24 23:30:00 保留聊天列表查看和数据目录按钮可用，方便任务中随时查看文件。
function Set-UiBusy {
    param([bool] $Busy)

    $buttons = @(
        $loginButton, $listChatsButton, $exportSavedButton, $exportChatButton,
        $dryRunButton, $forwardButton, $batchForwardButton, $multiTargetButton, $browseExportButton,
        $exportRecordButton, $clearExportButton, $clearHistoryButton, $cliButton
    )
    foreach ($button in $buttons) {
        $button.Enabled = -not $Busy
    }
    if ($stopJobButton) {
        $stopJobButton.Enabled = $Busy
    }
    $progressBar.Style = if ($Busy) { 'Marquee' } else { 'Blocks' }
    $statusLabel.Text = if ($Busy) { Format-ExportProgressText $script:ExportProgressState } else { '空闲' }
}

# [参数] $Name: 任务名称；$ScriptBlock: 后台执行逻辑；$ArgumentList: 后台参数。
# [返回] 无。
# 最近修改时间 2026-05-25 00:35:00 启动任务前清理上次异常退出残留的 tdl 子进程。
function Start-GuiJob {
    param(
        [string] $Name,
        [scriptblock] $ScriptBlock,
        [object[]] $ArgumentList
    )

    if ($script:CurrentJob) {
        [System.Windows.Forms.MessageBox]::Show('已有任务正在执行，请等待完成。', '提示', 'OK', 'Information') | Out-Null
        return $false
    }

    # 1. 新任务启动前先清理异常退出留下的 tdl 子进程，防止 bolt 数据库继续被占用。
    Stop-TrackedTdlProcess
    # 2. 网络或代理不可用时立即返回，避免 tdl 在 chat ls/export/forward 阶段长时间卡住。
    if (-not (Test-TdlNetworkReady)) {
        return $false
    }
    # 3. 记录当前任务，并重置日志读取游标，避免定时轮询重复输出旧内容。
    $script:CurrentJobName = $Name
    $script:CurrentJob = Start-Job -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList
    $script:CurrentJobOutputCount = 0
    $script:CurrentJobLastOutputAt = Get-Date
    Set-UiBusy $true
    Add-Log "开始：$Name"
    $jobTimer.Start()
    return $true
}

# [参数] 无。
# [返回] tdl 支持的转发模式参数。
# 最近修改时间 2026-05-24 21:05:00 将中文界面选项映射为 tdl 英文参数。
function Get-SelectedForwardMode {
    # 1. 界面显示中文选项，实际调用 tdl 时仍使用它要求的英文参数。
    if ($modeBox.SelectedIndex -eq 1) {
        return 'clone'
    }

    return 'direct'
}

# [参数] 无。
# [返回] 当前导出类型筛选的选中项数组。
# 最近修改时间 2026-05-25 23:50:00 新增导出类型多选，支持按文本和文件后缀筛选导出的消息记录。
function Get-SelectedExportTypeFilters {
    return @($script:ExportTypeFilters)
}

# [参数] $Message: 导出的单条消息对象；$Filters: 类型筛选数组。
# [返回] 符合任一筛选类型返回 true；未选择筛选时返回 true。
# 最近修改时间 2026-05-25 23:50:00 统一判断文本、小说和常见文件后缀，避免导出后还要手工删记录。
function Test-ExportMessageType {
    param(
        $Message,
        [string[]] $Filters
    )

    if (-not $Filters -or $Filters.Count -eq 0) {
        return $true
    }

    $file = if ($Message.file) { [string]$Message.file } else { '' }
    $text = if ($Message.text) { [string]$Message.text } else { '' }
    $extension = [System.IO.Path]::GetExtension($file).TrimStart('.').ToLowerInvariant()

    foreach ($filter in $Filters) {
        switch ($filter) {
            'text' {
                if (-not [string]::IsNullOrWhiteSpace($text) -and [string]::IsNullOrWhiteSpace($file)) { return $true }
            }
            'txt' {
                if ($extension -eq 'txt') { return $true }
            }
            'video' {
                if ($extension -in @('mp4', 'mkv', 'mov', 'avi', 'wmv', 'flv', 'webm', 'm4v')) { return $true }
            }
            'novel' {
                if ($file -match '(?i)小说|novel' -or $text -match '(?i)小说|novel') { return $true }
            }
            'epub' {
                if ($extension -eq 'epub') { return $true }
            }
            'mp4' {
                if ($extension -eq 'mp4') { return $true }
            }
        }
    }
    return $false
}

# [参数] $Path: 导出 JSON 路径；$Filters: 类型筛选数组。
# [返回] 筛选后的消息条数；未选择筛选时返回原消息条数。
# 最近修改时间 2026-05-25 23:50:00 导出完成后按用户多选类型裁剪 JSON，只保留要转发的记录。
function Apply-ExportTypeFilter {
    param(
        [string] $Path,
        [string[]] $Filters
    )

    $payload = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $payload.messages) {
        throw "导出文件缺少 messages：$Path"
    }

    $messages = @($payload.messages)
    if (-not $Filters -or $Filters.Count -eq 0) {
        return $messages.Count
    }

    $payload.messages = @($messages | Where-Object { Test-ExportMessageType $_ $Filters })
    $json = $payload | ConvertTo-Json -Depth 100
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    return @($payload.messages).Count
}

# [参数] $Filters: 类型筛选数组。
# [返回] 展示用的筛选名称。
# 最近修改时间 2026-05-25 23:50:00 导出记录中展示用户选择过的类型筛选。
function Format-ExportTypeFilters {
    param([string[]] $Filters)

    if (-not $Filters -or $Filters.Count -eq 0) {
        return '全部类型'
    }

    $map = @{
        text = '文本'
        txt = 'TXT'
        video = '视频'
        novel = '小说'
        epub = 'EPUB'
        mp4 = 'MP4'
    }
    return (($Filters | ForEach-Object { $map[$_] }) -join '、')
}

# [参数] $Value: 需要转换的本地时间。
# [返回] tdl 时间范围参数使用的 Unix 秒级时间戳。
# 最近修改时间 2026-05-27 01:10:00 增加日期范围导出时把界面时间转换为 tdl 输入参数。
function Convert-DateTimeToUnixSeconds {
    param([datetime] $Value)

    # 1. DateTimePicker 返回本地时间，这里按当前系统时区转换为 Telegram 查询需要的 Unix 秒。
    $offset = New-Object System.DateTimeOffset($Value)
    return [long]$offset.ToUnixTimeSeconds()
}

# [参数] $StartValue: 开始时间；$EndValue: 结束时间。
# [返回] 导出记录中展示的日期范围文本。
# 最近修改时间 2026-05-27 01:10:00 统一日期范围在按钮和导出记录中的显示格式。
function Format-ExportTimeRange {
    param(
        [datetime] $StartValue,
        [datetime] $EndValue
    )

    return ("{0} 至 {1}" -f $StartValue.ToString('yyyy-MM-dd HH:mm:ss'), $EndValue.ToString('yyyy-MM-dd HH:mm:ss'))
}

# [参数] $Title: 弹窗标题；$StartValue: 当前开始时间；$EndValue: 当前结束时间。
# [返回] 用户确认后的开始和结束时间；取消时返回空。
# 最近修改时间 2026-05-27 01:10:00 新增日期范围选择弹窗，避免主界面塞入过宽日期输入框。
function Show-ExportTimeRangeDialog {
    param(
        [string] $Title,
        [datetime] $StartValue,
        [datetime] $EndValue
    )

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = $Title
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ClientSize = New-Object System.Drawing.Size(340, 170)
    $dialog.Font = $form.Font

    $startLabel = New-Object System.Windows.Forms.Label
    $startLabel.Text = '开始时间'
    $startLabel.SetBounds(24, 26, 70, 22)
    $dialog.Controls.Add($startLabel)

    $startPicker = New-Object System.Windows.Forms.DateTimePicker
    $startPicker.Format = 'Custom'
    $startPicker.CustomFormat = 'yyyy-MM-dd HH:mm:ss'
    $startPicker.Value = $StartValue
    $startPicker.SetBounds(96, 24, 200, 24)
    $dialog.Controls.Add($startPicker)

    $endLabel = New-Object System.Windows.Forms.Label
    $endLabel.Text = '结束时间'
    $endLabel.SetBounds(24, 66, 70, 22)
    $dialog.Controls.Add($endLabel)

    $endPicker = New-Object System.Windows.Forms.DateTimePicker
    $endPicker.Format = 'Custom'
    $endPicker.CustomFormat = 'yyyy-MM-dd HH:mm:ss'
    $endPicker.Value = $EndValue
    $endPicker.SetBounds(96, 64, 200, 24)
    $dialog.Controls.Add($endPicker)

    $cancelButton = New-Object System.Windows.Forms.Button
    $cancelButton.Text = '取消'
    $cancelButton.SetBounds(120, 112, 80, 30)
    $dialog.Controls.Add($cancelButton)

    $okButton = New-Object System.Windows.Forms.Button
    $okButton.Text = '确定'
    $okButton.SetBounds(216, 112, 80, 30)
    $dialog.Controls.Add($okButton)

    $selectedRange = $null
    $cancelButton.Add_Click({ $dialog.Close() })
    $okButton.Add_Click({
        if ($startPicker.Value -gt $endPicker.Value) {
            [System.Windows.Forms.MessageBox]::Show('开始时间不能晚于结束时间。', '日期范围无效', 'OK', 'Warning') | Out-Null
            return
        }

        # 1. 只在用户确认后写回范围，取消弹窗不会覆盖当前选择。
        $script:selectedExportTimeRange = [pscustomobject]@{
            Start = $startPicker.Value
            End = $endPicker.Value
        }
        $dialog.Close()
    })

    $script:selectedExportTimeRange = $null
    [void]$dialog.ShowDialog($form)
    $selectedRange = $script:selectedExportTimeRange
    $script:selectedExportTimeRange = $null
    return $selectedRange
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-27 01:10:00 根据导出模式切换最近条数和日期范围选择控件。
function Update-ExportModeControls {
    # 1. 收藏夹和普通聊天共用三种模式，只显示当前模式真正需要填写的输入控件。
    if ($savedLatestCountBox) {
        $savedLatestCountBox.Visible = ($savedModeBox.SelectedIndex -eq 1)
    }
    if ($savedRangeButton) {
        $savedRangeButton.Visible = ($savedModeBox.SelectedIndex -eq 2)
        if ($exportTimeRangeToolTip) {
            $exportTimeRangeToolTip.SetToolTip($savedRangeButton, (Format-ExportTimeRange $script:SavedExportRangeStart $script:SavedExportRangeEnd))
        }
    }

    if ($latestCountBox) {
        $latestCountBox.Visible = ($exportModeBox.SelectedIndex -eq 1)
    }
    if ($chatRangeButton) {
        $chatRangeButton.Visible = ($exportModeBox.SelectedIndex -eq 2)
        if ($exportTimeRangeToolTip) {
            $exportTimeRangeToolTip.SetToolTip($chatRangeButton, (Format-ExportTimeRange $script:ChatExportRangeStart $script:ChatExportRangeEnd))
        }
    }
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-26 00:20:00 用弹窗承载导出类型多选，避免主界面右侧内容被裁切。
function Show-ExportTypeFilterDialog {
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = '选择导出类型'
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ClientSize = New-Object System.Drawing.Size(260, 190)
    $dialog.Font = $form.Font

    $items = @(
        @{ Key = 'text'; Text = '文本' },
        @{ Key = 'txt'; Text = 'TXT 文件' },
        @{ Key = 'video'; Text = '视频' },
        @{ Key = 'novel'; Text = '小说' },
        @{ Key = 'epub'; Text = 'EPUB' },
        @{ Key = 'mp4'; Text = 'MP4' }
    )

    $checks = @{}
    for ($i = 0; $i -lt $items.Count; $i++) {
        $item = $items[$i]
        $check = New-Object System.Windows.Forms.CheckBox
        $check.Text = $item.Text
        $check.SetBounds(24 + (($i % 2) * 110), 22 + ([Math]::Floor($i / 2) * 30), 100, 24)
        $check.Checked = @($script:ExportTypeFilters) -contains $item.Key
        $dialog.Controls.Add($check)
        $checks[$item.Key] = $check
    }

    $clearButton = New-Object System.Windows.Forms.Button
    $clearButton.Text = '全部类型'
    $clearButton.SetBounds(24, 122, 90, 30)
    $dialog.Controls.Add($clearButton)

    $okButton = New-Object System.Windows.Forms.Button
    $okButton.Text = '确定'
    $okButton.SetBounds(126, 122, 80, 30)
    $dialog.Controls.Add($okButton)

    # 1. “全部类型”通过清空筛选实现，后续导出不会裁剪任何记录。
    $clearButton.Add_Click({
        foreach ($check in $checks.Values) {
            $check.Checked = $false
        }
    })

    $okButton.Add_Click({
        $selected = @()
        foreach ($item in $items) {
            if ($checks[$item.Key].Checked) {
                $selected += $item.Key
            }
        }
        $script:ExportTypeFilters = @($selected)
        $exportTypeButton.Text = "类型：$(Format-ExportTypeFilters $script:ExportTypeFilters)"
        $dialog.Close()
    })

    [void]$dialog.ShowDialog($form)
}

# [参数] 无。
# [返回] tdl 代理参数数组；未配置代理时返回空数组。
# 最近修改时间 2026-12-03 00:55:00 原先 return @() 经管道展开后会让调用方拿到 $null，[array]::IndexOf 随即抛
#   "使用 2 个参数调用 IndexOf 时发生异常：值不能为 null，参数名 array"，所有任务启动即崩。改用逗号前置消除空管道。
function Get-ProxyArguments {
    $proxy = $proxyBox.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($proxy)) {
        return , @()
    }

    return , @('--proxy', $proxy)
}

# [参数] 无。
# [返回] 当前命名空间对应的本地登录会话文件路径。
# 最近修改时间 2026-05-24 23:45:00 新增登录状态检测和重新扫码入口所需的会话路径。
function Get-LoginSessionPath {
    return (Join-Path $Script:StoragePath $Script:Namespace)
}

# [参数] 无。
# [返回] 检测到本地登录会话文件时返回 true，否则 false。
# 最近修改时间 2026-05-24 23:45:00 启动时识别已有登录记录，避免要求用户重复扫码。
function Test-LoginSession {
    $sessionPath = Get-LoginSessionPath
    if (-not (Test-Path -LiteralPath $sessionPath)) {
        return $false
    }

    $sessionFile = Get-Item -LiteralPath $sessionPath -ErrorAction SilentlyContinue
    return $sessionFile -and $sessionFile.Length -gt 0
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-24 23:45:00 根据本地会话存在情况更新登录按钮和状态提示。
function Update-LoginStateUi {
    # 1. 本地存在会话文件时先允许直接使用；如果账号过期，刷新聊天会给出 tdl 的实际错误。
    if (Test-LoginSession) {
        $loginButton.Text = '重新扫码登录'
        $loginStateLabel.Text = '已检测到本地登录记录，可直接刷新聊天或导出消息。'
    }
    else {
        $loginButton.Text = '扫码登录'
        $loginStateLabel.Text = '未检测到本地登录记录，请先扫码登录。'
    }
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-24 23:45:00 清除当前命名空间本地会话，用于退出登录后重新扫码。
function Clear-LoginSession {
    $storageRoot = [System.IO.Path]::GetFullPath($Script:StoragePath)
    $sessionPath = [System.IO.Path]::GetFullPath((Get-LoginSessionPath))
    if (-not $sessionPath.StartsWith($storageRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "会话路径异常，已取消清理：$sessionPath"
    }

    # 1. 只删除当前 namespace 的 tdl 会话文件，不影响 data 目录里的导出 JSON、聊天列表和转发历史。
    if (Test-Path -LiteralPath $sessionPath) {
        Remove-Item -LiteralPath $sessionPath -Force
    }
    Update-LoginStateUi
    Add-Log '已清除本地登录记录，接下来会重新生成二维码。'
}

# [参数] $Arguments: 进程参数数组。
# [返回] 可传给 ProcessStartInfo.Arguments 的命令行字符串。
# 最近修改时间 2026-05-24 23:25:00 按 Windows argv 规则修正带空格路径的进程参数拼接。
function Join-ProcessArguments {
    param([string[]] $Arguments)

    # 1. PowerShell 5.1 没有 ProcessStartInfo.ArgumentList，这里按 Windows argv 规则手动完成安全引用。
    return ($Arguments | ForEach-Object {
        $argument = [string]$_
        if ($argument -notmatch '[\s"]' -and $argument.Length -gt 0) {
            $argument
        }
        else {
            $builder = New-Object System.Text.StringBuilder
            [void]$builder.Append('"')
            $slashCount = 0
            foreach ($char in $argument.ToCharArray()) {
                if ($char -eq '\') {
                    $slashCount++
                    continue
                }
                if ($char -eq '"') {
                    [void]$builder.Append('\', ($slashCount * 2 + 1))
                    [void]$builder.Append('"')
                    $slashCount = 0
                    continue
                }
                if ($slashCount -gt 0) {
                    [void]$builder.Append('\', $slashCount)
                    $slashCount = 0
                }
                [void]$builder.Append($char)
            }
            if ($slashCount -gt 0) {
                [void]$builder.Append('\', ($slashCount * 2))
            }
            [void]$builder.Append('"')
            $builder.ToString()
        }
    }) -join ' '
}

# [参数] $Line: 子进程输出的一行文本。
# [返回] 无。
# 最近修改时间 2026-12-04 01:15:00 纯数字行视为频道 ID 清单，去掉时间戳写入，便于整块复制。
function Add-ProcessLine {
    param([string] $Line)

    if ([string]::IsNullOrWhiteSpace($Line)) {
        return
    }

    $trimmed = $Line.Trim()
    # 1. 批量创建收尾会一行一个打印频道 ID，这类行不加时间戳，框选后可直接粘到批量操作输入框。
    if ($trimmed -match '^\d{6,}$') {
        Add-Log $trimmed -NoTimestamp
        return
    }
    Add-Log $trimmed
}

# [参数] $Process: 已启动且重定向了 stdout/stderr 的进程；$Dialog: 所属对话框，关闭时终止子进程。
# [返回] 进程完整的标准输出文本（stderr 已逐行写入日志窗口）。
# 最近修改时间 2026-12-04 01:05:00 新增逐行流式读取，让批量创建/批量设管理员的日志实时可见。
function Receive-ProcessStreaming {
    param(
        [System.Diagnostics.Process] $Process,
        [System.Windows.Forms.Form] $Dialog
    )

    # 1. 每次只挂一个 ReadLineAsync：子进程暂时没有输出时任务保持未完成，界面不会被阻塞。
    $pendingErrTask = $Process.StandardError.ReadLineAsync()
    $pendingOutTask = $Process.StandardOutput.ReadLineAsync()
    $stdoutParts = @()

    while (-not $Process.HasExited) {
        while ($pendingErrTask.IsCompleted) {
            $line = $pendingErrTask.Result
            if ($null -eq $line) { break }
            Add-ProcessLine $line
            $pendingErrTask = $Process.StandardError.ReadLineAsync()
        }
        while ($pendingOutTask.IsCompleted) {
            $line = $pendingOutTask.Result
            if ($null -eq $line) { break }
            $stdoutParts += $line
            $pendingOutTask = $Process.StandardOutput.ReadLineAsync()
        }
        if ($logBox) { $logBox.Refresh() }

        # 2. 用户中途关窗时立刻终止子进程，避免后台继续对 Telegram 做写操作。
        if ($Dialog -and $Dialog.IsDisposed) {
            try { if (-not $Process.HasExited) { $Process.Kill() } } catch { }
            break
        }
        [void]$Process.WaitForExit(120)
        [System.Windows.Forms.Application]::DoEvents()
    }

    # 3. 进程退出后把缓冲里剩余的行取干净，保证末几行日志和 JSON 都不丢。
    # 最近修改时间 2026-12-06 03:40:00 原写法只认 IsCompleted：ReadLineAsync 的完成回调是异步的，
    # 进程刚退出时任务几乎必然还没完成，于是整段尾部输出（批量结果的 JSON）被直接丢弃，
    # GUI 便误报“未收到有效结果”。改为带截止时间的 Wait 收敛，数据全部读干净才退出循环。
    $drainDeadline = [DateTime]::UtcNow.AddSeconds(15)
    while ($null -ne $pendingErrTask) {
        $remainingMs = ($drainDeadline - [DateTime]::UtcNow).TotalMilliseconds
        if ($remainingMs -le 0) { break }
        try {
            if (-not $pendingErrTask.Wait([int]$remainingMs)) { break }
            $line = $pendingErrTask.Result
        }
        catch { break }
        if ($null -eq $line) { break }
        Add-ProcessLine $line
        $pendingErrTask = $Process.StandardError.ReadLineAsync()
    }
    # 两条流各自独立计时，避免 stderr 数据多时把 stdout 的收尾预算吃掉。
    $drainDeadline = [DateTime]::UtcNow.AddSeconds(15)
    while ($null -ne $pendingOutTask) {
        $remainingMs = ($drainDeadline - [DateTime]::UtcNow).TotalMilliseconds
        if ($remainingMs -le 0) { break }
        try {
            if (-not $pendingOutTask.Wait([int]$remainingMs)) { break }
            $line = $pendingOutTask.Result
        }
        catch { break }
        if ($null -eq $line) { break }
        $stdoutParts += $line
        $pendingOutTask = $Process.StandardOutput.ReadLineAsync()
    }

    return ($stdoutParts -join [Environment]::NewLine)
}

# [参数] 无。
# [返回] 聊天列表文件完整路径。
# 最近修改时间 2026-05-24 23:25:00 新增聊天列表窗口复用的路径入口。
function Get-ChatListPath {
    return (Join-Path $Script:DataDir 'chats.txt')
}

# [参数] $Text: 待测文本。
# [返回] 该文本在等宽终端里占用的显示列数（中文/全角/常见 emoji 记 2 列）。
# 最近修改时间 2026-12-06 16:05:00 新增：tdl chat ls 的列宽是按显示宽度补齐的，
#   用字符串长度判断列边界会把中文名称算窄，必须按显示宽度计算。
function Get-DisplayWidth {
    param([string] $Text)

    if ([string]::IsNullOrEmpty($Text)) {
        return 0
    }
    $width = 0
    # 1. 按文本元素遍历：emoji 与变体选择符是代理对，逐 char 遍历会把一个字符算成两列。
    $enumerator = [System.Globalization.StringInfo]::GetTextElementEnumerator($Text)
    while ($enumerator.MoveNext()) {
        $element = [string]$enumerator.Current
        # 2. 带 emoji 呈现选择符（U+FE0F）的元素一律按 2 列：⭕️ / ❤️ 这类符号的基码点在窄区间里，
        #    但终端实际渲染成宽字符，只看码点区间会把它们算窄 1 列。
        if ($element.Length -gt 1 -and $element.IndexOf([char]0xFE0F) -ge 0) {
            $width += 2
            continue
        }
        # 3. 代理对必须换算成真实码点：直接取 [char] 拿到的是高位代理（0xD83D），
        #    落在任何区间之外，emoji 会被算成 1 列，名称列宽判断随之失效。
        $code = [char]::ConvertToUtf32($element, 0)
        $isWide = $false
        if ($code -ge 0x1100) {
            $isWide = (
                ($code -le 0x115F) -or
                ($code -ge 0x2E80 -and $code -le 0x303E) -or
                ($code -ge 0x3041 -and $code -le 0x33FF) -or
                ($code -ge 0x3400 -and $code -le 0x4DBF) -or
                ($code -ge 0x4E00 -and $code -le 0x9FFF) -or
                ($code -ge 0xA000 -and $code -le 0xA4CF) -or
                ($code -ge 0xA960 -and $code -le 0xA97F) -or
                ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
                ($code -ge 0xF900 -and $code -le 0xFAFF) -or
                ($code -ge 0xFE10 -and $code -le 0xFE19) -or
                ($code -ge 0xFE30 -and $code -le 0xFE6F) -or
                ($code -ge 0xFF00 -and $code -le 0xFF60) -or
                ($code -ge 0xFFE0 -and $code -le 0xFFE6) -or
                ($code -ge 0x1F1E6 -and $code -le 0x1F1FF) -or
                ($code -ge 0x1F300 -and $code -le 0x1F64F) -or
                ($code -ge 0x1F680 -and $code -le 0x1F6FF) -or
                ($code -ge 0x1F900 -and $code -le 0x1F9FF)
            )
        }
        $width += $(if ($isWide) { 2 } else { 1 })
    }
    return $width
}

# [参数] $Line: chats.txt 中的一行固定宽度文本。
# [返回] 拆分后的聊天列表字段对象，无法解析时返回 null。
# 最近修改时间 2026-05-25 00:05:00 新增聊天列表表格解析，避免只用文本框显示。
# 最近修改时间 2026-12-06 16:05:00 重写：tdl chat ls 的列宽按显示宽度补齐，长值会被截断成「...」并
#   挤满整列，于是列与列之间只剩 1 个空格（610 行里 604 行如此），旧写法按 2+ 空格切分会把
#   「ID + 类型」粘成一段、把「用户名」并进名称列，导致按用户名检索永远落空
#   （https://t.me/huanshexiaoshuo 明明已在 chats.txt 里却提示「本地列表里没有」）。
#   现在先正则切出 ID 与类型，再摘 Topics，最后按列宽与用户名形状分离名称与用户名。
function ConvertFrom-ChatListLine {
    param([string] $Line)

    if ([string]::IsNullOrWhiteSpace($Line) -or $Line -match '^\s*ID\s+Type\s+VisibleName\s+Username\s+Topics\s*$') {
        return $null
    }

    # 1. ID 与类型是 tdl 固定输出的前两列，形状稳定，用正则直接切，不依赖中间有多少空格。
    if ($Line -notmatch '^\s*(?<id>-?\d{5,})\s+(?<type>[A-Za-z]+)\s+(?<rest>.*)$') {
        return $null
    }
    $id = $Matches['id']
    $type = $Matches['type']
    $rest = $Matches['rest'].TrimEnd()

    # 2. 摘掉尾部 Topics：要么是单独的 '-'，要么是「话题ID: 标题, ...」列表。
    #    优先按 2+ 空格找列边界；名称与用户名挤满整列时 Topics 前只剩 1 个空格，才退回单空格匹配。
    $topics = '-'
    $body = $rest
    if ($rest -match '^(?<body>.*\S)\s{2,}-\s*$') {
        $body = $Matches['body'].TrimEnd()
    }
    elseif ($rest -match '^(?<body>.*[^\s-])\s-\s*$') {
        # 1. 要求分隔符前不是 '-'：避免把名称/用户名里的连字符当成 Topics 占位。
        $body = $Matches['body'].TrimEnd()
    }
    elseif ($rest -match '^(?<body>.*?)\s{2,}(?<tail>\d+\s*:\s*.+)$') {
        $body = $Matches['body'].TrimEnd()
        $topics = $Matches['tail'].Trim()
    }

    # 3. 名称与用户名之间若有列宽空隙（2+ 空格），空隙就是可靠的列边界。
    $segments = @($body -split '\s{2,}' | Where-Object { $_ -ne '' })
    $name = ''
    $username = ''
    if ($segments.Count -ge 2) {
        $candidate = $segments[$segments.Count - 1].Trim()
        if (Test-ChatUsernameToken $candidate) {
            $username = $candidate
            $name = ($segments[0..($segments.Count - 2)] -join '  ').Trim()
        }
        else {
            $name = ($segments -join '  ').Trim()
        }
    }
    elseif ($segments.Count -eq 1) {
        # 4. 只剩一段说明名称挤满了整列，用户名紧贴其后只有一个空格：按「名称列宽」判断。
        $single = $segments[0].Trim()
        $name = $single
        if ($single -match '^(?<n>.+?)\s+(?<u>-|[A-Za-z][A-Za-z0-9_]{3,31}(?:\.\.\.)?)$') {
            $left = $Matches['n']
            $right = $Matches['u']
            # 1. 用户名占位 '-' 只会出现在用户名列，名称本身不会以单空格 + 单个 '-' 结尾。
            # 2. 名称列宽 21 列：被截断的名称会填满整列，右侧必然是用户名列。
            #    阈值取 19 而非 21，给 emoji/变体选择符等宽度误差留 2 列余量；
            #    未被截断的短名称（如「Adult Video Down」）只有十来个字符，那个词属于名称本身。
            if ($right -eq '-' -or $left.EndsWith('...') -or (Get-DisplayWidth $left) -ge 19) {
                $name = $left
                $username = $right
            }
        }
    }

    return [pscustomobject]@{
        Id = $id
        Type = $type
        VisibleName = $name
        Username = $username
        Topics = $topics
    }
}

# [参数] $Token: 疑似用户名的一段文本（可能被 tdl 截断成「xxx...」）。
# [返回] true 表示形状符合 Telegram 用户名，或是表示「无用户名」的占位 '-'。
# 最近修改时间 2026-12-06 16:05:00 新增：名称与用户名的分离只认两种形状，避免把名称里的普通单词误当用户名。
function Test-ChatUsernameToken {
    param([string] $Token)

    if ([string]::IsNullOrWhiteSpace($Token)) {
        return $false
    }
    $value = $Token.Trim()
    if ($value -eq '-') {
        return $true
    }
    return ($value -match '^[A-Za-z][A-Za-z0-9_]{3,31}(?:\.\.\.)?$')
}

# [参数] 无。
# [返回] chats.txt 中解析出的聊天记录数组。
# 最近修改时间 2026-05-25 00:25:00 为源聊天和目标群组下拉选择提供统一数据源。
function Get-ChatListRows {
    $path = Get-ChatListPath
    if (-not (Test-Path -LiteralPath $path)) {
        return @()
    }

    # 1. 下拉框和聊天列表窗口都使用同一套解析逻辑，避免两个位置看到的数据不一致。
    return @(Get-Content -LiteralPath $path -Encoding UTF8 |
        ForEach-Object { ConvertFrom-ChatListLine $_ } |
        Where-Object { $null -ne $_ })
}

# [参数] $Row: 聊天记录对象。
# [返回] 下拉框显示文本。
# 最近修改时间 2026-05-25 00:25:00 统一聊天下拉项显示格式，便于用户按名称识别。
function Format-ChatOption {
    param($Row)

    $name = if ([string]::IsNullOrWhiteSpace($Row.VisibleName)) { '-' } else { $Row.VisibleName }
    $username = if ([string]::IsNullOrWhiteSpace($Row.Username) -or $Row.Username -eq '-') { '' } else { " @$($Row.Username)" }
    return ("{0} | {1} | {2}{3}" -f $name, $Row.Type, $Row.Id, $username)
}

# [参数] $Count: 当前有效聊天记录数。
# [返回] 无。
# 最近修改时间 2026-05-25 01:05:00 在查看聊天列表按钮上直接展示当前可用聊天数量。
function Update-ChatListButtonText {
    param([int] $Count = -1)

    if (-not $chatListButton) {
        return
    }

    # 1. 未传入数量时从 chats.txt 重新统计，保证启动后按钮也能显示已有记录数量。
    if ($Count -lt 0) {
        $Count = @(Get-ChatListRows).Count
    }
    $chatListButton.Text = "查看聊天列表（$Count 条）"
}

# [参数] $ComboBox: 需要填充的下拉框；$Rows: 聊天记录数组。
# [返回] 无。
# 最近修改时间 2026-05-25 00:40:00 支持按输入关键词过滤下拉选项，同时保留用户已有手动输入。
function Set-ChatComboItems {
    param(
        [System.Windows.Forms.ComboBox] $ComboBox,
        [object[]] $Rows,
        [string] $FilterText = ''
    )

    if (-not $ComboBox) {
        return
    }

    $currentText = $ComboBox.Text
    $selectionStart = $ComboBox.SelectionStart
    # 1. Items.Clear() 会让已展开的下拉自动收起，这里先记录状态，重建完成后按原状恢复。
    $wasDropped = $ComboBox.DroppedDown
    $matchedRows = @($Rows | Where-Object {
        [string]::IsNullOrWhiteSpace($FilterText) -or
        (Format-ChatOption $_).IndexOf($FilterText, [System.StringComparison]::CurrentCultureIgnoreCase) -ge 0
    })

    $ComboBox.BeginUpdate()
    try {
        $ComboBox.Items.Clear()
        foreach ($row in $matchedRows) {
            [void]$ComboBox.Items.Add((Format-ChatOption $row))
        }
    }
    finally {
        $ComboBox.EndUpdate()
    }
    $ComboBox.Text = $currentText
    $ComboBox.SelectionStart = [Math]::Min($selectionStart, $ComboBox.Text.Length)
    $ComboBox.SelectionLength = 0
    # 1. 只在下拉原本就是展开且仍有选项时恢复，避免空列表被强行展开。
    if ($wasDropped -and $ComboBox.Items.Count -gt 0) {
        $ComboBox.DroppedDown = $true
    }
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 00:25:00 从聊天列表文件刷新源聊天和目标群组下拉选项。
function Refresh-ChatComboOptions {
    $script:ChatComboRows = @(Get-ChatListRows)
    if ($sourceBox) {
        Set-ChatComboItems $sourceBox $script:ChatComboRows
    }
    if ($targetBox) {
        Set-ChatComboItems $targetBox $script:ChatComboRows
    }
    Update-ChatListButtonText $script:ChatComboRows.Count
}

# [参数] $ComboBox: 正在输入搜索词的下拉框；$Expand: 是否同步展开/收起下拉，仅用户输入场景传入。
# [返回] 无。
# 最近修改时间 2026-12-03 23:55:00 拆分“重建列表”与“展开下拉”：Enter 只重建不展开，避免与鼠标点击的 toggle 逻辑打架。
function Update-ChatComboSearch {
    param(
        [System.Windows.Forms.ComboBox] $ComboBox,
        [switch] $Expand
    )

    if ($script:ChatComboUpdating) {
        return
    }

    $script:ChatComboUpdating = $true
    try {
        $filterText = Get-ChatComboFilterText $ComboBox.Text
        Set-ChatComboItems $ComboBox $script:ChatComboRows $filterText
        # 1. 仅用户输入时直接展示过滤结果；无匹配项则收起，避免空白下拉框误导。
        # 2. 聚焦（Enter）不主动设置 DroppedDown：WinForms 会在同一次鼠标点击里再 toggle 一次，
        #    抢先展开会导致“第一次点开就收回”，展开与否交给控件自身的点击逻辑。
        if ($Expand) {
            $ComboBox.DroppedDown = ($ComboBox.Items.Count -gt 0)
        }
        if ($ComboBox.Focused) {
            $ComboBox.SelectionStart = $ComboBox.Text.Length
            $ComboBox.SelectionLength = 0
            [System.Windows.Forms.Cursor]::Current = [System.Windows.Forms.Cursors]::Default
        }
    }
    finally {
        $script:ChatComboUpdating = $false
    }
}

# [参数] $Text: 下拉框当前文本（下拉项、ID、@用户名、t.me 链接或聊天名称）。
# [返回] 可直接交给 tdl 的聊天标识（裸 ID 或 @用户名）；无法识别时原样返回。
# 最近修改时间 2026-12-04 01:20:00 补充名称→ID 兜底：tdl 把 --chat 当 domain 解析，中文名称会直接报错。
function Resolve-ChatInput {
    param([string] $Text)

    $value = $Text.Trim()
    if ([string]::IsNullOrWhiteSpace($value)) {
        return ''
    }

    # 1. 下拉选项格式「名称 | 类型 | ID [@username]」：优先取 ID 段。
    if ($value -match '^.+\s\|\s.+\s\|\s(?<id>-?\d+)(?:\s|$)') {
        return $Matches['id']
    }
    # 2. 纯数字 ID 原样返回：tdl 只认裸 ID，加 -100 前缀会解析失败。
    if ($value -match '^-?\d{5,}$') {
        return $value
    }
    # 3. @用户名 与 t.me 链接统一成 @username，tdl 才能按 domain 解析。
    if ($value -match '^(?:@|https?://(?:t|telegram)\.me/)(?<user>[A-Za-z][A-Za-z0-9_]{3,31})/?$') {
        return ('@' + $Matches['user'])
    }
    # 4. 中文名称不是合法 domain：按名称在聊天列表里找唯一 ID，找不到才原样返回交给调用处报错。
    $matchedId = Find-ChatIdByName $value
    if (-not [string]::IsNullOrWhiteSpace($matchedId)) {
        return $matchedId
    }
    return $value
}

# [参数] $Text: 用户粘贴进下拉框的文本（可能是 t.me 链接、@用户名、-100 前缀 ID 等）。
# [返回] 解析结果对象（Kind / Value / Note）；无法识别时返回 $null。
# 最近修改时间 2026-12-06 15:10:00 兼容粘贴的常见变形：无协议头 t.me/...、带查询参数 ?single、
#   末尾斜杠、# 片段、纯数字后面粘了 -/_/# 尾巴。原来只认完整 https://t.me/xxx，粘不全就当作普通文本。
function ConvertFrom-ChatLink {
    param([string] $Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }

    # 1. 多行粘贴只取第一行：下拉框是单行控件，整段粘进去只会显示成一条乱码。
    $lines = @($Text -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -eq 0) {
        return $null
    }
    $value = $lines[0].Trim().Trim('"', "'")
    $note = if ($lines.Count -gt 1) { "；粘贴了 $($lines.Count) 行，只解析第一行「$value」" } else { '' }

    # 2. tg:// 深链（tg://resolve?domain=xxx）的 ? 是语法本身，先于「剪查询串」处理，否则被截成 tg:。
    if ($value -match '(?i)^tg://(?:resolve|join)\?(?:domain|invite)=(?<user>[A-Za-z][A-Za-z0-9_]{3,31})') {
        return [pscustomobject]@{ Kind = 'username'; Value = ('@' + $Matches['user']); Note = $note }
    }
    # 3. 剪掉链接尾巴上的查询参数与锚点（?single、?start=xx、#xx），否则正则匹配不到。
    $value = ($value -replace '[?#].*$', '').TrimEnd('/')

    # 4. 裸域名 t.me/xxx、telegram.me/xxx 补上协议头：拦截层的自动链接识别经常把协议头吃掉。
    if ($value -match '(?i)^(?:t\.me|telegram\.me|telegram\.dog)/') {
        $value = 'https://' + $value
    }
    # 5. 私密频道内部链接 t.me/c/<内部ID>[/<消息ID>]：换回 tdl 认的裸 ID。
    if ($value -match '(?i)^(?:https?://)?(?:t|telegram)\.me/c/(?<internal>\d+)(?:/\d+)?$') {
        return [pscustomobject]@{ Kind = 'id'; Value = [string]$Matches['internal']; Note = $note }
    }
    # 6. 公开链接（可带消息 ID）与 @用户名 都归一到 @用户名。
    if ($value -match '(?i)^(?:https?://)?(?:t|telegram)\.me/(?<user>[A-Za-z][A-Za-z0-9_]{3,31})(?:/\d+)?$') {
        return [pscustomobject]@{ Kind = 'username'; Value = ('@' + $Matches['user']); Note = $note }
    }
    if ($value -match '^(?i)@(?<user>[A-Za-z][A-Za-z0-9_]{3,31})$') {
        return [pscustomobject]@{ Kind = 'username'; Value = ('@' + $Matches['user']); Note = $note }
    }
    # 7. 邀请链接 t.me/+hash、t.me/joinchat/hash：既没有用户名也没有数字 ID，本地无法定位。
    if ($value -match '(?i)^(?:https?://)?(?:t|telegram)\.me/(?:\+|joinchat/)(?<hash>[A-Za-z0-9_-]{4,})$') {
        return [pscustomobject]@{ Kind = 'invite'; Value = $value; Note = $note }
    }
    # 8. 数字 ID：-100 前缀的完整 ID 换成裸 ID（tdl 只认裸 ID，带前缀会解析失败）。
    #    结尾的 -/_/#/ 段是复制时被拼接的尾巴，一并剥掉。
    if ($value -match '^(?<neg>-?)(?<digits>\d{5,})(?:[-_/#].*)?$') {
        $id = [string]$Matches['digits']
        if ($Matches['neg'] -eq '-' -and $id.StartsWith('100') -and $id.Length -gt 10) {
            $id = $id.Substring(3)
        }
        return [pscustomobject]@{ Kind = 'id'; Value = $id; Note = $note }
    }
    return $null
}

# [参数] $Text: 用户输入的下拉框文本。
# [返回] 可用于查询 chat 的标识（@用户名 / 裸 ID / t.me 链接）；识别不了时返回空字符串。
# 最近修改时间 2026-12-06 15:25:00 新增：下拉框里的聊天项「名称 | 类型 | ID[,Topics]」先摘出 ID，
#   否则 ConvertFrom-ChatLink 会把整串当普通文本返回 null，导致「选了又提示列表里没有」。
# 最近修改时间 2026-12-06 16:20:00 修正：下拉项真实格式是「名称 | 类型 | ID @用户名」（Format-ChatOption
#   在有用户名时追加「 @xxx」），旧正则只允许 ID 后跟「,Topics」，带用户名的下拉项全部摘不出 ID，
#   于是「查频道」对已命中的下拉项仍然判成「无法在线解析」。
function Get-ChatQueryValue {
    param([string] $Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }
    $value = $Text.Trim()
    # 1. 下拉项：ID 之后可能紧跟「 @用户名」，也可能跟「,Topics」，两者都可选。
    if ($value -match '^.+\s\|\s.+\s\|\s(?<id>-?\d+)(?:\s+@[A-Za-z0-9_]+|,.*)?$') {
        return [string]$Matches['id']
    }
    $parsed = ConvertFrom-ChatLink $value
    if ($null -eq $parsed -or $parsed.Kind -eq 'invite') {
        return ''
    }
    return [string]$parsed.Value
}

# [参数] $Text: 粘贴进下拉框的链接/用户名/ID 文本。
# [返回] 可直接填回下拉框的文本与提示（Text / Matched / Note）；无法识别时返回 $null。
# 最近修改时间 2026-12-06 14:20:00 命中本地聊天列表时换成「名称 | 类型 | ID」，未命中则保留 tdl 可解析的 @用户名 / 裸 ID。
# 最近修改时间 2026-12-06 15:20:00 未命中时不再把链接换成 @用户名：像 t.me/huanshexiaoshuo 这种
#   列表里没有的频道，换掉链接后用户看到的是「链接没了」，误以为检索失败。URL 本身 tdl 就认，
#   直接保留原链接 + 明确提示「列表里没有，将在线解析」。
function Resolve-ChatLinkInput {
    param([string] $Text)

    $parsed = ConvertFrom-ChatLink $Text
    if ($null -eq $parsed) {
        return $null
    }
    $rows = @(Get-ChatListRows)
    # 1. 保留用户原始输入（去首尾空白、单行化）：未命中时要原样回填，而不是换成归一化后的标识。
    $original = (([string]$Text -split "`r?`n")[0]).Trim().Trim('"', "'")

    if ($parsed.Kind -eq 'invite') {
        return [pscustomobject]@{
            Text = [string]$parsed.Value
            Matched = $false
            Note = "邀请链接（t.me/+…）无法直接定位频道$($parsed.Note)。请在 Telegram 里复制该频道的数字 ID 或 @用户名后再粘贴。"
        }
    }

    if ($parsed.Kind -eq 'username') {
        $user = ([string]$parsed.Value).TrimStart('@')
        $row = @($rows | Where-Object { $_.Username -and $_.Username -ne '-' -and $_.Username -eq $user }) | Select-Object -First 1
        if ($row) {
            return [pscustomobject]@{
                Text = (Format-ChatOption $row)
                Matched = $true
                Note = ("已按链接匹配到「{0}」（ID {1}）{2}" -f $row.VisibleName, $row.Id, $parsed.Note)
            }
        }
        return [pscustomobject]@{
            Text = $original
            Matched = $false
            Note = ("本地聊天列表里没有 {0}，已保留链接交给 tdl 在线解析{1}。若提示找不到，请先在 Telegram 里加入该频道再点「刷新聊天」。" -f $parsed.Value, $parsed.Note)
        }
    }

    $id = [string]$parsed.Value
    $row = @($rows | Where-Object { $_.Id -eq $id -or $_.Id -eq ('-100' + $id) }) | Select-Object -First 1
    if ($row) {
        return [pscustomobject]@{
            Text = (Format-ChatOption $row)
            Matched = $true
            Note = ("已按链接匹配到「{0}」（ID {1}）{2}" -f $row.VisibleName, $row.Id, $parsed.Note)
        }
    }
    return [pscustomobject]@{
        Text = $id
        Matched = $false
        Note = ("本地聊天列表里没有 ID {0}，已直接填入交给 tdl 在线解析{1}。若提示找不到，请先在 Telegram 里加入该频道再点「刷新聊天」。" -f $id, $parsed.Note)
    }
}

# [参数] $Text: 下拉框当前文本。
# [返回] 用于过滤下拉项的关键词：链接/用户名换成 @用户名 或裸 ID，其余原样返回。
# 最近修改时间 2026-12-06 14:20:00 让粘贴/输入 t.me 链接也能筛出对应聊天，而不是筛成空列表。
# 最近修改时间 2026-12-06 15:10:00 链接粘贴不全（只打了 t.me/、t.me/c/5 这类半截）时保持原样，
#   否则会被截成空过滤词，下拉瞬间列出全部聊天，看起来像没反应。
function Get-ChatComboFilterText {
    param([string] $Text)

    $parsed = ConvertFrom-ChatLink $Text
    if ($null -eq $parsed -or $parsed.Kind -eq 'invite') {
        return $Text
    }
    $filter = [string]$parsed.Value
    if ([string]::IsNullOrWhiteSpace($filter)) {
        return $Text
    }
    return $filter
}

# [参数] $ComboBox: 需要处理粘贴的聊天下拉框。
# [返回] $true 表示已把粘贴内容替换成带 ID 的下拉项（调用方不必再刷新过滤）。
# 最近修改时间 2026-12-06 14:20:00 用「文本跳变」识别粘贴：覆盖 Ctrl+V、右键粘贴、拖入文本与整段替换；
#   逐字输入（前一次文本是本行前缀且只多出 1 个字符）与删除操作都不解析，避免输入过程中被改写成下拉项。
function Update-ChatComboFromPaste {
    param([System.Windows.Forms.ComboBox] $ComboBox)

    if (-not $ComboBox -or $script:ChatComboUpdating) {
        return $false
    }

    $key = [string]$ComboBox.Handle
    $current = [string]$ComboBox.Text
    $previous = ''
    if ($script:ChatComboLastText.ContainsKey($key)) {
        $previous = [string]$script:ChatComboLastText[$key]
    }
    $script:ChatComboLastText[$key] = $current

    # 1. 文本没变（例如刷新列表时控件被重新赋值）不重复解析，避免同一提示反复写进日志。
    if ($current -eq $previous) {
        return $false
    }
    $growth = $current.Length - $previous.Length
    if ($growth -lt 0) {
        return $false
    }
    $appended = $previous.Length -gt 0 -and $current.StartsWith($previous, [System.StringComparison]::Ordinal)
    if ($appended -and $growth -lt 4) {
        return $false
    }

    $resolved = Resolve-ChatLinkInput $current
    if ($null -eq $resolved) {
        return $false
    }
    if ($resolved.Note) {
        Add-Log $resolved.Note
    }
    if ([string]$resolved.Text -eq $current) {
        return $false
    }

    $script:ChatComboUpdating = $true
    try {
        $ComboBox.Text = [string]$resolved.Text
        $ComboBox.SelectionStart = $ComboBox.Text.Length
        $ComboBox.SelectionLength = 0
        $script:ChatComboLastText[$key] = $ComboBox.Text
    }
    finally {
        $script:ChatComboUpdating = $false
    }
    return $true
}

# [参数] $Name: 用户填写的聊天名称（可能是被 tdl 截断成「...」的长名称）。
# [返回] 唯一匹配的聊天 ID；未匹配或多条匹配时返回空字符串。
# 最近修改时间 2026-12-04 01:20:00 新增：名称导出必须先换成 ID，否则 tdl 报 validate domain 直接失败。
function Find-ChatIdByName {
    param([string] $Name)

    if ([string]::IsNullOrWhiteSpace($Name)) {
        return ''
    }
    $rows = @(Get-ChatListRows)
    if ($rows.Count -eq 0) {
        return ''
    }
    $target = $Name.Trim()
    $exact = @($rows | Where-Object { $_.VisibleName -eq $target })
    if ($exact.Count -eq 1) {
        return [string]$exact[0].Id
    }
    # 1. 长名称在列表里会被截断，允许前缀匹配，但必须唯一，避免导出到错误聊天。
    $prefix = @($rows | Where-Object { $_.VisibleName.StartsWith($target, [System.StringComparison]::CurrentCultureIgnoreCase) })
    if ($prefix.Count -eq 1) {
        return [string]$prefix[0].Id
    }
    return ''
}

# [参数] $Value: 已经过 Resolve-ChatInput 的聊天标识。
# [返回] true 表示 tdl 能解析（裸数字 ID、@用户名、裸 username、t.me 链接）。
# 最近修改时间 2026-12-04 01:20:00 导出前拦截中文名称，避免每段 tdl 都失败却提示"没有导出到任何消息"。
function Test-ChatIdentifier {
    param([string] $Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $false
    }
    $value = $Value.Trim()
    if ($value -match '^-?\d{5,}$') {
        return $true
    }
    if ($value -match '^@[A-Za-z][A-Za-z0-9_]{3,31}$') {
        return $true
    }
    if ($value -match '^[A-Za-z][A-Za-z0-9_]{3,31}$') {
        return $true
    }
    if ($value -match '^https?://(?:t|telegram)\.me/[A-Za-z][A-Za-z0-9_]{3,31}/?$') {
        return $true
    }
    return $false
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 00:05:00 按表格控件初始化聊天列表列。
function Initialize-ChatListColumns {
    $script:ChatListView.Columns.Clear()
    [void]$script:ChatListView.Columns.Add('ID', 110)
    [void]$script:ChatListView.Columns.Add('类型', 80)
    [void]$script:ChatListView.Columns.Add('名称', 240)
    [void]$script:ChatListView.Columns.Add('用户名', 180)
    [void]$script:ChatListView.Columns.Add('主题', 360)
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 00:10:00 将聊天列表窗口改为表格显示，并支持双击复制聊天 ID。
function Show-ChatListWindow {
    if ($script:ChatListForm -and -not $script:ChatListForm.IsDisposed) {
        Refresh-ChatListWindow
        $script:ChatListForm.Activate()
        return
    }

    $script:ChatListForm = New-Object System.Windows.Forms.Form
    $script:ChatListForm.Text = '聊天列表'
    $script:ChatListForm.StartPosition = 'CenterParent'
    $script:ChatListForm.Size = New-Object System.Drawing.Size(860, 560)
    $script:ChatListForm.MinimumSize = New-Object System.Drawing.Size(720, 420)
    $script:ChatListForm.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $panel = New-Object System.Windows.Forms.Panel
    $panel.Dock = 'Top'
    $panel.Height = 72
    $script:ChatListForm.Controls.Add($panel)

    $refreshButton = New-Object System.Windows.Forms.Button
    $refreshButton.Text = '刷新聊天列表'
    $refreshButton.SetBounds(12, 12, 110, 30)
    $refreshButton.Add_Click({ Start-ChatListRefresh })
    $panel.Controls.Add($refreshButton)

    $reloadButton = New-Object System.Windows.Forms.Button
    $reloadButton.Text = '重新读取文件'
    $reloadButton.SetBounds(132, 12, 110, 30)
    $reloadButton.Add_Click({ Refresh-ChatListWindow })
    $panel.Controls.Add($reloadButton)

    $openFolderButton = New-Object System.Windows.Forms.Button
    $openFolderButton.Text = '打开文件位置'
    $openFolderButton.SetBounds(252, 12, 110, 30)
    $openFolderButton.Add_Click({ Invoke-Item -LiteralPath $Script:DataDir })
    $panel.Controls.Add($openFolderButton)

    $copyIdButton = New-Object System.Windows.Forms.Button
    $copyIdButton.Text = '复制选中 ID'
    $copyIdButton.SetBounds(372, 12, 100, 30)
    $copyIdButton.Add_Click({ Copy-SelectedChatId })
    $panel.Controls.Add($copyIdButton)

    $closeButton = New-Object System.Windows.Forms.Button
    $closeButton.Text = '关闭'
    $closeButton.SetBounds(482, 12, 80, 30)
    $closeButton.Add_Click({ $script:ChatListForm.Close() })
    $panel.Controls.Add($closeButton)

    $script:ChatListPathLabel = New-Object System.Windows.Forms.Label
    $script:ChatListPathLabel.AutoEllipsis = $true
    $script:ChatListPathLabel.SetBounds(12, 48, 810, 20)
    $panel.Controls.Add($script:ChatListPathLabel)

    $script:ChatListView = New-Object System.Windows.Forms.ListView
    $script:ChatListView.Dock = 'Fill'
    $script:ChatListView.View = 'Details'
    $script:ChatListView.FullRowSelect = $true
    $script:ChatListView.GridLines = $true
    $script:ChatListView.HideSelection = $false
    $script:ChatListView.MultiSelect = $false
    $script:ChatListView.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $script:ChatListView.Add_DoubleClick({ Copy-SelectedChatId })
    Initialize-ChatListColumns
    $script:ChatListForm.Controls.Add($script:ChatListView)

    $script:ChatListForm.Add_FormClosed({
        $script:ChatListForm = $null
        $script:ChatListView = $null
        $script:ChatListPathLabel = $null
    })

    Refresh-ChatListWindow
    [void]$script:ChatListForm.Show($form)
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 00:05:00 按 UTF-8 重新读取聊天列表文件并填充表格。
function Refresh-ChatListWindow {
    if (-not $script:ChatListView) {
        return
    }

    $path = Get-ChatListPath
    $script:ChatListPathLabel.Text = "文件位置：$path"
    $script:ChatListView.Items.Clear()
    if (Test-Path -LiteralPath $path) {
        $rows = @(Get-ChatListRows)
        foreach ($row in $rows) {
            $item = New-Object System.Windows.Forms.ListViewItem($row.Id)
            [void]$item.SubItems.Add($row.Type)
            [void]$item.SubItems.Add($row.VisibleName)
            [void]$item.SubItems.Add($row.Username)
            [void]$item.SubItems.Add($row.Topics)
            [void]$script:ChatListView.Items.Add($item)
        }
        $script:ChatListPathLabel.Text = "文件位置：$path    共 $($rows.Count) 个聊天"
    }
    else {
        $script:ChatListPathLabel.Text = "还没有聊天列表文件。请点击【刷新聊天列表】，或在主窗口点击【刷新聊天】。"
    }
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 00:05:00 支持从表格中复制选中的聊天 ID，方便填写源或目标。
function Copy-SelectedChatId {
    if (-not $script:ChatListView -or $script:ChatListView.SelectedItems.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('请先在聊天列表中选中一行。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    $id = $script:ChatListView.SelectedItems[0].Text
    [System.Windows.Forms.Clipboard]::SetText($id)
    Add-Log "已复制聊天 ID：$id"
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 01:35:00 点击刷新后立即写日志，让用户知道操作已响应。
function Start-ChatListRefresh {
    if ($script:CurrentJob) {
        [System.Windows.Forms.MessageBox]::Show('已有任务正在执行，请等待完成后再刷新聊天列表。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    # 1. 先写入用户可见反馈，再进入网络检测和 tdl 调用，避免点击后看起来没有响应。
    Add-Log '开始刷新聊天列表，正在检查网络并连接 Telegram。'
    $output = Get-ChatListPath
    Start-GuiJob '刷新聊天列表' $tdlJobScript @($Script:Tdl, $Script:Storage, $Script:Namespace, (Get-ProxyArguments), @('chat', 'ls'), $output, (Get-ActiveTdlPidPath))
}

# [参数] $Json: 后台任务回传的频道信息（id / title / username）。
# [返回] 无。
# 最近修改时间 2026-12-06 15:40:00 新增：把在线解析到的频道追加进 chats.txt，格式与 tdl chat ls 一致
#   （「ID + 两空格 + 类型 + 两空格 + 名称 + 两空格 + 用户名 + 两空格 + Topics」），
#   否则 ConvertFrom-ChatListLine 按两空格以上切列会解析失败。
function Save-ResolvedChatRow {
    param([string] $Json)

    $row = $null
    try { $row = $Json | ConvertFrom-Json } catch { $row = $null }
    if ($null -eq $row -or [string]::IsNullOrWhiteSpace([string]$row.id)) {
        Add-Log '在线解析结果无法识别，已忽略。'
        return
    }

    $path = Get-ChatListPath
    $id = ([string]$row.id).Trim()
    $title = if ([string]::IsNullOrWhiteSpace([string]$row.title)) { '-' } else { ([string]$row.title).Trim() }
    $username = if ([string]::IsNullOrWhiteSpace([string]$row.username)) { '-' } else { ([string]$row.username).Trim() }
    $type = if ([string]::IsNullOrWhiteSpace([string]$row.type)) { 'channel' } else { ([string]$row.type).Trim() }

    $lines = @()
    if (Test-Path -LiteralPath $path) {
        $lines = @(Get-Content -LiteralPath $path -Encoding UTF8)
    }
    # 1. 已存在同 ID 时只提示不重复写，避免 chats.txt 长出一堆重复行。
    $exists = @($lines | Where-Object { $_ -match "^\s*$([regex]::Escape($id))\s" })
    if ($exists.Count -eq 0) {
        if ($lines.Count -eq 0) {
            $lines = @('ID         Type     VisibleName          Username             Topics')
        }
        $lines += ("{0}  {1}  {2}  {3}  -" -f $id, $type, $title, $username)
        Set-Content -LiteralPath $path -Value $lines -Encoding UTF8
    }

    # 2. 写完立刻刷新下拉与按钮计数，用户不用再点一次「刷新聊天」。
    Refresh-ChatComboOptions
    if ($script:ChatListView) { Refresh-ChatListWindow }

    # 3. 把用户输入的下拉框回填成带 ID 的选项：否则提示「查询成功」了，框里还是链接，
    #    用户会以为没生效，再粘一次又被判定「本地列表里没有」。
    $queried = [string]$row.value
    if (-not [string]::IsNullOrWhiteSpace($queried)) {
        $option = ('{0} | {1} | {2}{3}' -f $title, $type, $id, $(if ($username -ne '-') { " @$username" } else { '' }))
        foreach ($box in @($sourceBox, $targetBox)) {
            if ($box -and [string]$box.Text.Trim() -eq $queried.Trim()) {
                $script:ChatComboLastText[[string]$box.Handle] = $option
                $box.Text = $option
                $box.SelectionStart = $box.Text.Length
                $box.SelectionLength = 0
            }
        }
    }
    $suffix = if ($username -ne '-') { " @$username" } else { '' }
    Add-Log ("已在线解析并加入聊天列表：{0}（ID {1}）{2}。现在可直接在下拉框选择或继续用链接检索。" -f $title, $id, $suffix)
}

# [参数] $Box: 刚失焦的聊天下拉框。
# [返回] 无。
# 最近修改时间 2026-12-06 15:30:00 新增：离开下拉框时若文本是链接 / @用户名 / ID 但本地列表里没有，
#   自动发起一次在线解析（tgm contacts.resolveUsername）。否则用户必须知道「要按回车」才会触发查询，
#   否则只会看到「本地聊天列表里没有」这句提示，误以为功能不支持。
function Invoke-ChatComboAutoResolve {
    param([System.Windows.Forms.ComboBox] $Box)

    if (-not $Box -or $script:CurrentJob -or $script:ChatComboUpdating) {
        return
    }
    $text = [string]$Box.Text
    # 1. 下拉项（带 ID）和空白都跳过；只有真正的外部标识才值得花一次在线查询。
    if ([string]::IsNullOrWhiteSpace($text) -or $text -match '^.+\s\|\s.+\s\|\s-?\d+') {
        return
    }
    $value = Get-ChatQueryValue $text
    if ([string]::IsNullOrWhiteSpace($value)) {
        return
    }
    $needle = $value.TrimStart('@')
    $rows = @(Get-ChatListRows)
    $hit = @($rows | Where-Object { ($_.Username -and $_.Username -ne '-' -and $_.Username -eq $needle) -or $_.Id -eq $value -or $_.Id -eq ('-100' + $value) })
    if ($hit.Count -gt 0) {
        return
    }
    Start-ChannelResolve $text $Box
}

# [参数] $InputText: 用户填写的链接 / @用户名 / 数字 ID；$TargetBox: 解析成功后要回填的下拉框。
# [返回] 无。
# 最近修改时间 2026-12-06 15:40:00 新增「查频道」入口：tdl 返回空列表或 tdl 不可用时，用 tgm 在线解析拿 ID 后补进 chats.txt。
function Start-ChannelResolve {
    param(
        [string] $InputText,
        [System.Windows.Forms.ComboBox] $TargetBox
    )

    if ($script:CurrentJob) {
        [System.Windows.Forms.MessageBox]::Show('已有任务正在执行，请等待完成后再查询频道。', '提示', 'OK', 'Information') | Out-Null
        return
    }
    if ([string]::IsNullOrWhiteSpace($InputText)) {
        return
    }

    # 1. 下拉项已经带 ID（说明本地已命中）就不必再花一次在线查询。
    $preValue = Get-ChatQueryValue $InputText
    if ($InputText -match '^.+\s\|\s.+\s\|\s-?\d+') {
        Add-Log ("该聊天已在本地列表里，无需在线查询：{0}" -f $InputText.Trim())
        return
    }
    # 2. 既不是链接、也不是 @用户名 / 数字 ID 的普通文字，tdl 与 tgm 都无法解析，直接给出下一步。
    if ([string]::IsNullOrWhiteSpace($preValue)) {
        Add-Log ("「{0}」不是链接、@用户名 或 数字 ID，无法在线解析。请粘贴 t.me 链接，或先在 Telegram 里复制该频道的 @用户名。" -f $InputText.Trim())
        return
    }

    $value = $preValue
    if ((Test-Path -LiteralPath $script:TgmExe) -eq $false) {
        Add-Log "未找到频道管理工具：$($script:TgmExe)；请先执行 cd tools\tgm && go build -o tgm.exe ."
        return
    }

    Add-Log ("开始在线查询频道：{0}（只做解析校验，不会修改任何频道设置）" -f $value)
    Start-GuiJob '查频道（在线解析）' (New-ResolveChannelJobScript) @(
        $script:TgmExe, $script:Storage, $script:Namespace, $value, (Get-ProxyArguments), (Get-ActiveTdlPidPath)
    ) | Out-Null
}

# [参数] 无。
# [返回] 查询频道后台任务脚本块（配合 Start-GuiJob 使用，脚本块内不能引用外部变量）。
# 最近修改时间 2026-12-06 15:35:00 新增：tdl chat ls 是分页的（账号有 900+ 对话，本地只存下 608 条），
#   不在前几页的频道永远进不了 chats.txt。这里复用 tgm 的 contacts.resolveUsername 直接在线解析，
#   命中后把该频道补进 chats.txt，链接检索与下拉框立刻可用。
function New-ResolveChannelJobScript {
    return {
        param($TgmExe, $Storage, $Namespace, $ChannelInput, $ProxyArguments, $ActivePidPath)

        # [参数] $Arguments: 原生命令行参数数组；输出可传给 ProcessStartInfo.Arguments 的字符串。
        function Join-NativeArguments {
            param([string[]] $Arguments)

            return ($Arguments | ForEach-Object {
                $argument = [string]$_
                if ($argument -notmatch '[\s"]' -and $argument.Length -gt 0) {
                    $argument
                }
                else {
                    $builder = New-Object System.Text.StringBuilder
                    [void]$builder.Append('"')
                    $slashCount = 0
                    foreach ($char in $argument.ToCharArray()) {
                        if ($char -eq '\') {
                            $slashCount++
                            continue
                        }
                        if ($char -eq '"') {
                            [void]$builder.Append('\', ($slashCount * 2 + 1))
                            [void]$builder.Append('"')
                            $slashCount = 0
                            continue
                        }
                        if ($slashCount -gt 0) {
                            [void]$builder.Append('\', $slashCount)
                            $slashCount = 0
                        }
                        [void]$builder.Append($char)
                    }
                    if ($slashCount -gt 0) {
                        [void]$builder.Append('\', ($slashCount * 2))
                    }
                    [void]$builder.Append('"')
                    $builder.ToString()
                }
            }) -join ' '
        }

        if (-not (Test-Path -LiteralPath $TgmExe)) {
            throw "未找到频道管理工具：$TgmExe；请先执行 cd tools\tgm && go build -o tgm.exe ."
        }

        $arguments = @('channel', 'resolve')
        $arguments += @('--channels', $ChannelInput)
        # 1. resolve 是只读子命令（channels.getChannels + contacts.resolveUsername），不写任何频道设置。
        $arguments += @('--json', '--ns', $Namespace)
        if ($Storage -match 'path=(?<p>[^,]+)') {
            $arguments += @('--session', (Join-Path $Matches['p'] $Namespace))
        }
        if ($ProxyArguments -and $ProxyArguments.Count -ge 2) {
            $arguments += @('--proxy', [string]$ProxyArguments[1])
        }

        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $TgmExe
        $startInfo.Arguments = Join-NativeArguments $arguments
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true
        $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

        Write-Output ("执行命令：tgm {0}" -f (($arguments | Where-Object { $_ -notmatch '^--session$|^--proxy$' }) -join ' '))
        $process = [System.Diagnostics.Process]::Start($startInfo)
        if ($ActivePidPath) {
            try { Set-Content -LiteralPath $ActivePidPath -Value $process.Id -Encoding UTF8 } catch { }
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        # 1. 进程退出后再把 stderr 打出来，避免几十行日志把关键结果顶掉。
        foreach ($line in @($stdout -split "`r?`n" | Where-Object { $_.Trim() })) { Write-Output $line }
        foreach ($line in @($stderr -split "`r?`n" | Where-Object { $_.Trim() })) { Write-Output $line }

        # 2. --json 模式下 tgm 把结果写成「带缩进的多行 JSON」整段打到 stdout，
        #    逐行探测「以 { 开头、以 } 结尾」永远匹配不到（缩进版每行不是完整对象）。
        #    这里先从整段 stdout 里截出最外层的 { … }，再 Parse；截不到才退回逐行探测。
        $result = $null
        $start = $stdout.IndexOf('{')
        $end = $stdout.LastIndexOf('}')
        if ($start -ge 0 -and $end -gt $start) {
            try { $result = $stdout.Substring($start, $end - $start + 1) | ConvertFrom-Json } catch { $result = $null }
        }
        if ($null -eq $result) {
            foreach ($line in @($stdout -split "`r?`n")) {
                $text = $line.Trim()
                if ($text.StartsWith('{') -and $text.EndsWith('}')) {
                    try { $result = $text | ConvertFrom-Json } catch { $result = $null }
                    if ($result) { break }
                }
            }
        }
        if ($null -eq $result) {
            throw "查询没有返回可解析的结果（退出码 $($process.ExitCode)）。请确认账号已加入该频道，或改用 @用户名 / 数字 ID 再试。"
        }
        if (-not $result.channels -or $result.channels.Count -eq 0) {
            throw "查询没有返回频道信息（退出码 $($process.ExitCode)）。"
        }
        $item = @($result.channels)[0]
        if ($item.error) {
            throw ("查询失败：{0}" -f $item.error)
        }
        if (-not $item.channel_id) {
            throw '查询结果里没有频道 ID，无法写入聊天列表。'
        }

        # 3. 只回传 JSON：落盘由 UI 线程做，避免后台任务与界面同时写 chats.txt。
        #    多带一个 value（用户实际查询的标识），UI 侧用它把下拉框回填成「名称 | 类型 | ID」。
        $line = [pscustomobject]@{
            id = [string]$item.channel_id
            title = if ($item.title) { [string]$item.title } else { '-' }
            username = if ($item.username) { [string]$item.username } else { '-' }
            type = if ($item.type) { [string]$item.type } else { 'channel' }
            value = [string]$ChannelInput
        } | ConvertTo-Json -Compress
        Write-Output ("__RESOLVED__" + $line)
    }
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-24 22:25:00 改为在 GUI 弹窗中显示登录二维码图片。
function Start-LoginWindow {
    if ($script:LoginProcess -and -not $script:LoginProcess.HasExited) {
        [System.Windows.Forms.MessageBox]::Show('扫码登录正在进行，请先完成或关闭当前登录。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    if (Test-LoginSession) {
        $message = '已检测到本地登录记录，通常可以直接刷新聊天或导出消息，不需要重新扫码。若当前登录失效、想换号，或需要重新授权，请确认清除本地登录记录并重新扫码。'
        $result = [System.Windows.Forms.MessageBox]::Show($message, '重新扫码登录', 'YesNo', 'Warning')
        if ($result -ne [System.Windows.Forms.DialogResult]::Yes) {
            Add-Log '已保留当前登录记录，可直接继续使用。'
            return
        }
        Clear-LoginSession
    }

    # 1. 增强版 tdl 会把二维码写到 PNG 文件，GUI 轮询该图片并弹窗展示。
    $script:LoginQrPath = Join-Path $Script:DataDir 'login-qr.png'
    Remove-Item -LiteralPath $script:LoginQrPath -ErrorAction SilentlyContinue

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $Script:Tdl
    $startInfo.WorkingDirectory = $Script:Root
    $arguments = @('--storage', $Script:Storage, '--ns', $Script:Namespace) + (Get-ProxyArguments) + @('login', '-T', 'qr')
    $startInfo.Arguments = Join-ProcessArguments $arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.EnvironmentVariables['TDL_QR_IMAGE_PATH'] = $script:LoginQrPath

    $script:LoginProcess = [System.Diagnostics.Process]::Start($startInfo)
    $script:LoginQrShown = $false
    $script:LoginStartedAt = Get-Date
    $loginTimer.Start()
    Add-Log '已启动扫码登录，正在等待二维码生成。'
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-24 23:00:00 修复关闭二维码窗口时局部变量为空，并支持登录完成自动关闭。
function Show-LoginQrDialog {
    if (-not (Test-Path -LiteralPath $script:LoginQrPath)) {
        return
    }

    # 1. 复制图片到内存，避免文件被 tdl 刷新时占用。
    $stream = [System.IO.File]::Open($script:LoginQrPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $image = [System.Drawing.Image]::FromStream($stream)
        $bitmap = New-Object System.Drawing.Bitmap($image)
    }
    finally {
        if ($image) {
            $image.Dispose()
        }
        $stream.Dispose()
    }

    $script:LoginQrForm = New-Object System.Windows.Forms.Form
    $script:LoginQrForm.Text = '扫码登录 Telegram'
    $script:LoginQrForm.StartPosition = 'CenterParent'
    $script:LoginQrForm.Size = New-Object System.Drawing.Size(360, 430)
    $script:LoginQrForm.FormBorderStyle = 'FixedDialog'
    $script:LoginQrForm.MaximizeBox = $false
    $script:LoginQrForm.MinimizeBox = $false
    $script:LoginQrForm.TopMost = $true
    $script:LoginQrForm.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $label = New-Object System.Windows.Forms.Label
    $label.Text = '请用 Telegram 手机端扫描二维码'
    $label.TextAlign = 'MiddleCenter'
    $label.SetBounds(20, 16, 300, 28)
    $script:LoginQrForm.Controls.Add($label)

    $script:LoginQrPicture = New-Object System.Windows.Forms.PictureBox
    $script:LoginQrPicture.Image = $bitmap
    $script:LoginQrPicture.SizeMode = 'Zoom'
    $script:LoginQrPicture.SetBounds(42, 56, 256, 256)
    $script:LoginQrForm.Controls.Add($script:LoginQrPicture)

    $hint = New-Object System.Windows.Forms.Label
    $hint.Text = '扫码确认后，本窗口可以关闭。'
    $hint.TextAlign = 'MiddleCenter'
    $hint.SetBounds(20, 324, 300, 24)
    $script:LoginQrForm.Controls.Add($hint)

    $closeButton = New-Object System.Windows.Forms.Button
    $closeButton.Text = '关闭'
    $closeButton.SetBounds(120, 356, 100, 30)
    $closeButton.Add_Click({ Close-LoginQrDialog })
    $script:LoginQrForm.Controls.Add($closeButton)

    $script:LoginQrForm.Add_FormClosed({ Close-LoginQrDialogResources })

    Add-Log '二维码已生成，请在弹出的二维码窗口中扫码。'
    [void]$script:LoginQrForm.Show($form)
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-24 23:00:00 关闭二维码窗口并避免重复触发资源释放。
function Close-LoginQrDialog {
    if ($script:LoginQrForm -and -not $script:LoginQrForm.IsDisposed) {
        $script:LoginQrForm.Close()
    }
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-24 23:00:00 统一释放二维码图片资源，避免 FormClosed 闭包空引用。
function Close-LoginQrDialogResources {
    if ($script:LoginQrPicture) {
        if ($script:LoginQrPicture.Image) {
            $script:LoginQrPicture.Image.Dispose()
            $script:LoginQrPicture.Image = $null
        }
        $script:LoginQrPicture = $null
    }
    $script:LoginQrForm = $null
}

# [参数] $Title: 确认框标题；$Message: 确认框内容。
# [返回] 用户确认返回 true，否则 false。
# 最近修改时间 2026-05-24 20:20:00 新增正式发送前确认。
function Confirm-Action {
    param(
        [string] $Title,
        [string] $Message
    )

    $result = [System.Windows.Forms.MessageBox]::Show($Message, $Title, 'YesNo', 'Warning')
    return $result -eq [System.Windows.Forms.DialogResult]::Yes
}

# [参数] 无。
# [返回] 当前导出的 JSON 路径。
# 最近修改时间 2026-05-24 20:20:00 新增导出路径兜底读取。
function Get-ExportPath {
    $path = $exportPathBox.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($path)) {
        $path = Get-DefaultExportPath
        $exportPathBox.Text = $path
    }
    return $path
}

# [参数] 无。
# [返回] 导出记录文件完整路径。
# 最近修改时间 2026-05-25 01:10:00 新增导出记录持久化入口，方便转发前选择导出内容。
function Get-ExportRecordsPath {
    return (Join-Path $Script:DataDir 'export-records.json')
}

# [参数] $Path: 导出的 JSON 文件路径。
# [返回] JSON 中的消息数量，读取失败时返回 0。
# 最近修改时间 2026-05-25 01:10:00 统计导出结果条数，用于导出记录窗口展示。
function Get-ExportMessageCount {
    param([string] $Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return 0
    }

    try {
        $payload = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $payload.messages) {
            return 0
        }
        return @($payload.messages).Count
    }
    catch {
        return 0
    }
}

# [参数] $Path: 导出 JSON 路径。
# [返回] 根据文件名和 JSON 内容推断出的导出记录对象。
# 最近修改时间 2026-05-25 01:20:00 自动纳入已有导出 JSON，避免旧导出文件无法在转发内容中选择。
function New-ExportRecordFromFile {
    param([string] $Path)

    $file = Get-Item -LiteralPath $Path
    $sourceType = '已有导出文件'
    $sourceName = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
    $sourceId = ''
    try {
        $payload = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($payload.id) {
            $sourceId = [string]$payload.id
        }
        if ($file.Name -ieq 'saved-messages.json') {
            $sourceType = '收藏夹'
            $sourceName = '收藏夹 Saved Messages'
            $sourceId = 'Saved Messages'
        }
    }
    catch {
        return $null
    }

    [pscustomobject]@{
        CreatedAt = $file.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
        SourceType = $sourceType
        SourceName = $sourceName
        SourceId = $sourceId
        ExportMode = '已有 JSON'
        MessageCount = Get-ExportMessageCount $file.FullName
        Path = $file.FullName
    }
}

# [参数] 无。
# [返回] data 目录下尚未写入记录的导出 JSON 记录。
# 最近修改时间 2026-05-25 01:20:00 扫描已有导出文件，让转发内容下拉框可立即选择历史导出。
function Get-ExistingExportFileRecords {
    $recordPaths = @{}
    foreach ($record in @(Get-ExportRecords)) {
        if ($record.Path) {
            $recordPaths[[System.IO.Path]::GetFullPath($record.Path)] = $true
        }
    }

    $files = @(Get-ChildItem -LiteralPath $Script:DataDir -Filter '*.json' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notin @('forward-history.json', 'export-records.json') })
    $records = @()
    foreach ($file in $files) {
        $fullName = [System.IO.Path]::GetFullPath($file.FullName)
        if ($recordPaths.ContainsKey($fullName)) {
            continue
        }
        $record = New-ExportRecordFromFile $file.FullName
        if ($record -and $record.MessageCount -gt 0) {
            $records += $record
        }
    }
    return @($records | Sort-Object CreatedAt -Descending)
}

# [参数] 无。
# [返回] 已保存的导出记录数组。
# 最近修改时间 2026-05-25 02:55:00 扁平化读取导出记录，避免数组对象混入下拉框。
function Get-ExportRecords {
    $path = Get-ExportRecordsPath
    if (-not (Test-Path -LiteralPath $path)) {
        return @()
    }

    $json = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($json)) {
        return @()
    }

    $parsed = $json | ConvertFrom-Json
    $records = @()
    foreach ($entry in @($parsed)) {
        if ($entry -is [array]) {
            foreach ($inner in $entry) {
                if ($inner.Path) {
                    $records += $inner
                }
            }
        }
        elseif ($entry.Path) {
            $records += $entry
        }
    }
    return $records
}

# [参数] $Record: 导出记录对象。
# [返回] 转发内容下拉框显示文本。
# 最近修改时间 2026-05-25 01:10:00 统一导出记录显示格式，让用户看清来源和条数。
function Format-ExportRecordOption {
    param($Record)

    $source = if ([string]::IsNullOrWhiteSpace($Record.SourceName)) { $Record.SourceType } else { $Record.SourceName }
    $countText = if ($Record.MessageCount -gt 0) { "$($Record.MessageCount) 条" } else { '未知条数' }
    return ("{0} | {1} | {2} | {3}" -f $Record.CreatedAt, $source, $Record.ExportMode, $countText)
}

# [参数] $Path: 导出 JSON 路径；$SourceType: 来源类型；$SourceName: 来源名称；$SourceId: 来源 ID；$ExportMode: 导出模式。
# [返回] 无。
# 最近修改时间 2026-05-25 01:10:00 在导出成功后记录导出内容，便于后续选择转发。
function Add-ExportRecord {
    param(
        [string] $Path,
        [string] $SourceType,
        [string] $SourceName,
        [string] $SourceId,
        [string] $ExportMode
    )

    $records = @(Get-ExportRecords)
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $record = [pscustomobject]@{
        CreatedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        SourceType = $SourceType
        SourceName = $SourceName
        SourceId = $SourceId
        ExportMode = $ExportMode
        MessageCount = Get-ExportMessageCount $fullPath
        Path = $fullPath
    }

    # 1. 同一路径只保留最新一条，避免用户重复导出后列表里出现大量过期记录。
    $records = @($records | Where-Object { $_.Path -ne $record.Path })
    $records = @(@($record) + @($records)) | Select-Object -First 100
    $records | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Get-ExportRecordsPath) -Encoding UTF8
    Refresh-ExportRecordOptions
}

# [参数] $Path: 需要从导出记录中移除的 JSON 路径。
# [返回] 无。
# 最近修改时间 2026-05-25 01:45:00 清空当前导出内容时同步移除对应导出记录。
function Remove-ExportRecordByPath {
    param([string] $Path)

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $records = @(Get-ExportRecords | Where-Object { $_.Path -ne $fullPath })
    if ($records.Count -gt 0) {
        $records | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Get-ExportRecordsPath) -Encoding UTF8
    }
    else {
        Remove-Item -LiteralPath (Get-ExportRecordsPath) -Force -ErrorAction SilentlyContinue
    }
}

# [参数] $Path: 需要删除的导出 JSON 路径。
# [返回] 路径允许删除时返回 true，否则 false。
# 最近修改时间 2026-05-25 01:45:00 限制清空导出只能删除 data 目录中的普通 JSON，保护历史和配置文件。
function Test-ExportJsonCanDelete {
    param([string] $Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    $dataRoot = [System.IO.Path]::GetFullPath($Script:DataDir)
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $fullPath.StartsWith($dataRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    if ([System.IO.Path]::GetExtension($fullPath) -ne '.json') {
        return $false
    }
    $name = [System.IO.Path]::GetFileName($fullPath)
    return $name -notin @('forward-history.json', 'export-records.json')
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 01:45:00 清空当前导出内容，便于重新导出同一来源。
function Clear-CurrentExportContent {
    $record = Get-SelectedExportRecord
    $path = if ($record -and $record.Path) { $record.Path } else { $exportPathBox.Text.Trim() }
    if ([string]::IsNullOrWhiteSpace($path)) {
        [System.Windows.Forms.MessageBox]::Show('当前没有可清空的导出内容。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    if (-not (Test-ExportJsonCanDelete $path)) {
        [System.Windows.Forms.MessageBox]::Show('只能清空 app\data 目录中的普通导出 JSON，不会删除转发历史或导出记录配置。', '提示', 'OK', 'Warning') | Out-Null
        return
    }

    $message = "确定清空当前导出内容吗？`r`n`r`n将删除：$path`r`n并从导出记录中移除。"
    $result = [System.Windows.Forms.MessageBox]::Show($message, '确认清空导出', 'YesNo', 'Warning')
    if ($result -ne [System.Windows.Forms.DialogResult]::Yes) {
        return
    }

    # 1. 删除当前导出 JSON 并移除记录，下次点击导出会重新生成文件。
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    Remove-ExportRecordByPath $path
    $exportPathBox.Text = Get-DefaultExportPath
    Refresh-ExportRecordOptions
    Add-Log "已清空导出内容：$path"
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 02:05:00 将清空转发历史改为独立按钮操作，避免发送时误清空。
function Clear-CurrentForwardHistory {
    $export = Get-ExportPath
    $target = Resolve-ChatInput $targetBox.Text
    if ([string]::IsNullOrWhiteSpace($target)) {
        [System.Windows.Forms.MessageBox]::Show('请先选择或填写目标群组/频道。', '提示', 'OK', 'Information') | Out-Null
        return
    }
    if (-not (Test-Path -LiteralPath $export)) {
        [System.Windows.Forms.MessageBox]::Show('请先选择有效的导出 JSON。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    $payload = Get-Content -LiteralPath $export -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $payload.id) {
        [System.Windows.Forms.MessageBox]::Show('导出的 JSON 缺少来源 ID，无法定位转发历史。', '提示', 'OK', 'Warning') | Out-Null
        return
    }

    $historyPath = Join-Path $Script:DataDir 'forward-history.json'
    $historyKey = "{0}|{1}" -f $payload.id, $target
    $message = "确定清空当前导出内容到当前目标的转发历史吗？`r`n`r`n来源：$($payload.id)`r`n目标：$target"
    $result = [System.Windows.Forms.MessageBox]::Show($message, '确认清空历史', 'YesNo', 'Warning')
    if ($result -ne [System.Windows.Forms.DialogResult]::Yes) {
        return
    }

    # 1. 只删除当前来源到当前目标这一组历史，不影响其他来源或其他目标的去重记录。
    $history = [ordered]@{}
    if (Test-Path -LiteralPath $historyPath) {
        $historyJson = Get-Content -LiteralPath $historyPath -Raw -Encoding UTF8
        if (-not [string]::IsNullOrWhiteSpace($historyJson)) {
            $savedHistory = $historyJson | ConvertFrom-Json
            foreach ($entry in $savedHistory.PSObject.Properties) {
                $history[$entry.Name] = @($entry.Value)
            }
        }
    }

    [void]$history.Remove($historyKey)
    if ($history.Count -gt 0) {
        $history | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $historyPath -Encoding UTF8
    }
    else {
        Remove-Item -LiteralPath $historyPath -Force -ErrorAction SilentlyContinue
    }
    Add-Log "已清空当前来源到当前目标的转发历史：$historyKey"
}

# [参数] 无。
# [返回] 当前选择的转发内容消息总数；无法读取时返回 0。
# 最近修改时间 2026-05-25 01:20:00 用所选转发内容总条数替代手动填写本次条数。
function Get-SelectedExportTotalCount {
    $export = Get-ExportPath
    if ([string]::IsNullOrWhiteSpace($export) -or -not (Test-Path -LiteralPath $export)) {
        return 0
    }

    return Get-ExportMessageCount $export
}

# [参数] 无。
# [返回] 当前选择的转发内容消息总数；不可用时返回 0 并提示。
# 最近修改时间 2026-05-25 01:20:00 转发前统一校验导出内容是否可用于自动取条数。
function Get-RequiredForwardTotalCount {
    $total = Get-SelectedExportTotalCount
    if ($total -lt 1) {
        [System.Windows.Forms.MessageBox]::Show('当前转发内容没有可用消息。请先导出收藏夹或群组/频道，再执行转发。', '提示', 'OK', 'Information') | Out-Null
        return 0
    }

    return $total
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 01:10:00 刷新转发内容下拉框。
function Refresh-ExportRecordOptions {
    if (-not $exportRecordBox) {
        return
    }

    $script:ExportRecords = @(Get-AllExportRecords)
    $currentPath = $exportPathBox.Text.Trim()
    $exportRecordBox.BeginUpdate()
    try {
        $exportRecordBox.Items.Clear()
        foreach ($record in $script:ExportRecords) {
            [void]$exportRecordBox.Items.Add((Format-ExportRecordOption $record))
        }
    }
    finally {
        $exportRecordBox.EndUpdate()
    }

    if ($script:ExportRecords.Count -gt 0) {
        $matchedIndex = -1
        for ($i = 0; $i -lt $script:ExportRecords.Count; $i++) {
            if ($script:ExportRecords[$i].Path -eq $currentPath) {
                $matchedIndex = $i
                break
            }
        }
        if ($matchedIndex -ge 0) {
            $exportRecordBox.SelectedIndex = $matchedIndex
        }
        else {
            $exportRecordBox.SelectedIndex = 0
        }
    }
    if ($totalBox) {
        $count = Get-SelectedExportTotalCount
        $totalBox.Value = [Math]::Max(1, [Math]::Min([int]$totalBox.Maximum, [int]$count))
    }
}

# [参数] 无。
# [返回] 当前转发内容下拉框选中的导出记录；未选择时返回 null。
# 最近修改时间 2026-05-25 01:10:00 转发前定位当前选择的导出内容。
function Get-SelectedExportRecord {
    if (-not $exportRecordBox -or $exportRecordBox.SelectedIndex -lt 0) {
        return $null
    }
    if ($exportRecordBox.SelectedIndex -ge $script:ExportRecords.Count) {
        return $null
    }
    return $script:ExportRecords[$exportRecordBox.SelectedIndex]
}

# [参数] 无。
# [返回] 合并正式导出记录和已有 JSON 扫描结果后的记录数组。
# 最近修改时间 2026-05-25 02:50:00 按 JSON 路径去重导出记录，避免正式记录和已有 JSON 重复显示。
function Get-AllExportRecords {
    $allRecords = @()
    $seenPaths = @{}
    foreach ($record in @(Get-ExportRecords)) {
        if (-not $record.Path) {
            continue
        }
        $path = [System.IO.Path]::GetFullPath($record.Path)
        if (-not $seenPaths.ContainsKey($path)) {
            $seenPaths[$path] = $true
            $allRecords += $record
        }
    }
    foreach ($record in @(Get-ExistingExportFileRecords)) {
        if (-not $record.Path) {
            continue
        }
        $path = [System.IO.Path]::GetFullPath($record.Path)
        if (-not $seenPaths.ContainsKey($path)) {
            $seenPaths[$path] = $true
            $allRecords += $record
        }
    }
    return @($allRecords | Sort-Object CreatedAt -Descending)
}

# [参数] $SourceBox: 源聊天下拉框。
# [返回] 适合写入导出记录的来源名称。
# 最近修改时间 2026-05-25 01:10:00 从下拉显示文本提取用户能看懂的来源名称。
function Get-ChatDisplayName {
    param([System.Windows.Forms.ComboBox] $SourceBox)

    $text = $SourceBox.Text.Trim()
    if ($text -match '^(?<name>.+?)\s\|\s') {
        return $Matches['name']
    }
    return $text
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 01:55:00 改用 DataGridView 显示导出记录，避免 ListView 空白渲染问题。
function Show-ExportRecordsWindow {
    $records = @(Get-AllExportRecords)
    $recordsForm = New-Object System.Windows.Forms.Form
    $recordsForm.Text = '导出记录'
    $recordsForm.StartPosition = 'CenterParent'
    $recordsForm.Size = New-Object System.Drawing.Size(900, 520)
    $recordsForm.MinimumSize = New-Object System.Drawing.Size(760, 420)
    $recordsForm.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $panel = New-Object System.Windows.Forms.Panel
    $panel.Dock = 'Top'
    $panel.Height = 48
    $recordsForm.Controls.Add($panel)

    $useButton = New-Object System.Windows.Forms.Button
    $useButton.Text = '使用选中记录'
    $useButton.SetBounds(12, 10, 110, 28)
    $panel.Controls.Add($useButton)

    $openButton = New-Object System.Windows.Forms.Button
    $openButton.Text = '打开文件位置'
    $openButton.SetBounds(132, 10, 110, 28)
    $panel.Controls.Add($openButton)

    $closeButton = New-Object System.Windows.Forms.Button
    $closeButton.Text = '关闭'
    $closeButton.SetBounds(252, 10, 80, 28)
    $closeButton.Add_Click({ $recordsForm.Close() })
    $panel.Controls.Add($closeButton)

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'
    $grid.ReadOnly = $true
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.MultiSelect = $false
    $grid.SelectionMode = 'FullRowSelect'
    $grid.AutoSizeColumnsMode = 'None'
    $grid.RowHeadersVisible = $false
    $grid.BackgroundColor = [System.Drawing.SystemColors]::Window
    $recordsForm.Controls.Add($grid)

    $table = New-Object System.Data.DataTable
    [void]$table.Columns.Add('时间')
    [void]$table.Columns.Add('来源')
    [void]$table.Columns.Add('来源ID')
    [void]$table.Columns.Add('导出方式')
    [void]$table.Columns.Add('条数')
    [void]$table.Columns.Add('JSON路径')

    foreach ($record in $records) {
        $row = $table.NewRow()
        $row['时间'] = [string]$record.CreatedAt
        $row['来源'] = [string]$record.SourceName
        $row['来源ID'] = [string]$record.SourceId
        $row['导出方式'] = [string]$record.ExportMode
        $row['条数'] = [string]$record.MessageCount
        $row['JSON路径'] = [string]$record.Path
        $table.Rows.Add($row)
    }

    if ($records.Count -eq 0) {
        $row = $table.NewRow()
        $row['时间'] = '暂无导出记录'
        $row['来源'] = '请先导出收藏夹或指定聊天'
        $table.Rows.Add($row)
    }

    $grid.DataSource = $table
    $grid.Columns['时间'].Width = 140
    $grid.Columns['来源'].Width = 180
    $grid.Columns['来源ID'].Width = 120
    $grid.Columns['导出方式'].Width = 120
    $grid.Columns['条数'].Width = 70
    $grid.Columns['JSON路径'].Width = 330

    $useSelected = {
        if ($grid.SelectedRows.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show('请先选择一条导出记录。', '提示', 'OK', 'Information') | Out-Null
            return
        }
        $index = $grid.SelectedRows[0].Index
        if ($index -ge $records.Count) {
            [System.Windows.Forms.MessageBox]::Show('当前没有可用的导出记录。', '提示', 'OK', 'Information') | Out-Null
            return
        }
        $exportPathBox.Text = $records[$index].Path
        Refresh-ExportRecordOptions
        $recordsForm.Close()
    }
    $useButton.Add_Click($useSelected)
    $grid.Add_CellDoubleClick($useSelected)

    $openButton.Add_Click({
        if ($grid.SelectedRows.Count -eq 0) {
            Invoke-Item -LiteralPath $Script:DataDir
            return
        }
        $index = $grid.SelectedRows[0].Index
        if ($index -ge $records.Count) {
            Invoke-Item -LiteralPath $Script:DataDir
            return
        }
        $path = $records[$index].Path
        if (Test-Path -LiteralPath $path) {
            Invoke-Item -LiteralPath (Split-Path -Parent $path)
        }
        else {
            Invoke-Item -LiteralPath $Script:DataDir
        }
    })

    [void]$recordsForm.ShowDialog($form)
}

# [参数] 无。
# [返回] 通用 tdl 后台任务脚本块。
# 最近修改时间 2026-05-25 00:35:00 记录 tdl 子进程 PID，避免中途退出后占用数据库。
function New-TdlJobScript {
    return {
        param(
            $Tdl, $Storage, $Namespace, $ProxyArguments, $TdlArguments, $OutputFile, $ActivePidPath,
            $ExportSpec, $SourceId, $SourceName,
            $SegmentMaxMessages, $SegmentMaxSeconds
        )

        # [参数] $Arguments: tdl 原生命令参数数组。
        # [返回] 可传给 ProcessStartInfo.Arguments 的命令行字符串。
        # 最近修改时间 2026-05-24 23:35:00 为后台任务补齐 Windows 参数引用逻辑。
        function Join-NativeArguments {
            param([string[]] $Arguments)

            return ($Arguments | ForEach-Object {
                $argument = [string]$_
                if ($argument -notmatch '[\s"]' -and $argument.Length -gt 0) {
                    $argument
                }
                else {
                    $builder = New-Object System.Text.StringBuilder
                    [void]$builder.Append('"')
                    $slashCount = 0
                    foreach ($char in $argument.ToCharArray()) {
                        if ($char -eq '\') {
                            $slashCount++
                            continue
                        }
                        if ($char -eq '"') {
                            [void]$builder.Append('\', ($slashCount * 2 + 1))
                            [void]$builder.Append('"')
                            $slashCount = 0
                            continue
                        }
                        if ($slashCount -gt 0) {
                            [void]$builder.Append('\', $slashCount)
                            $slashCount = 0
                        }
                        [void]$builder.Append($char)
                    }
                    if ($slashCount -gt 0) {
                        [void]$builder.Append('\', ($slashCount * 2))
                    }
                    [void]$builder.Append('"')
                    $builder.ToString()
                }
            }) -join ' '
        }

        # [参数] $Text: 原生命令输出文本。
        # [返回] 去掉空尾行后的输出行数组。
        # 最近修改时间 2026-05-24 23:35:00 为 UTF-8 捕获结果统一拆分日志行。
        function Split-ProcessTextLines {
            param([string] $Text)

            if ([string]::IsNullOrEmpty($Text)) {
                return @()
            }
            return @($Text -split "`r?`n" | Where-Object { $_ -ne '' })
        }

        # 注意：tdl 调用统一走下方带超时与流式输出的 Invoke-TdlUtf8（唯一实现）。

        # [参数] $Line: tdl 单行原始输出（已去掉 ANSI 控制符）。
        # [返回] 解析出的进度对象；不是进度行时返回 $null。
        # 最近修改时间 2026-12-02 23:10:00 解析 tdl 进度条 "done! [1200 in 8.3s; 144/s]" 与 "失败" 标记，换算成已导出条数。
        function ConvertFrom-TdlProgressLine {
            param([string] $Line)

            $clean = [System.Text.RegularExpressions.Regex]::Replace($Line, "`e\[[0-?]*[ -/]*[@-~]", '')
            $clean = ($clean -replace '\r', ' ' -replace '\n', ' ').Trim()
            if ($clean.Length -eq 0) {
                return $null
            }

            $progress = [pscustomobject]@{
                Raw = $clean
                Count = $null
                Elapsed = $null
                Rate = $null
                Done = $false
                Failed = $false
            }

            # 1. 失败行可能没有方括号计数，先单独标记，方便外层提示重试。
            #    必须带方括号刷新区才算进度：聊天列表里的群组名可能含「失败」，不能因此被当成进度行吞掉。
            if ($clean -match '失败' -and $clean -match '\[') {
                $progress.Failed = $true
            }

            # 2. 只要出现 "N in X; Y/s" 就视为一次进度快照，N 为当前已处理条数。
            if ($clean -match '(\d+)\s+in\s+([^\];]+);\s*([^\]]+?)\s*\]') {
                $progress.Count = [int]$Matches[1]
                $progress.Elapsed = $Matches[2].Trim()
                $progress.Rate = $Matches[3].Trim()
            }
            $progress.Done = ($clean -match 'done!')

            if ($null -eq $progress.Count -and -not $progress.Failed) {
                return $null
            }
            return $progress
        }

        # [参数] $Messages: 本段消息对象数组；$StartSeconds: 本段起始时间戳；$EndSeconds: 本段结束时间戳；$Path: 落盘路径；$Complete: 是否为最终完成态。
        # [返回] 实际写入的消息条数。
        # 最近修改时间 2026-12-02 23:10:00 每段导出结束后立刻封装成 tdl 同构 JSON 落盘，保证任何时刻中断都有一份可用文件。
        function Write-SegmentCheckpoint {
            param(
                [object[]] $Messages,
                $StartSeconds,
                $EndSeconds,
                [string] $Path,
                [bool] $Complete = $false
            )

            # 1. 顶层 id 必须是数字：tdl 的 forward 解析导出 JSON 时对它做 float64 断言
            #    （pkg/tmessage/files.go:132 getChatInfo），写成字符串会让第一批就 panic。
            $idValue = if ([string]$SourceId -match '^-?\d+$') { [long]$SourceId } else { [string]$SourceId }
            $payload = [ordered]@{
                id = $idValue
                messages = @($Messages | ForEach-Object {
                    [ordered]@{
                        id = $_.id
                        type = $_.type
                        file = $_.file
                        date = $_.date
                    }
                })
                checkpoint = [ordered]@{
                    sourceId = $SourceId
                    sourceName = $SourceName
                    startSeconds = $StartSeconds
                    endSeconds = $EndSeconds
                    messageCount = @($Messages).Count
                    writtenAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                    complete = $Complete
                }
            }

            $dir = Split-Path -Parent $Path
            if ($dir -and -not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Force -Path $dir | Out-Null
            }
            $json = $payload | ConvertTo-Json -Depth 8 -Compress
            # 3. 先写 .tmp 再原子替换，避免落盘过程中再次中断留下半截 JSON。
            $tempPath = "$Path.tmp"
            $json | Set-Content -LiteralPath $tempPath -Encoding UTF8
            Move-Item -LiteralPath $tempPath -Destination $Path -Force
            return @($Messages).Count
        }

        # [参数] $FileName: tdl.exe；$Arguments: tdl 参数；$TimeoutSeconds: 硬超时秒数（0 表示不限）。
        # [返回] 统一结果对象：ExitCode（超时为 -1）、TimedOut、StdOut、StdErr、Lines。
        # 最近修改时间 2026-12-04 01:25:00 修复重名覆盖导致的返回值错乱：本函数是唯一实现，既实时回传进度也返回结构化结果。
        function Invoke-TdlUtf8 {
            param(
                [string] $FileName,
                [string[]] $Arguments,
                [int] $TimeoutSeconds = 180
            )

            $startInfo = New-Object System.Diagnostics.ProcessStartInfo
            $startInfo.FileName = $FileName
            $startInfo.Arguments = Join-NativeArguments $Arguments
            $startInfo.UseShellExecute = $false
            $startInfo.CreateNoWindow = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

            $process = New-Object System.Diagnostics.Process
            $process.StartInfo = $startInfo
            [void]$process.Start()
            if ($ActivePidPath) {
                $process.Id | Set-Content -LiteralPath $ActivePidPath -Encoding UTF8
            }

            $lastCount = 0
            $lastBeat = Get-Date
            $timeoutHit = $false
            # 1. 原始输出另存一份：实时回传用带「tdl：」前缀的行，写文件必须用无前缀原文。
            $stdoutLines = New-Object System.Collections.ArrayList
            $stderrLines = New-Object System.Collections.ArrayList
            # 2. stderr 用独立异步读：只读 stdout 时，tdl 往 stderr 写满 4KB 管道缓冲就会阻塞，
            #    表现为「进程活着但一行输出都没有」，正是本次刷新超时的形态。
            $pendingErrTask = $process.StandardError.ReadLineAsync()
            $lastHeartbeat = Get-Date
            $heartbeatCount = 0
            try {
                # 1. 直读底层流并预挂一次异步读：FileStream 没有 DataAvailable，只能靠 IsCompleted 轮询，否则读不到任何 stdout。
                $baseStream = $process.StandardOutput.BaseStream
                $pending = New-Object System.Text.StringBuilder
                $byteBuffer = New-Object byte[] 4096
                $streamEnded = $false
                $readTask = $baseStream.ReadAsync($byteBuffer, 0, $byteBuffer.Length)
                while (-not $streamEnded) {
                    # 2. TimeoutSeconds<=0 表示不限：跳过硬超时判定，只等进程自然结束。
                    if ($TimeoutSeconds -gt 0 -and ((Get-Date) - $lastBeat).TotalSeconds -ge $TimeoutSeconds) {
                        $timeoutHit = $true
                        try { $process.Kill() } catch { }
                        break
                    }

                    # 3. 每轮先把 stderr 已就绪的行取干净：只读 stdout 时，tdl 写满 stderr 管道缓冲会永久阻塞。
                    while ($pendingErrTask.IsCompleted) {
                        $errLine = $null
                        try { $errLine = $pendingErrTask.Result } catch { $errLine = $null }
                        if ($null -eq $errLine) { break }
                        if (-not [string]::IsNullOrWhiteSpace($errLine)) {
                            $errText = $errLine.Trim()
                            Write-Output ("tdl：{0}" -f $errText)
                            [void]$stderrLines.Add($errText)
                            $lastBeat = Get-Date
                        }
                        $pendingErrTask = $process.StandardError.ReadLineAsync()
                    }

                    # 4. 静默心跳：卡住时也能从日志判断进程是否还活着，而不是只看到一片空白。
                    if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 15) {
                        $heartbeatCount++
                        Write-Output ("[心跳] tdl 静默 {0} 秒，仍在运行（已有输出 {1} 行）" -f [int]((Get-Date) - $lastBeat).TotalSeconds, $stdoutLines.Count)
                        $lastHeartbeat = Get-Date
                    }

                    # 5. FileStream 没有 DataAvailable 属性（取到 $null 恒为假），必须用 ReadAsync 轮询；
                    #    否则 stdout 一行都不读，tdl 写满 4KB 管道后永久阻塞 —— 这正是刷新聊天列表卡死的根因。
                    if (-not $readTask.IsCompleted) {
                        Start-Sleep -Milliseconds 50
                        continue
                    }

                    $read = 0
                    try { $read = $readTask.Result } catch { $read = 0 }
                    if ($read -le 0) {
                        $streamEnded = $true
                        break
                    }
                    [void]$pending.Append([System.Text.Encoding]::UTF8.GetString($byteBuffer, 0, $read))
                    $readTask = $baseStream.ReadAsync($byteBuffer, 0, $byteBuffer.Length)

                    # 2. tdl 进度用 \r 原地刷新，因此 \r 与 \n 都当作一次输出边界。
                    $chunk = $pending.ToString()
                    $lastBreak = [Math]::Max($chunk.LastIndexOf("`r"), $chunk.LastIndexOf("`n"))
                    if ($lastBreak -ge 0) {
                        $ready = $chunk.Substring(0, $lastBreak + 1)
                        [void]$pending.Clear()
                        [void]$pending.Append($chunk.Substring($lastBreak + 1))
                        foreach ($rawLine in ($ready -split "[`r`n]+")) {
                            if ([string]::IsNullOrWhiteSpace($rawLine)) {
                                continue
                            }
                            $progress = ConvertFrom-TdlProgressLine $rawLine
                            if ($null -eq $progress) {
                                $lineText = $rawLine.Trim()
                                Write-Output ("tdl：{0}" -f $lineText)
                                [void]$stdoutLines.Add($lineText)
                                $lastBeat = Get-Date
                                continue
                            }
                            # 3. 进度只在条数推进或超过 5 秒时才回传一行，避免刷屏撑爆日志窗口。
                            if ($null -ne $progress.Count) {
                                $advanced = ($progress.Count -ne $lastCount)
                                $behind = (((Get-Date) - $lastBeat).TotalSeconds -ge 5)
                                if ($advanced -or $behind -or $progress.Done -or $progress.Failed) {
                                    Write-Output ("§PROGRESS§{0}" -f ($progress | ConvertTo-Json -Compress))
                                    $lastCount = $progress.Count
                                    $lastBeat = Get-Date
                                }
                            }
                            elseif ($progress.Failed) {
                                Write-Output ("§PROGRESS§{0}" -f ($progress | ConvertTo-Json -Compress))
                                $lastBeat = Get-Date
                            }
                        }
                    }
                }

                if ($pending.Length -gt 0 -and -not [string]::IsNullOrWhiteSpace($pending.ToString())) {
                    $tailText = $pending.ToString().Trim()
                    Write-Output ("tdl：{0}" -f $tailText)
                    [void]$stdoutLines.Add($tailText)
                }

                if (-not $process.HasExited) {
                    [void]$process.WaitForExit(10000)
                }
                # 5. 收尾同样走异步任务：进程被 Kill 后 ReadToEnd 可能永远等不到 EOF。
                $drainGuard = 0
                while ($pendingErrTask.IsCompleted -and $drainGuard -lt 1000) {
                    $drainGuard++
                    $errLine = $null
                    try { $errLine = $pendingErrTask.Result } catch { $errLine = $null }
                    if ($null -eq $errLine) { break }
                    if (-not [string]::IsNullOrWhiteSpace($errLine)) {
                        Write-Output ("tdl：{0}" -f $errLine.Trim())
                        [void]$stderrLines.Add($errLine.Trim())
                    }
                    $pendingErrTask = $process.StandardError.ReadLineAsync()
                }
                $exitCode = if ($process.HasExited) { $process.ExitCode } else { -1 }
                if ($timeoutHit) {
                    $exitCode = -1
                }
                # 4. 结果经脚本作用域变量回传，不走管道：函数本身要用 Write-Output 实时吐日志，
                #    一旦被调用方赋值（$r = Invoke-TdlUtf8 ...）就会把日志和结果对象一起吞进变量。
                $script:TdlLastResult = [pscustomobject]@{
                    ExitCode = $exitCode
                    TimedOut = $timeoutHit
                    StdOut   = (@($stdoutLines) -join [Environment]::NewLine)
                    StdErr   = (@($stderrLines) -join [Environment]::NewLine)
                    Lines    = @(@($stdoutLines) + @($stderrLines))
                }
                return
            }
            finally {
                if ($ActivePidPath) {
                    Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
                }
                try { $process.Dispose() } catch { }
            }
        }

        # [参数] $Path: 本段输出 JSON；$StartSeconds/$EndSeconds: 本段时间窗口。
        # [返回] 本段读到的消息对象数组。
        function Read-SegmentMessages {
            param([string] $Path, $StartSeconds, $EndSeconds)

            if (-not (Test-Path -LiteralPath $Path)) {
                return @()
            }
            try {
                $segment = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
            }
            catch {
                return @()
            }
            $items = @($segment.messages | Where-Object { $_.date -ge $StartSeconds -and $_.date -le $EndSeconds })
            if ($items.Count -eq 0) {
                return @()
            }
            return $items
        }

        # [参数] $Message: 落盘形态的消息对象（id/type/file/date）；$Filters: 类型筛选数组。
        # [返回] 命中任一筛选返回 true；未选择筛选返回 true。
        # 最近修改时间 2026-12-05 01:20:00 后台任务独立 runspace 无法调用界面层的 Test-ExportMessageType，
        # 这里保留同规则副本；判定输入固定为"已落盘四字段"对象，保证与导出文件后续裁剪的口径一致。
        function Test-ExportMessageTypeLocal {
            param($Message, [string[]] $Filters)

            if (-not $Filters -or $Filters.Count -eq 0) {
                return $true
            }

            $file = if ($Message.file) { [string]$Message.file } else { '' }
            $text = if ($Message.text) { [string]$Message.text } else { '' }
            $extension = [System.IO.Path]::GetExtension($file).TrimStart('.').ToLowerInvariant()

            foreach ($filter in $Filters) {
                switch ($filter) {
                    'text' {
                        if (-not [string]::IsNullOrWhiteSpace($text) -and [string]::IsNullOrWhiteSpace($file)) { return $true }
                    }
                    'txt' {
                        if ($extension -eq 'txt') { return $true }
                    }
                    'video' {
                        if ($extension -in @('mp4', 'mkv', 'mov', 'avi', 'wmv', 'flv', 'webm', 'm4v')) { return $true }
                    }
                    'novel' {
                        if ($file -match '(?i)小说|novel' -or $text -match '(?i)小说|novel') { return $true }
                    }
                    'epub' {
                        if ($extension -eq 'epub') { return $true }
                    }
                    'mp4' {
                        if ($extension -eq 'mp4') { return $true }
                    }
                }
            }
            return $false
        }

        # [参数] 无。
        # [返回] 无。
        # 最近修改时间 2026-12-02 23:10:00 导出改为绝对时间轴分段，每段结束即落盘，支持随时停止且已导出部分可用。
        function Invoke-SegmentedExport {
            # 1. 0 表示不设上限：段条数不限时给一个足够大的整数哨兵，段秒数不限时给 0，由调用处跳过硬超时。
            $maxMessages = if ($SegmentMaxMessages -gt 0) { [int]$SegmentMaxMessages } else { [int]::MaxValue }
            $maxSeconds = if ($SegmentMaxSeconds -gt 0) { [int]$SegmentMaxSeconds } else { 0 }
            $limitCount = if ($ExportSpec.MaxMessages -gt 0) { [int]$ExportSpec.MaxMessages } else { 0 }
            # 2. 有类型筛选时，"最近 N 条"指筛选后的条数：循环要一直向前回溯补导，直到命中数达标。
            #    无筛选时直接按原始条数计，行为与旧版完全一致。
            $filters = @($ExportSpec.TypeFilters | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
            $filterEnabled = $filters.Count -gt 0
            $filterHits = 0
            # 3. 安全阀：命中率极低（筛某类稀有文件）时不让它把全部历史扫穿，最多扫 N*20 条原始消息。
            $maxScanCount = if ($filterEnabled -and $limitCount -gt 0) { [Math]::Min([int]::MaxValue, [Math]::Max($limitCount * 20, 2000)) } else { 0 }
            if ($filterEnabled) {
                Write-Output ("导出口径：目标 {0} 条指类型筛选（{1}）后的条数；筛选前的原始消息会多扫，直到命中够数或历史尽头。" -f $limitCount, ($filters -join '、'))
            }
            $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

            $rangeStart = [long]$ExportSpec.StartSeconds
            $rangeEnd = [long]$ExportSpec.EndSeconds
            if ($rangeStart -le 0) { $rangeStart = 0 }
            if ($rangeEnd -le 0 -or $rangeEnd -gt $now) { $rangeEnd = $now }
            if ($rangeEnd -lt $rangeStart) { $rangeEnd = $rangeStart }

            $dir = Split-Path -Parent $OutputFile
            $baseName = [System.IO.Path]::GetFileNameWithoutExtension($OutputFile)
            $segmentDir = Join-Path $dir 'export-segments'
            New-Item -ItemType Directory -Force -Path $segmentDir | Out-Null
            $segmentPath = Join-Path $segmentDir ("{0}.seg.json" -f $baseName)

            # 1. 清掉上一轮分段残留，避免旧窗口数据混进本次导出。
            Get-ChildItem -LiteralPath $segmentDir -Filter ("{0}.seg*" -f $baseName) -File -ErrorAction SilentlyContinue |
                Remove-Item -Force -ErrorAction SilentlyContinue

            # 2. 读取已有导出结果：未完成的同一来源支持断点续导，已完成则视为重新导出。
            $allMessages = New-Object System.Collections.ArrayList
            $seenBefore = @{}
            $resumeFloor = $rangeStart
            $resumeCount = 0
            $cursorStart = $null
            $previous = $null
            if (Test-Path -LiteralPath $OutputFile) {
                try {
                    $previous = Get-Content -LiteralPath $OutputFile -Raw -Encoding UTF8 | ConvertFrom-Json
                }
                catch {
                    $previous = $null
                }
            }
            if ($previous -and $previous.checkpoint -and -not $previous.checkpoint.complete -and [string]$previous.checkpoint.sourceId -eq [string]$SourceId) {
                # 3. 上次没导完：保留已落盘消息，本轮只需补齐两条缺口——顶部（上次之后的新消息）与底部（更早的历史）。
                $keep = @($previous.messages | Where-Object { $_.date -ge $rangeStart -and $_.date -le $rangeEnd })
                foreach ($message in $keep) {
                    $key = [string]$message.id
                    if ($seenBefore.ContainsKey($key)) { continue }
                    $seenBefore[$key] = $true
                    [void]$allMessages.Add($message)
                    if ($filterEnabled -and (Test-ExportMessageTypeLocal $message $filters)) { $filterHits++ }
                }
                $resumeCount = $allMessages.Count
                if ($resumeCount -gt 0) {
                    $resumeFloor = [long](($keep | Measure-Object -Property date -Minimum).Minimum)
                    # 4. 顶部起点：上次覆盖到的最晚时间之后，窗口向上延伸到这里即可，无需再从当前时刻重扫。
                    $resumeCeiling = [long](($keep | Measure-Object -Property date -Maximum).Maximum)
                    $cursorStart = [Math]::Min($rangeEnd, $resumeCeiling)
                    Write-Output ("检测到上次未完成的导出：已有 {0} 条，覆盖 {1} ~ {2}，本次补齐窗口两端。" -f $resumeCount, (Get-Date ([DateTimeOffset]::FromUnixTimeSeconds($resumeFloor).LocalDateTime) -Format 'yyyy-MM-dd HH:mm'), (Get-Date ([DateTimeOffset]::FromUnixTimeSeconds($resumeCeiling).LocalDateTime) -Format 'yyyy-MM-dd HH:mm'))
                }
            }
            if ($null -eq $cursorStart) {
                $cursorStart = $rangeEnd
            }

            # 5. 先写一份 checkpoint，让用户在导出开始前就有一个结构合法的可用文件。
            Write-SegmentCheckpoint -Messages $allMessages.ToArray() -StartSeconds $rangeStart -EndSeconds $rangeEnd -Path $OutputFile | Out-Null

            $cursor = $cursorStart
            $segmentIndex = 0
            $totalCollected = $resumeCount
            $emptyWindows = 0
            # 5.1 tdl 连续失败的段数：用于把"命令跑不起来"和"这段时间没消息"区分开。
            $failedStreak = 0
            # 5.2 单段超时只重试 1 次；重试仍超时则记一条跳过并继续下一段（用户 2026-12-06 要求）。
            $maxSegmentTimeoutRetries = 1
            $skippedSegmentCount = 0
            $skippedSegmentRanges = New-Object System.Collections.Generic.List[string]
            # 5.3 连续超时跳过的段数：连续 5 段都超时基本等于网络/代理已死，继续扫只会白等。
            $timeoutSkipStreak = 0
            $maxTimeoutSkipStreak = 5

            # 6. 自适应时间窗：有数据就按实际耗时调整窗口（使单次调用贴近超时预算），连续空窗就放大窗口。
            #    注意 2026-12-06：窗口宽度不能再用"单段超时"当上限——默认 60 秒会把窗口压到 60 秒，
            #    几百万秒的历史要扫几万次，既慢又容易被限流。窗口交给下面的耗时反馈自己收敛。
            $spanSeconds = if ($rangeEnd - $rangeStart -gt 0) { [Math]::Min(7200, [Math]::Max(600, [int](($rangeEnd - $rangeStart) / 200))) } else { 3600 }
            $maxSpanSeconds = 86400 * 30
            $reachedSegmentLimit = $false

            while ($true) {
                if ($cursor -lt $rangeStart) {
                    break
                }
                $segmentIndex++
                # 7. 首个分段的上界取完整 rangeEnd，保证续导时顶部新消息不会漏掉。
                $upper = if ($segmentIndex -eq 1) { $rangeEnd } else { $cursor }
                $lower = [Math]::Max($rangeStart, $upper - $spanSeconds)
                $spanSeconds = $upper - $lower
                $cursor = $upper
                # 8. 段调用硬超时：0 表示不设上限（传 0 给 Invoke-TdlUtf8 即关闭），否则严格按配置值掐断。
                #    历史实现取 max(配置值, 窗口一半) 作超时，导致配 60 秒实际等 3600 秒；现在 60 就是 60。
                $segmentTimeout = if ($maxSeconds -gt 0) { [int]$maxSeconds } else { 0 }
                # 8.1 超时只重试 1 次，且重试时把窗口减半（只重试靠后的半天），剩余更早的一半交给下一轮循环。
                #     这样"整窗超时"不会把整段历史丢成缺口，而是一路减半收敛到能在 60 秒内跑完的宽度。
                $attemptLower = $lower
                $attemptUpper = $upper
                $timeoutRetryCount = 0
                $segmentStartedAt = Get-Date
                while ($true) {
                    $arguments = @('--storage', $Storage, '--ns', $Namespace) + $ProxyArguments + @(
                        'chat', 'export', '--chat', $ExportSpec.Chat,
                        '--type', 'time', '--input', "$attemptLower,$attemptUpper",
                        '--all', '--with-content',
                        '--output', $segmentPath
                    )
                    Write-Output ("[分段 {0}] 时间窗口 {1} ~ {2}" -f $segmentIndex, (Get-Date ([DateTimeOffset]::FromUnixTimeSeconds($attemptLower).LocalDateTime) -Format 'yyyy-MM-dd HH:mm:ss'), (Get-Date ([DateTimeOffset]::FromUnixTimeSeconds($attemptUpper).LocalDateTime) -Format 'yyyy-MM-dd HH:mm:ss'))

                    # 9. 日志与进度要实时转到任务输出，因此用管道透传字符串；结果对象另经脚本变量取回。
                    $script:TdlLastResult = $null
                    Invoke-TdlUtf8 $Tdl $arguments $segmentTimeout | ForEach-Object { if ($_ -is [string]) { Write-Output $_ } }
                    $segmentResult = $script:TdlLastResult
                    if ($null -eq $segmentResult) {
                        $segmentResult = [pscustomobject]@{ ExitCode = -1; TimedOut = $false; StdOut = ''; StdErr = ''; Lines = @() }
                    }
                    if (-not $segmentResult.TimedOut -or $timeoutRetryCount -ge $maxSegmentTimeoutRetries) {
                        break
                    }

                    $timeoutRetryCount++
                    $halfSpan = [long][Math]::Floor(($attemptUpper - $attemptLower) / 2)
                    if ($halfSpan -lt 1) {
                        Write-Output ("[分段 {0}] 超过 {1} 秒未完成，窗口已缩到最小（{2} 秒），不再重试。" -f $segmentIndex, $maxSeconds, ($attemptUpper - $attemptLower))
                        break
                    }
                    $previousWidth = $attemptUpper - $attemptLower
                    $attemptLower = $attemptUpper - $halfSpan
                    Write-Output ("[分段 {0}] 超过 {1} 秒未完成，窗口由 {2} 秒缩到 {3} 秒后重试（第 {4}/{5} 次）。" -f $segmentIndex, $maxSeconds, $previousWidth, $halfSpan, $timeoutRetryCount, $maxSegmentTimeoutRetries)
                }
                $exitCode = $segmentResult.ExitCode
                $segmentTimedOut = [bool]$segmentResult.TimedOut

                # 8. 本段结果合并进已导出集合，并立即落盘，保证中途停止时文件可用。
                $segmentNew = 0
                $segmentHits = 0
                foreach ($message in @(Read-SegmentMessages $segmentPath $attemptLower $attemptUpper)) {
                    $key = [string]$message.id
                    if ($seenBefore.ContainsKey($key)) {
                        continue
                    }
                    $seenBefore[$key] = $true
                    [void]$allMessages.Add($message)
                    $segmentNew++
                    if ($filterEnabled -and (Test-ExportMessageTypeLocal $message $filters)) { $segmentHits++ }
                }
                $totalCollected += $segmentNew
                $filterHits += $segmentHits
                Write-SegmentCheckpoint -Messages $allMessages.ToArray() -StartSeconds $rangeStart -EndSeconds $rangeEnd -Path $OutputFile | Out-Null

                if ($segmentTimedOut -and $segmentNew -le 0) {
                    # 6.1 超时且一条都没拿到：记一条跳过，窗口减半后继续下一段，不中断整轮导出。
                    $skippedSegmentCount++
                    $skippedSegmentRanges.Add(("{0} ~ {1}" -f (Get-Date ([DateTimeOffset]::FromUnixTimeSeconds($attemptLower).LocalDateTime) -Format 'yyyy-MM-dd HH:mm:ss'), (Get-Date ([DateTimeOffset]::FromUnixTimeSeconds($attemptUpper).LocalDateTime) -Format 'yyyy-MM-dd HH:mm:ss')))
                    Write-Output ("[跳过] 分段 {0}（时间窗口 {1} ~ {2}）：超过 {3} 秒未完成（重试 {4} 次），继续下一段。" -f $segmentIndex, (Get-Date ([DateTimeOffset]::FromUnixTimeSeconds($attemptLower).LocalDateTime) -Format 'yyyy-MM-dd HH:mm:ss'), (Get-Date ([DateTimeOffset]::FromUnixTimeSeconds($attemptUpper).LocalDateTime) -Format 'yyyy-MM-dd HH:mm:ss'), $maxSeconds, $maxSegmentTimeoutRetries)
                    $spanSeconds = [Math]::Max(60, [int](($attemptUpper - $attemptLower) / 2))
                    if ($timeoutSkipStreak -ge $maxTimeoutSkipStreak) {
                        Write-Output ("连续 {0} 段超时，导出已中止：请检查代理/网络后重新导出，已完成的 {1} 条已落盘。" -f $timeoutSkipStreak, $totalCollected)
                        break
                    }
                }
                elseif ($segmentNew -gt 0) {
                    $emptyWindows = 0
                    $timeoutSkipStreak = 0
                    # 2. 窗口宽度按"这一段的实际耗时"反馈调整：耗时接近超时预算就收窄，快就放宽，
                    #    每轮最多放宽 4 倍，避免一次跳到过宽的窗口又在下一轮撞超时。
                    #    超时重试只覆盖了靠后的半段时，剩余更早的半段由下一轮继续，游标按实际窗口回退。
                    $attemptWidth = [long]($attemptUpper - $attemptLower)
                    if ($maxSeconds -gt 0) {
                        $elapsedSeconds = [Math]::Max(0.2, ((Get-Date) - $segmentStartedAt).TotalSeconds)
                        $budgetSeconds = [Math]::Max(1.0, $maxSeconds * 0.7)
                        $scaledSpan = [long]($attemptWidth * ($budgetSeconds / $elapsedSeconds))
                        # 1. 上界至少给 60 秒：窗口宽度退化成 0 时会按秒递增地扫历史，等于卡死。
                        $upperBound = [Math]::Max([long]60, [Math]::Min([long]$maxSpanSeconds, [long]($attemptWidth * 4)))
                        $lowerBound = [Math]::Max([long]60, [long]($attemptWidth / 2))
                        $spanSeconds = [Math]::Min($upperBound, [Math]::Max($lowerBound, $scaledSpan))
                    }
                    else {
                        $spanSeconds = [Math]::Max(600, [int]($attemptWidth / 2))
                    }
                    if ($filterEnabled) {
                        Write-Output ("[分段 {0}] 本段 {1} 条（命中 {2}），累计原始 {3} 条 / 命中 {4} 条，已落盘。" -f $segmentIndex, $segmentNew, $segmentHits, $totalCollected, $filterHits)
                    }
                    else {
                        Write-Output ("[分段 {0}] 本段 {1} 条，累计 {2} 条，已落盘。" -f $segmentIndex, $segmentNew, $totalCollected)
                    }
                    if ($segmentTimedOut) {
                        Write-Output ("[分段 {0}] 超时后缩小窗口重试，只覆盖了靠后的 {1} 秒；更早的时间段下一轮继续。" -f $segmentIndex, ($attemptUpper - $attemptLower))
                    }
                }
                else {
                    $emptyWindows++
                    $spanSeconds = [Math]::Min($maxSpanSeconds, $spanSeconds * 4)
                    if ($filterEnabled) {
                        Write-Output ("[分段 {0}] 本段为空，累计原始 {1} 条 / 命中 {2} 条，下一窗口放大到约 {3} 分钟。" -f $segmentIndex, $totalCollected, $filterHits, [int]($spanSeconds / 60))
                    }
                    else {
                        Write-Output ("[分段 {0}] 本段为空，累计 {1} 条，下一窗口放大到约 {2} 分钟。" -f $segmentIndex, $totalCollected, [int]($spanSeconds / 60))
                    }
                }

                # 9. 续导收尾：已经从上次最早记录继续回溯了至少一段，底部缺口补齐即可结束，无需再扫更早的历史。
                #    仅在"导出全部消息"时成立：限定条数模式有明确目标，必须继续回溯到命中够数（或历史尽头）为止，
                #    否则极短的续导基底（例如上次只落了 1 条）会被这段判定提前掐断，最终一条都凑不满。
                if ($limitCount -eq 0 -and $resumeCount -gt 0 -and $resumeFloor -gt $rangeStart -and $lower -lt $resumeFloor -and $segmentIndex -gt 1) {
                    Write-Output ("[分段 {0}] 已补齐上次导出位置之前的缺口，结束导出。" -f $segmentIndex)
                    break
                }
                # 10. "最近 N 条"模式达到目标条数后立即收尾：有类型筛选时按"命中条数"判定，
                #     未达标就继续向前回溯补导，直到命中够数或扫到历史尽头。
                $achievedCount = if ($filterEnabled) { $filterHits } else { $totalCollected }
                if ($limitCount -gt 0 -and $achievedCount -ge $limitCount) {
                    if ($filterEnabled) {
                        Write-Output ("[分段 {0}] 已达到目标命中条数 {1}（原始扫描 {2} 条），导出结束。" -f $segmentIndex, $limitCount, $totalCollected)
                    }
                    else {
                        Write-Output ("[分段 {0}] 已达到目标条数 {1}，导出结束。" -f $segmentIndex, $limitCount)
                    }
                    break
                }
                # 10.1 安全阀：命中率过低时不让补导无限回溯，扫够 N*20 条原始消息就收尾并如实报告缺口。
                if ($maxScanCount -gt 0 -and $totalCollected -ge $maxScanCount) {
                    Write-Output ("[分段 {0}] 已扫描 {1} 条原始消息，命中 {2} 条仍不足目标 {3} 条，停止补导。" -f $segmentIndex, $totalCollected, $filterHits, $limitCount)
                    break
                }
                # 11. 达到单段上限属于"主动收尾但未导完"，保持 complete=false，再次导出从当前位置继续。
                if ($segmentNew -ge $maxMessages) {
                    Write-Output ("[分段 {0}] 本段达到单段上限 {1} 条，已保留 {2} 条可用记录；再次导出会从当前位置继续。" -f $segmentIndex, $maxMessages, $totalCollected)
                    $reachedSegmentLimit = $true
                    break
                }
                # 12. tdl 非零退出码说明这一段根本没跑成功，不是"这段时间没消息"。
                #     首段就失败直接停止：参数/权限/代理问题继续扫只会白跑几百段窗口。
                #     超时已在上方按"重试 1 次后跳过"处理，这里不再重复计失败（否则首段超时会把整轮导出掐掉）。
                if ($exitCode -ne 0 -and $segmentNew -eq 0 -and -not $segmentTimedOut) {
                    $failedStreak++
                    Write-Output ("[分段 {0}] tdl 退出码 {1}，已保留此前导出的 {2} 条记录。" -f $segmentIndex, $exitCode, $totalCollected)
                    if ($segmentIndex -eq 1 -or $failedStreak -ge 3) {
                        Write-Output '导出已中止：tdl 没有成功执行。请按上面的错误信息检查聊天 ID/用户名、代理与登录状态。'
                        return 0
                    }
                }
                else {
                    $failedStreak = 0
                }
                # 13. 连续空窗且窗口已放大到最大粒度，仍无数据，才判定到达聊天历史尽头。
                if ($emptyWindows -ge 24 -and $spanSeconds -ge $maxSpanSeconds) {
                    Write-Output ("[分段 {0}] 连续 {1} 个空窗口且已回溯到最大粒度，判定已到历史尽头，结束导出。" -f $segmentIndex, $emptyWindows)
                    break
                }
                # 14. 收尾游标按"实际导出到的下界"回退：超时重试只覆盖了靠后半段时，
                #     更早的半段必须留在下一轮继续导，不能直接跳到原窗口之外。
                $next = $attemptLower - 1
                if ($next -eq $cursor) {
                    break
                }
                $cursor = $next
            }

            if ($totalCollected -eq 0) {
                Write-Output '没有导出到任何消息，请检查时间范围或该聊天是否可读。'
                return 0
            }

            # 14. 按时间倒序收尾，本文件只包含当前来源、当前窗口的消息。
            $final = @($allMessages.ToArray() | Sort-Object -Property date -Descending)
            # 14.1 有类型筛选时先裁剪再截断：最终文件里就是"筛选后的最近 N 条"，与界面提示一致。
            #      达到单段上限属于"没导完"，此时不裁剪，保留原始记录供下次续导补齐。
            if ($filterEnabled -and -not $reachedSegmentLimit) {
                $final = @($final | Where-Object { Test-ExportMessageTypeLocal $_ $filters })
            }
            if ($limitCount -gt 0 -and $final.Count -gt $limitCount) {
                # 15. "最近 N 条"按时间倒序截断，保证结果与 tdl --type last 语义一致。
                $final = @($final | Select-Object -First $limitCount)
            }
            Write-SegmentCheckpoint -Messages $final -StartSeconds $rangeStart -EndSeconds $rangeEnd -Path $OutputFile -Complete (-not $reachedSegmentLimit) | Out-Null
            Get-ChildItem -LiteralPath $segmentDir -Filter ("{0}.seg*" -f $baseName) -File -ErrorAction SilentlyContinue |
                Remove-Item -Force -ErrorAction SilentlyContinue

            if ($filterEnabled) {
                $targetText = if ($limitCount -gt 0) { "$limitCount 条" } else { '不限' }
                Write-Output ("导出完成：原始扫描 {0} 条，类型筛选后 {1} 条（目标 {2}），分段 {3} 个，输出文件 {4}" -f $totalCollected, $final.Count, $targetText, $segmentIndex, $OutputFile)
            }
            else {
                Write-Output ("导出完成：共 {0} 条，分段 {1} 个，输出文件 {2}" -f $final.Count, $segmentIndex, $OutputFile)
            }
            # 16. 超时跳过的分段必须单独报出来，否则"导出完成"会掩盖实际缺口。
            if ($skippedSegmentCount -gt 0) {
                Write-Output ("导出有缺口：{0} 个分段超时跳过（{1}）。这些时间段没有导出到数据，重新导出同一范围可补齐。" -f $skippedSegmentCount, ($skippedSegmentRanges -join '、'))
            }
            return $final.Count
        }

        if ($ExportSpec) {
            # 1. 直接调用而不要赋值给变量：赋值会把整个输出流收进变量，日志和进度就不会传给调用方。
            Invoke-SegmentedExport
            return
        }

        $arguments = @('--storage', $Storage, '--ns', $Namespace) + $ProxyArguments + $TdlArguments
        Write-Output ("执行命令：tdl {0}" -f ($TdlArguments -join ' '))
        # 1. 诊断信息：把工作目录、存储、会话文件、完整命令行都写进日志，出问题时能和手工命令逐字比对。
        $storagePath = if ($Storage -match 'path=(?<p>[^,]+)') { $Matches['p'] } else { '' }
        Write-Output ("诊断：工作目录 {0}" -f (Get-Location).Path)
        if ($storagePath) {
            $sessionPath = Join-Path $storagePath $Namespace
            $sessionInfo = Get-Item -LiteralPath $sessionPath -ErrorAction SilentlyContinue
            if ($sessionInfo) {
                Write-Output ("诊断：会话文件 {0}（{1} 字节，更新于 {2}）" -f $sessionInfo.FullName, $sessionInfo.Length, $sessionInfo.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))
            }
            else {
                Write-Output ("诊断：未找到会话文件 {0}，tdl 会要求重新登录然后卡住" -f $sessionPath)
            }
        }
        Write-Output ("诊断：完整命令行 tdl {0}" -f ($arguments -join ' '))

        # 2. 正常 chat ls 约 9 秒；这里给 120 秒静默上限（无任何输出即中止），失败自动重试一次覆盖网络抖动。
        $listTimeoutSeconds = 120
        $maxAttempts = 2
        $result = $null
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $script:TdlLastResult = $null
            Invoke-TdlUtf8 $Tdl $arguments $listTimeoutSeconds | ForEach-Object { if ($_ -is [string]) { Write-Output $_ } }
            $result = $script:TdlLastResult
            if ($null -eq $result) {
                $result = [pscustomobject]@{ ExitCode = -1; TimedOut = $false; StdOut = ''; StdErr = ''; Lines = @() }
            }
            if ($result.ExitCode -eq 0) {
                break
            }
            $codeText = if ($null -eq $result.ExitCode) { '未取得（进程被强制终止）' } else { [string]$result.ExitCode }
            if ($result.TimedOut) {
                Write-Output ("第 {0}/{1} 次执行静默超过 {2} 秒未完成，已终止。" -f $attempt, $maxAttempts, $listTimeoutSeconds)
                Write-Output '提示：最后一行若是 not authorized，请重新扫码登录；若完全没有 tdl 输出，请检查代理或 MTProto 连接是否被拦截。'
            }
            if ($attempt -lt $maxAttempts) {
                Write-Output ("第 {0}/{1} 次执行失败（退出码：{2}），3 秒后重试。" -f $attempt, $maxAttempts, $codeText)
                Start-Sleep -Seconds 3
            }
        }

        if ($OutputFile -and $result.ExitCode -eq 0) {
            # 2. 用无前缀原文落盘：实时日志加了「tdl：」前缀，不能直接写进 chats.txt。
            $result.StdOut | Set-Content -LiteralPath $OutputFile -Encoding UTF8
            Write-Output "输出文件：$OutputFile"
        }
        if ($result.ExitCode -ne 0) {
            $codeText = if ($null -eq $result.ExitCode) { '未取得（进程被强制终止）' } else { [string]$result.ExitCode }
            throw "tdl 执行失败，退出码：$codeText"
        }
    }
}

# [参数] 无。
# [返回] 分批转发后台任务脚本块。
# 最近修改时间 2026-05-25 00:35:00 分批转发也记录 tdl 子进程 PID，避免异常退出后占用数据库。
function New-BatchForwardJobScript {
    return {
        param(
            $Tdl, $Storage, $Namespace, $DataDir, $ExportPath, $Target, $Total,
            $BatchSize, $Mode, $DryRun, $Reverse, $Silent, $DelaySeconds,
            $SkipHistory, $ClearHistory, $ProxyArguments, $ActivePidPath, $BatchTimeoutSeconds,
            $SegmentSize, $SegmentDelaySeconds,
            # 2026-12-06 限流退避参数：限流是需要等待的事件，不是需要重试的事件。
            # 连续超时会判定为限流并进入指数退避暂停，暂停期间不发起任何 Telegram 请求。
            $FloodWaitBaseSeconds, $FloodWaitMaxSeconds, $FloodWaitThreshold,
            # 2026-12-06 tdl 速率控制：--threads/--limit/--delay 才是限流的真正源头，
            # GUI 侧必须显式压下来，否则每批 5 条会以 4 线程并发冲击 Telegram。
            $ForwardThreads, $ForwardLimit, $ForwardDelayMilliseconds
        )
        # 2. 单批最长重试次数：超时后先原地重试，仍超时就跳过该批继续下一批，避免整轮 300 条任务被一批卡死。
        $maxBatchTimeoutRetries = 1

        # 2026-12-06 21:05:00 快速失败熔断阈值：
        #   一批正常转发要 3-4 秒，若某批在 15 秒内就以非零退出码失败，说明失败是"立刻"发生的。
        #   连续多批这样失败基本可判定为系统性问题（如登录态失效），继续逐批空转毫无意义。
        #   实测登录态失效时空转了 343 批、13.5 分钟，因此这里必须有熔断。
        $fastFailureSeconds = 15
        $maxConsecutiveFastFailures = 10

        # [参数] $Arguments: tdl 原生命令参数数组。
        # [返回] 可传给 ProcessStartInfo.Arguments 的命令行字符串。
        # 最近修改时间 2026-05-24 23:35:00 为分批转发后台任务补齐 Windows 参数引用逻辑。
        function Join-NativeArguments {
            param([string[]] $Arguments)

            return ($Arguments | ForEach-Object {
                $argument = [string]$_
                if ($argument -notmatch '[\s"]' -and $argument.Length -gt 0) {
                    $argument
                }
                else {
                    $builder = New-Object System.Text.StringBuilder
                    [void]$builder.Append('"')
                    $slashCount = 0
                    foreach ($char in $argument.ToCharArray()) {
                        if ($char -eq '\') {
                            $slashCount++
                            continue
                        }
                        if ($char -eq '"') {
                            [void]$builder.Append('\', ($slashCount * 2 + 1))
                            [void]$builder.Append('"')
                            $slashCount = 0
                            continue
                        }
                        if ($slashCount -gt 0) {
                            [void]$builder.Append('\', $slashCount)
                            $slashCount = 0
                        }
                        [void]$builder.Append($char)
                    }
                    if ($slashCount -gt 0) {
                        [void]$builder.Append('\', ($slashCount * 2))
                    }
                    [void]$builder.Append('"')
                    $builder.ToString()
                }
            }) -join ' '
        }

        # [参数] $Text: 原生命令输出文本。
        # [返回] 去掉空尾行后的输出行数组。
        # 最近修改时间 2026-05-24 23:35:00 为分批转发日志统一拆分 UTF-8 输出行。
        function Split-ProcessTextLines {
            param([string] $Text)

            if ([string]::IsNullOrEmpty($Text)) {
                return @()
            }
            return @($Text -split "`r?`n" | Where-Object { $_ -ne '' })
        }

        # [参数] $Lines: tdl 原始输出行。
        # [返回] 适合 GUI 展示的关键日志行。
        # 最近修改时间 2026-05-25 06:45:00 大批量转发时过滤逐条进度输出，避免 GUI 日志窗口被上万行内容撑崩。
        # 2026-12-06 20:58:00 保留错误链的原因行：gotd 的错误格式是「Error: <包装前缀>」+ 缩进的堆栈帧 +「  - <真实原因>」。
        #   旧正则写的是 unauthorized（连写），而 gotd 的实际文案是 "not authorized"（中间有空格），
        #   导致唯一有诊断价值的原因行被过滤掉，日志里只剩毫无意义的 "Error: callback:"。
        function Select-ImportantTdlLines {
            param([object[]] $Lines)

            $important = New-Object System.Collections.Generic.List[string]
            foreach ($raw in @($Lines)) {
                $line = [string]$raw
                if ([string]::IsNullOrWhiteSpace($line)) {
                    continue
                }
                # gotd / zap 的错误链原因行以「  - 」开头，是判断根因的唯一依据，无论是否命中关键词都要保留。
                if ($line -match '^\s+-\s*\S') {
                    $important.Add($line)
                    continue
                }
                if ($line -match '(?i)(error|failed|panic|flood|wait|rpc|timeout|退出码|错误|失败|警告|not\s+authoriz|unauthorized|forbidden|not enough|cannot|can''t)') {
                    $important.Add($line)
                }
            }
            return $important.ToArray()
        }

        # [参数] $Lines: tdl 输出行；$Threshold: 判定为限流所需的连续超时次数。
        # [返回] true 表示这批输出里出现了限流信号。
        # 最近修改时间 2026-12-06 tdl 命中 FLOOD_WAIT 时会在进程内静默等待并自动重试，进程被杀掉前通常不打印限流文本；
        #   但 tdl 也可能直接以非零退出码报出 flood/rpc 错误，那属于显式限流信号，必须与普通失败区分开。
        function Test-FloodWaitSignal {
            param([object[]] $Lines)

            foreach ($line in $Lines) {
                if ([string]$line -match '(?i)(flood[_\s-]?wait|too many requests|rate limit|slowdown|限流|请求过于频繁)') {
                    return $true
                }
            }
            return $false
        }

        # [参数] $Lines: tdl 输出行。
        # [返回] true 表示 Telegram 登录态已失效（会话未授权 / auth key 被撤销）。
        # 最近修改时间 2026-12-06 20:58:00 授权失效属于不可重试错误：重发只会继续报同样的错。
        #   gotd 的真实文案是 "not authorized. please login first"，外层被 tdl 包成 "Error: callback:"，
        #   旧逻辑只把它当普通失败「跳过该批」，于是剩余上千批被逐批快速失败空转掉（实测空转 343 批、13.5 分钟）。
        function Test-AuthExpiredSignal {
            param([object[]] $Lines)

            foreach ($line in $Lines) {
                if ([string]$line -match '(?i)(not\s+authorized|please\s+login\s+first|AUTH_KEY_UNREGISTERED|SESSION_EXPIRED|AUTH_KEY_DUPLICATED|unauthorized|未授权|登录态已失效|需要重新登录)') {
                    return $true
                }
            }
            return $false
        }

        # [参数] $ConsecutiveTimeouts: 连续超时的批次数；$BaseSeconds: 退避基数；$MaxSeconds: 退避上限。
        # [返回] 本次应暂停的秒数（指数退避：base * 2^(n-1)，并封顶到 max）。
        # 最近修改时间 2026-12-06 限流退避的核心：重试本身没有意义，有意义的是"停下来等"。
        #   连续超时的批数越多说明限流窗口越长，暂停时间必须同步拉长，否则还是会在限流窗口里空转重发。
        function Get-FloodWaitBackoffSeconds {
            param([int] $ConsecutiveTimeouts, [int] $BaseSeconds, [int] $MaxSeconds)

            if ($BaseSeconds -le 0) {
                return 0
            }
            $exponent = [Math]::Min([Math]::Max($ConsecutiveTimeouts - 1, 0), 10)
            $pause = [double]$BaseSeconds * [Math]::Pow(2, $exponent)
            if ($MaxSeconds -gt 0 -and $pause -gt $MaxSeconds) {
                $pause = [double]$MaxSeconds
            }
            return [int][Math]::Ceiling($pause)
        }

        # [参数] $Seconds: 暂停秒数；$Reason: 暂停原因（写进日志）。
        # [返回] 无。
        # 最近修改时间 2026-12-06 暂停期间必须持续输出心跳，否则外层看门狗会把"正在等限流窗口"误判成卡死并强杀任务。
        function Wait-FloodBackoff {
            param([int] $Seconds, [string] $Reason)

            if ($Seconds -le 0) {
                return
            }
            $deadline = (Get-Date).AddSeconds($Seconds)
            Write-Output ("[限流暂停] {0}，暂停 {1} 秒，期间不发起任何请求。" -f $Reason, $Seconds)
            while ((Get-Date) -lt $deadline) {
                $remain = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
                Start-Sleep -Seconds ([Math]::Min(30, [Math]::Max(1, $remain)))
                if ((Get-Date) -lt $deadline) {
                    Write-Output ("[限流暂停] 仍在等待限流窗口，剩余约 {0} 秒。" -f $remain)
                }
            }
        }

        # [参数] $FileName: tdl.exe 路径；$Arguments: tdl 参数数组；$TimeoutSeconds: 单批最长等待秒数。
        # [返回] 包含退出码和日志行的对象。
        # 最近修改时间 2026-05-26 01:05:00 单批超时只返回可重试状态，由外层重新执行当前批次。
        # 2026-12-04 01:50:00 改名 Invoke-TdlBatchUtf8：原先与流式版同名互相覆盖，导致列表类命令拿不到任何输出。
        function Invoke-TdlBatchUtf8 {
            param(
                [string] $FileName,
                [string[]] $Arguments,
                [int] $TimeoutSeconds = 180
            )

            $startInfo = New-Object System.Diagnostics.ProcessStartInfo
            $startInfo.FileName = $FileName
            $startInfo.Arguments = Join-NativeArguments $Arguments
            $startInfo.UseShellExecute = $false
            $startInfo.CreateNoWindow = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            # 1. 分批转发日志也按 UTF-8 捕获，避免目标聊天或错误信息中的中文变成乱码。
            $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

            $process = New-Object System.Diagnostics.Process
            $process.StartInfo = $startInfo
            [void]$process.Start()
            if ($ActivePidPath) {
                $process.Id | Set-Content -LiteralPath $ActivePidPath -Encoding UTF8
            }
            $stdoutTask = $process.StandardOutput.ReadToEndAsync()
            $stderrTask = $process.StandardError.ReadToEndAsync()
            $finished = if ($TimeoutSeconds -gt 0) { $process.WaitForExit($TimeoutSeconds * 1000) } else { $process.WaitForExit(); $true }
            if (-not $finished) {
                try {
                    $process.Kill()
                }
                catch {
                }
                try {
                    [void]$process.WaitForExit(5000)
                }
                catch {
                }
                # 2026-12-06 取证修复：原用 $stdoutTask.IsCompleted 直接判空，
                #   但 Kill 之后异步读取任务几乎必然尚未完成，于是 tdl 已经打印的限流/错误行被整段丢弃，
                #   限流信号根本读不到。改为带截止时间等一次，和多目标链路保持同一套做法。
                $stdoutText = ''
                $stderrText = ''
                try {
                    if ($stdoutTask.Wait(3000)) {
                        $stdoutText = $stdoutTask.Result
                    }
                }
                catch {
                }
                try {
                    if ($stderrTask.Wait(3000)) {
                        $stderrText = $stderrTask.Result
                    }
                }
                catch {
                }
                $lines = @((Split-ProcessTextLines $stdoutText) + (Split-ProcessTextLines $stderrText))
                if ($ActivePidPath) {
                    Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
                }
                $process.Dispose()
                return [pscustomobject]@{
                    ExitCode = -1
                    Lines = Select-ImportantTdlLines $lines
                    RawLineCount = $lines.Count
                    TimedOut = $true
                }
            }

            try {
                $lines = @((Split-ProcessTextLines $stdoutTask.Result) + (Split-ProcessTextLines $stderrTask.Result))
                return [pscustomobject]@{
                    ExitCode = $process.ExitCode
                    Lines = Select-ImportantTdlLines $lines
                    RawLineCount = $lines.Count
                    TimedOut = $false
                }
            }
            finally {
                if ($ActivePidPath) {
                    Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
                }
                $process.Dispose()
            }
        }

        $payload = Get-Content -LiteralPath $ExportPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $payload.id -or $null -eq $payload.messages) {
            throw "导出的 JSON 必须包含 id 和 messages：$ExportPath"
        }

        $messages = @($payload.messages)
        if ($messages.Count -eq 0) {
            throw "导出的 JSON 中没有消息：$ExportPath"
        }
        # 2. tdl forward 要求顶层 id 是数字；非数字会直接 panic 而不是给错误，
        #    所以在这里提前拦住并给出可执行的提示。
        if ([string]$payload.id -notmatch '^-?\d+$') {
            throw "导出文件里的来源 id「$($payload.id)」不是数字，tdl 无法转发。请在「普通群组/频道」中填写该频道的数字 ID 后重新导出：$ExportPath"
        }
        if ($Total -lt 1) {
            throw '转发总条数必须至少为 1。'
        }
        if ($BatchSize -lt 1) {
            throw '每批条数必须至少为 1。'
        }
        if ($SegmentSize -lt 1) {
            $SegmentSize = 1000
        }
        if ($SegmentDelaySeconds -lt 0) {
            $SegmentDelaySeconds = 0
        }
        if ($Total -gt $messages.Count) {
            Write-Output "请求转发 $Total 条，但导出文件中只有 $($messages.Count) 条。将使用全部可用记录。"
            $Total = $messages.Count
        }

        $historyPath = Join-Path $DataDir 'forward-history.json'
        $historyKey = "{0}|{1}" -f $payload.id, $Target
        $history = [ordered]@{}
        if (Test-Path -LiteralPath $historyPath) {
            $historyJson = Get-Content -LiteralPath $historyPath -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($historyJson)) {
                $savedHistory = $historyJson | ConvertFrom-Json
                foreach ($entry in $savedHistory.PSObject.Properties) {
                    $history[$entry.Name] = @($entry.Value)
                }
            }
        }

        if ($ClearHistory) {
            $history.Remove($historyKey)
            $history | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $historyPath -Encoding UTF8
            Write-Output '已清空当前源到当前目标的转发历史。'
        }

        $historyIds = @{}
        if ($history.Contains($historyKey)) {
            foreach ($id in @($history[$historyKey])) {
                $historyIds[[string]$id] = $true
            }
        }

        $selectedMessages = @($messages[0..($Total - 1)])
        $requestedMessageCount = $selectedMessages.Count
        $matchedHistoryCount = 0
        if ($SkipHistory) {
            $selectedMessages = @($selectedMessages | Where-Object {
                $isForwarded = $historyIds.ContainsKey([string]$_.id)
                if ($isForwarded) {
                    $matchedHistoryCount++
                }
                -not $isForwarded
            })
        }
        if ($selectedMessages.Count -eq 0) {
            Write-Output "跳过已转发：已开启，命中 $matchedHistoryCount 条历史记录，本次没有需要继续转发的记录。"
            return
        }
        if ($Reverse) {
            [Array]::Reverse($selectedMessages)
        }

        $batchCount = [int][Math]::Ceiling($selectedMessages.Count / $BatchSize)
        $segmentCount = [int][Math]::Ceiling($selectedMessages.Count / $SegmentSize)
        $batchRoot = Join-Path $DataDir ("batch-forward-{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        New-Item -ItemType Directory -Force -Path $batchRoot | Out-Null

        Write-Output '分批转发计划：'
        Write-Output "来源：$ExportPath"
        Write-Output "目标：$Target"
        Write-Output "请求条数：$Total"
        Write-Output "候选记录：$requestedMessageCount"
        Write-Output "跳过已转发：$(if ($SkipHistory) { '开启' } else { '关闭' })"
        Write-Output "历史命中：$matchedHistoryCount"
        Write-Output "实际转发：$($selectedMessages.Count)"
        Write-Output "每批条数：$BatchSize"
        Write-Output "批次数量：$batchCount"
        Write-Output "批内节奏：并发线程 $ForwardThreads、并发任务 $ForwardLimit、消息间隔 $ForwardDelayMilliseconds 毫秒"
        Write-Output "限流策略：连续 $FloodWaitThreshold 批超时判定为限流，退避暂停 $FloodWaitBaseSeconds 秒起步、按倍数递增、上限 $FloodWaitMaxSeconds 秒"
        Write-Output "自动分段：每 $SegmentSize 条重启节奏，共 $segmentCount 段，段间休息 $SegmentDelaySeconds 秒"
        Write-Output "运行模式：$(if ($DryRun) { '试转发（不会发送到目标群组）' } else { '正式转发（会发送到目标群组）' })"
        Write-Output "历史文件：$historyPath"
        Write-Output "批次目录：$batchRoot"

        $globalBatchIndex = 0
        $skippedBatchCount = 0
        $skippedMessageCount = 0
        $skippedRanges = New-Object System.Collections.Generic.List[string]
        $succeededMessageCount = 0
        # 2026-12-06 连续超时计数：跨批次累计，用于指数退避。任一批正常完成即清零。
        $consecutiveTimeouts = 0
        # 2026-12-06 21:05:00 快速失败计数与两个中止标志：授权失效 / 熔断触发后要跳出段循环，不再继续下一段。
        $consecutiveFastFailures = 0
        $authExpired = $false
        $fastFailureAborted = $false
        for ($segmentIndex = 0; $segmentIndex -lt $segmentCount; $segmentIndex++) {
            $segmentStart = $segmentIndex * $SegmentSize
            $segmentEnd = [Math]::Min($segmentStart + $SegmentSize - 1, $selectedMessages.Count - 1)
            Write-Output ("第 {0}/{1} 段开始：记录 {2}-{3}" -f ($segmentIndex + 1), $segmentCount, ($segmentStart + 1), ($segmentEnd + 1))

            $segmentBatchCount = [int][Math]::Ceiling(($segmentEnd - $segmentStart + 1) / $BatchSize)
            for ($segmentBatchIndex = 0; $segmentBatchIndex -lt $segmentBatchCount; $segmentBatchIndex++) {
                $start = $segmentStart + ($segmentBatchIndex * $BatchSize)
                $end = [Math]::Min($start + $BatchSize - 1, $segmentEnd)
                $batchIndex = $globalBatchIndex
                $globalBatchIndex++
                $chunk = @($selectedMessages[$start..$end])
                $batchPath = Join-Path $batchRoot ("batch-{0:D4}-of-{1:D4}.json" -f ($batchIndex + 1), $batchCount)

                $batchPayload = [ordered]@{}
                foreach ($property in $payload.PSObject.Properties) {
                    if ($property.Name -eq 'messages') {
                        continue
                    }
                    # 1. 旧版本导出的文件里 id 是字符串，这里统一改写成数字，
                    #    否则已存在的 source-chat.json 仍会让 tdl forward panic。
                    if ($property.Name -eq 'id' -and [string]$property.Value -match '^-?\d+$') {
                        $batchPayload[$property.Name] = [long]$property.Value
                        continue
                    }
                    $batchPayload[$property.Name] = $property.Value
                }
                $batchPayload['messages'] = $chunk
                $batchJson = $batchPayload | ConvertTo-Json -Depth 100
                # 1. tdl 的 JSON 流式解析不识别 UTF-8 BOM，批次文件必须写成无 BOM UTF-8。
                [System.IO.File]::WriteAllText($batchPath, $batchJson, (New-Object System.Text.UTF8Encoding -ArgumentList $false))

                Write-Output ("第 {0}/{1} 批：记录 {2}-{3}" -f ($batchIndex + 1), $batchCount, ($start + 1), ($end + 1))
                # 2026-12-06 源头降速：tdl 默认 --threads 4（批内 4 条并发）、--limit 2（并发任务 2）、--delay 0（批内零间隔）。
                #   GUI 只控制"每批几条"而不控制批内并发度，才是限流的真正来源，这里显式压到串行 + 有间隔。
                $tdlArguments = @('--storage', $Storage, '--ns', $Namespace) + $ProxyArguments + @(
                    'forward',
                    '--threads', [string]$ForwardThreads,
                    '--limit', [string]$ForwardLimit,
                    '--delay', ('{0}ms' -f $ForwardDelayMilliseconds),
                    '--from', $batchPath, '--to', $Target, '--mode', $Mode
                )
                if ($DryRun) {
                    $tdlArguments += '--dry-run'
                }
                elseif ($Silent) {
                    $tdlArguments += '--silent'
                }

                $retryCount = 0
                $skipped = $false
                $skipReason = ''
                do {
                    $batchStartedAt = Get-Date
                    $result = Invoke-TdlBatchUtf8 $Tdl $tdlArguments $BatchTimeoutSeconds
                    $batchElapsedSeconds = ((Get-Date) - $batchStartedAt).TotalSeconds
                    foreach ($line in $result.Lines) {
                        Write-Output $line.ToString()
                    }
                    # 2026-12-06 21:05:00 授权失效必须优先于限流判定：它是不可重试错误，重发只会继续报同样的错。
                    #   旧逻辑把它当普通失败「跳过该批」，于是剩余上千批被逐批快速失败空转掉（实测空转 343 批、13.5 分钟）。
                    if (Test-AuthExpiredSignal $result.Lines) {
                        $authExpired = $true
                        Write-Output ("[中止] 第 {0}/{1} 批（记录 {2}-{3}）：Telegram 登录态已失效，本轮立即停止。" -f ($batchIndex + 1), $batchCount, ($start + 1), ($end + 1))
                        Write-Output '[中止] 登录态失效后重发只会继续报同样的错。请点「重新扫码登录」完成登录后，再勾选「跳过已转发」重新发起。'
                        break
                    }
                    # 2026-12-06 21:05:00 快速失败熔断：连续多批在短时间内以非零退出码失败，说明是系统性问题而非个别消息问题。
                    #   达到阈值即中止，避免把剩余批次全部空转掉（授权失效场景实测空转 343 批、13.5 分钟）。
                    if ($result.ExitCode -ne 0 -and $batchElapsedSeconds -lt $fastFailureSeconds) {
                        $consecutiveFastFailures++
                    }
                    else {
                        $consecutiveFastFailures = 0
                    }
                    if ($consecutiveFastFailures -ge $maxConsecutiveFastFailures) {
                        $fastFailureAborted = $true
                        Write-Output ("[中止] 连续 {0} 批快速失败（每批均不足 {1} 秒），判定为系统性问题，本轮立即停止。" -f $consecutiveFastFailures, $fastFailureSeconds)
                        Write-Output '[中止] 请查看上方最后一条 tdl 错误输出定位根因；已成功转发的记录保留在历史中。'
                        break
                    }
                    # 2026-12-06 限流信号有两种来源：tdl 显式报 flood/rpc 错误，或进程被超时杀掉（tdl 正在进程内等限流窗口）。
                    #   两者都按限流处理：退避暂停后重试同一批，而不是立刻重发去刷新限流窗口。
                    $floodSignal = $result.TimedOut -or (Test-FloodWaitSignal $result.Lines)
                    if ($floodSignal) {
                        if ($ActivePidPath) {
                            Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
                        }
                        # 3. 连续超时的批数递增，指数退避把暂停时间拉长；这是唯一能让限流窗口真正过去的手段。
                        $consecutiveTimeouts++
                        $backoffSeconds = Get-FloodWaitBackoffSeconds $consecutiveTimeouts $FloodWaitBaseSeconds $FloodWaitMaxSeconds
                        if ($retryCount -lt $maxBatchTimeoutRetries) {
                            $retryCount++
                            if ($result.TimedOut) {
                                Write-Output ("第 {0}/{1} 批超过 {2} 秒未完成（连续第 {3} 批），判定为限流。" -f ($batchIndex + 1), $batchCount, $BatchTimeoutSeconds, $consecutiveTimeouts)
                            }
                            else {
                                Write-Output ("第 {0}/{1} 批报出限流错误（退出码 {2}，连续第 {3} 批），判定为限流。" -f ($batchIndex + 1), $batchCount, $result.ExitCode, $consecutiveTimeouts)
                            }
                            Wait-FloodBackoff $backoffSeconds ("第 {0}/{1} 批触发限流" -f ($batchIndex + 1), $batchCount)
                            Write-Output ("第 {0}/{1} 批：限流窗口已过，重新执行当前批次，第 {2}/{3} 次重试。" -f ($batchIndex + 1), $batchCount, $retryCount, $maxBatchTimeoutRetries)
                        }
                        else {
                            $skipped = $true
                            # 区分两类成因：超时的措辞保留原样（历史日志与既有断言依赖它），
                            # 显式限流信号则写明是限流，便于事后区分"卡死"与"被 Telegram 限流"。
                            if ($result.TimedOut) {
                                $skipReason = ("超过 {0} 秒未完成（重试 {1} 次）" -f $BatchTimeoutSeconds, $maxBatchTimeoutRetries)
                            }
                            else {
                                $skipReason = ("Telegram 限流，重试 {0} 次仍未恢复" -f $maxBatchTimeoutRetries)
                            }
                        }
                    }
                    else {
                        # 4. 本批正常完成，连续超时计数清零，退避随之复位。
                        $consecutiveTimeouts = 0
                    }
                } while ($floodSignal -and (-not $skipped))

                if ($skipped) {
                    Write-Output ("[跳过] 第 {0}/{1} 批（记录 {2}-{3}）：{4}。本批不计入已转发历史，下次可继续转发。" -f ($batchIndex + 1), $batchCount, ($start + 1), ($end + 1), $skipReason)
                    $skippedBatchCount++
                    $skippedRanges.Add(("{0}-{1}" -f ($start + 1), ($end + 1)))
                    $skippedMessageCount += $chunk.Count
                }
                elseif ($result.ExitCode -ne 0) {
                    # 4. 非超时类失败（如 FLOOD_WAIT、RPC 错误）同样跳过，而不是让整轮任务直接抛出终止。
                    Write-Output ("[跳过] 第 {0}/{1} 批（记录 {2}-{3}）：退出码 {4}，tdl 报错。本批未写入历史。" -f ($batchIndex + 1), $batchCount, ($start + 1), ($end + 1), $result.ExitCode)
                    $skippedBatchCount++
                    $skippedRanges.Add(("{0}-{1}" -f ($start + 1), ($end + 1)))
                    $skippedMessageCount += $chunk.Count
                }
                elseif (-not $DryRun) {
                    foreach ($message in $chunk) {
                        $historyIds[[string]$message.id] = $true
                    }
                    $history[$historyKey] = @($historyIds.Keys)
                    $history | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $historyPath -Encoding UTF8
                    $succeededMessageCount += $chunk.Count
                }

                if ($result.RawLineCount -gt 0 -and $result.Lines.Count -eq 0 -and -not $skipped -and $result.ExitCode -eq 0) {
                    Write-Output ("第 {0}/{1} 批完成，tdl 输出 {2} 行进度信息已折叠。" -f ($batchIndex + 1), $batchCount, $result.RawLineCount)
                }

                if ($DelaySeconds -gt 0 -and $batchIndex -lt ($batchCount - 1)) {
                    Start-Sleep -Seconds $DelaySeconds
                }

                # 2026-12-06 21:05:00 授权失效或熔断触发时结束整轮：先跳出批循环，再跳出段循环。
                if ($authExpired -or $fastFailureAborted) {
                    break
                }
            }

            # 2026-12-06 21:05:00 跳出段循环，不再处理后续分段，否则剩余上千批仍会被逐批空转。
            if ($authExpired -or $fastFailureAborted) {
                break
            }

            if ($ActivePidPath) {
                Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
            }
            Write-Output ("第 {0}/{1} 段完成：已处理记录 {2}-{3}" -f ($segmentIndex + 1), $segmentCount, ($segmentStart + 1), ($segmentEnd + 1))
            if ($SegmentDelaySeconds -gt 0 -and $segmentIndex -lt ($segmentCount - 1)) {
                Write-Output "段间休息 $SegmentDelaySeconds 秒，随后自动继续下一段。"
                Start-Sleep -Seconds $SegmentDelaySeconds
            }
        }

        if ($authExpired) {
            Write-Output '转发中止：Telegram 登录态已失效。已成功转发的记录保留在历史中，重新登录后勾选「跳过已转发」即可继续。'
        }
        elseif ($fastFailureAborted) {
            Write-Output '转发中止：连续快速失败，已判定为系统性问题。已成功转发的记录保留在历史中。'
        }
        elseif ($DryRun) {
            Write-Output '试转发完成，没有发送任何消息。'
        }
        elseif ($skippedBatchCount -gt 0) {
            Write-Output ("分批转发结束（有跳过批次），历史已更新：$historyPath")
        }
        else {
            Write-Output "分批转发完成，历史已更新：$historyPath"
        }
        # 5. 收尾汇总：成功 / 跳过必须分开报，避免"完成"二字掩盖了实际漏转的批次。
        if ($skippedBatchCount -gt 0) {
            Write-Output ("转发结束：成功 {0} 条，跳过 {1} 批共 {2} 条（记录 {3}）。" -f $succeededMessageCount, $skippedBatchCount, $skippedMessageCount, ($skippedRanges -join '、'))
            Write-Output '跳过批次未写入转发历史，稍后可用「跳过已转发」重新发起，只会补发未成功的记录。'
            # 6. 用非零退出码标记"部分完成"：GUI 侧据此区分"全部成功"和"有缺口的完成"。
            [Environment]::Exit(2)
        }
        Write-Output ("转发结束：成功 {0} 条，无跳过批次。" -f $succeededMessageCount)
    }
}

# [参数] 无。
# [返回] 多目标并发转发的后台任务脚本块，供 Start-GuiJob 调用。
# 最近修改时间 2026-12-06 16:30:00 新增多目标转发，支持两种分发方式：
#   1. fanout      ：一份 JSON 原样发往每个目标，目标之间内容重复；
#   2. roundrobin  ：按「第 1 条→目标 1、第 2 条→目标 2」轮转切分，目标之间不重复。
#   并发前提：tdl 的 bolt 会话库是独占锁，多进程共用同一文件会互相阻塞，
#   因此每个目标各复制一份会话副本再并行执行，互不抢锁。
function New-MultiTargetForwardJobScript {
    return {
        param(
            $Tdl, $Storage, $StorageDir, $Namespace, $DataDir, $ExportPath, $Targets, $SplitMode, $Total,
            $BatchSize, $Mode, $DryRun, $Reverse, $Silent, $DelaySeconds, $SkipHistory,
            $ProxyArguments, $ActivePidPath, $BatchTimeoutSeconds, $MaxParallel,
            $SegmentSize, $SegmentDelaySeconds,
            # 2026-12-06 限流退避参数与 tdl 速率控制，语义与单目标作业脚本保持一致。
            $FloodWaitBaseSeconds, $FloodWaitMaxSeconds, $FloodWaitThreshold,
            $ForwardThreads, $ForwardLimit, $ForwardDelayMilliseconds
        )

        # 1. 单批最长重试次数：与单目标一致，超时先原地重试一次，仍超时就跳过该批继续。
        $maxBatchTimeoutRetries = 1
        $pollMilliseconds = 250

        # 2026-12-06 21:05:00 快速失败熔断阈值：与单目标作业脚本保持同一套数值与语义。
        $fastFailureSeconds = 15
        $maxConsecutiveFastFailures = 10

        # [参数] $Arguments: tdl 原生命令参数数组。
        # [返回] 可传给 ProcessStartInfo.Arguments 的命令行字符串。
        # 最近修改时间 2026-12-06 16:30:00 与单目标任务保持同一套 Windows 参数引用规则。
        function Join-NativeArguments {
            param([string[]] $Arguments)

            return ($Arguments | ForEach-Object {
                $argument = [string]$_
                if ($argument -notmatch '[\s"]' -and $argument.Length -gt 0) {
                    $argument
                }
                else {
                    $builder = New-Object System.Text.StringBuilder
                    [void]$builder.Append('"')
                    $slashCount = 0
                    foreach ($char in $argument.ToCharArray()) {
                        if ($char -eq '\') {
                            $slashCount++
                            continue
                        }
                        if ($char -eq '"') {
                            [void]$builder.Append('\', ($slashCount * 2 + 1))
                            [void]$builder.Append('"')
                            $slashCount = 0
                            continue
                        }
                        if ($slashCount -gt 0) {
                            [void]$builder.Append('\', $slashCount)
                            $slashCount = 0
                        }
                        [void]$builder.Append($char)
                    }
                    if ($slashCount -gt 0) {
                        [void]$builder.Append('\', ($slashCount * 2))
                    }
                    [void]$builder.Append('"')
                    $builder.ToString()
                }
            }) -join ' '
        }

        # [参数] $Text: 原生命令输出文本。
        # [返回] 去掉空行后的输出行数组。
        function Split-ProcessTextLines {
            param([string] $Text)

            if ([string]::IsNullOrEmpty($Text)) {
                return @()
            }
            return @($Text -split "`r?`n" | Where-Object { $_ -ne '' })
        }

        # [参数] $Lines: tdl 原始输出行。
        # [返回] 只保留错误/限流/超时等关键行，避免日志窗口被逐条进度撑爆。
        # 2026-12-06 20:58:00 与单目标作业脚本保持同一套做法：保留 gotd 错误链的原因行，
        #   并把 unauthorized（连写）改成 not\s+authoriz —— gotd 的实际文案是 "not authorized"（中间有空格）。
        function Select-ImportantTdlLines {
            param([object[]] $Lines)

            $important = New-Object System.Collections.Generic.List[string]
            foreach ($raw in @($Lines)) {
                $line = [string]$raw
                if ([string]::IsNullOrWhiteSpace($line)) {
                    continue
                }
                # gotd / zap 的错误链原因行以「  - 」开头，是判断根因的唯一依据，无论是否命中关键词都要保留。
                if ($line -match '^\s+-\s*\S') {
                    $important.Add($line)
                    continue
                }
                if ($line -match '(?i)(error|failed|panic|flood|wait|rpc|timeout|退出码|错误|失败|警告|not\s+authoriz|unauthorized|forbidden|not enough|cannot|can''t)') {
                    $important.Add($line)
                }
            }
            return $important.ToArray()
        }

        # [参数] $Lines: tdl 输出行。
        # [返回] true 表示这批输出里出现了限流信号。
        # 最近修改时间 2026-12-06 与单目标作业脚本保持同一套判定。
        function Test-FloodWaitSignal {
            param([object[]] $Lines)

            foreach ($line in $Lines) {
                if ([string]$line -match '(?i)(flood[_\s-]?wait|too many requests|rate limit|slowdown|限流|请求过于频繁)') {
                    return $true
                }
            }
            return $false
        }

        # [参数] $Lines: tdl 输出行。
        # [返回] true 表示 Telegram 登录态已失效（会话未授权 / auth key 被撤销）。
        # 最近修改时间 2026-12-06 20:58:00 授权失效属于不可重试错误：重发只会继续报同样的错。
        #   gotd 的真实文案是 "not authorized. please login first"，外层被 tdl 包成 "Error: callback:"，
        #   旧逻辑只把它当普通失败「跳过该批」，于是剩余上千批被逐批快速失败空转掉（实测空转 343 批、13.5 分钟）。
        function Test-AuthExpiredSignal {
            param([object[]] $Lines)

            foreach ($line in $Lines) {
                if ([string]$line -match '(?i)(not\s+authorized|please\s+login\s+first|AUTH_KEY_UNREGISTERED|SESSION_EXPIRED|AUTH_KEY_DUPLICATED|unauthorized|未授权|登录态已失效|需要重新登录)') {
                    return $true
                }
            }
            return $false
        }

        # [参数] $ConsecutiveTimeouts: 连续超时的批次数；$BaseSeconds: 退避基数；$MaxSeconds: 退避上限。
        # [返回] 本次应暂停的秒数（指数退避：base * 2^(n-1)，并封顶到 max）。
        # 最近修改时间 2026-12-06 与单目标作业脚本保持同一套退避算法。
        function Get-FloodWaitBackoffSeconds {
            param([int] $ConsecutiveTimeouts, [int] $BaseSeconds, [int] $MaxSeconds)

            if ($BaseSeconds -le 0) {
                return 0
            }
            $exponent = [Math]::Min([Math]::Max($ConsecutiveTimeouts - 1, 0), 10)
            $pause = [double]$BaseSeconds * [Math]::Pow(2, $exponent)
            if ($MaxSeconds -gt 0 -and $pause -gt $MaxSeconds) {
                $pause = [double]$MaxSeconds
            }
            return [int][Math]::Ceiling($pause)
        }

        # [参数] $Seconds: 暂停秒数；$Reason: 暂停原因（写进日志）。
        # [返回] 无。
        # 最近修改时间 2026-12-06 暂停期间持续输出心跳，避免外层看门狗误判为卡死。
        function Wait-FloodBackoff {
            param([int] $Seconds, [string] $Reason)

            if ($Seconds -le 0) {
                return
            }
            $deadline = (Get-Date).AddSeconds($Seconds)
            Write-Output ("[{0}] [限流暂停] {1}，暂停 {2} 秒，期间不发起任何请求。" -f $Reason, $Reason, $Seconds)
            while ((Get-Date) -lt $deadline) {
                $remain = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
                Start-Sleep -Seconds ([Math]::Min(30, [Math]::Max(1, $remain)))
                if ((Get-Date) -lt $deadline) {
                    Write-Output ("[{0}] [限流暂停] 仍在等待限流窗口，剩余约 {1} 秒。" -f $Reason, $remain)
                }
            }
        }

        # [参数] $Messages: 待分发的消息数组；$TargetIndex: 目标序号（0 起）；$TargetCount: 目标总数。
        # [返回] 该目标分到的消息：按下标对目标数取模，保证各目标之间不重复且条数相差不超过 1。
        function Get-RoundRobinSlice {
            param($Messages, [int] $TargetIndex, [int] $TargetCount)

            $slice = New-Object System.Collections.Generic.List[object]
            $items = @($Messages)
            for ($index = $TargetIndex; $index -lt $items.Count; $index += $TargetCount) {
                $slice.Add($items[$index])
            }
            return , @($slice.ToArray())
        }

        # [参数] $Path: forward-history.json 路径。
        # [返回] 有序字典：键为「来源 id|目标」，值为已转发消息 id 数组。
        function Read-ForwardHistoryFile {
            param([string] $Path)

            $history = [ordered]@{}
            if (-not (Test-Path -LiteralPath $Path)) {
                return $history
            }
            $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
            if ([string]::IsNullOrWhiteSpace($json)) {
                return $history
            }
            foreach ($entry in ($json | ConvertFrom-Json).PSObject.Properties) {
                $history[$entry.Name] = @($entry.Value)
            }
            return $history
        }

        # [参数] $History: 历史字典；$Path: 落盘路径。
        # [返回] 无。
        # 最近修改时间 2026-12-06 19:10:00 修复历史从未落盘：ConvertTo-Json 后接 Set-Content 会被当成
        #   「取值 + 位置参数」，JSON 走管道被丢弃，旧版靠 --% 才生效；改为先存变量再显式传 -Value。
        function Save-ForwardHistoryFile {
            param($History, [string] $Path)

            $json = $History | ConvertTo-Json -Depth 100
            Set-Content -LiteralPath $Path -Value $json -Encoding UTF8
        }

        # [参数] $Payload: 原始导出对象；$Chunk: 本批消息数组。
        # [返回] 批次 JSON 文本：除 messages 外沿用导出文件的顶层字段，id 统一转成数字。
        function ConvertTo-BatchJson {
            param($Payload, $Chunk)

            $batchPayload = [ordered]@{}
            foreach ($property in $Payload.PSObject.Properties) {
                if ($property.Name -eq 'messages') {
                    continue
                }
                if ($property.Name -eq 'id' -and [string]$property.Value -match '^-?\d+$') {
                    $batchPayload[$property.Name] = [long]$property.Value
                    continue
                }
                $batchPayload[$property.Name] = $property.Value
            }
            $batchPayload['messages'] = @($Chunk)
            return ($batchPayload | ConvertTo-Json -Depth 100)
        }

        # [参数] $Target: 目标标识；$Index: 目标序号（0 起）。
        # [返回] 日志前缀标签，便于并发时区分是哪个目标的输出。
        function Get-TargetLabel {
            param([string] $Target, [int] $Index)

            $text = $Target.Trim()
            if ($text.Length -gt 18) {
                $text = $text.Substring(0, 18) + '…'
            }
            return ("目标{0} {1}" -f ($Index + 1), $text)
        }

        $payload = Get-Content -LiteralPath $ExportPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $payload.id -or $null -eq $payload.messages) {
            throw "导出的 JSON 必须包含 id 和 messages：$ExportPath"
        }

        $messages = @($payload.messages)
        if ($messages.Count -eq 0) {
            throw "导出的 JSON 中没有消息：$ExportPath"
        }
        if ([string]$payload.id -notmatch '^-?\d+$') {
            throw "导出文件里的来源 id「$($payload.id)」不是数字，tdl 无法转发。请在「普通群组/频道」中填写该频道的数字 ID 后重新导出：$ExportPath"
        }
        if ($Total -lt 1) {
            throw '转发总条数必须至少为 1。'
        }
        if ($BatchSize -lt 1) {
            throw '每批条数必须至少为 1。'
        }
        if ($Total -gt $messages.Count) {
            Write-Output "请求转发 $Total 条，但导出文件中只有 $($messages.Count) 条。将使用全部可用记录。"
            $Total = $messages.Count
        }

        # 2. 目标清单去重：同一目标重复出现会让 fanout 模式重复发送一遍。
        $targetList = New-Object System.Collections.Generic.List[string]
        $seenTargets = @{}
        foreach ($rawTarget in @($Targets)) {
            foreach ($piece in ([string]$rawTarget -split "[`r`n]+")) {
                $text = $piece.Trim()
                if ([string]::IsNullOrWhiteSpace($text)) {
                    continue
                }
                $key = $text.ToLowerInvariant()
                if ($seenTargets.ContainsKey($key)) {
                    continue
                }
                $seenTargets[$key] = $true
                $targetList.Add($text)
            }
        }
        if ($targetList.Count -eq 0) {
            throw '多目标转发至少需要一个目标。'
        }

        $splitModeText = if ($SplitMode -eq 'roundrobin') { '轮询分发（目标之间不重复）' } else { '每个目标都发全部（消息重复）' }
        if ($SplitMode -notin @('fanout', 'roundrobin')) {
            $SplitMode = 'fanout'
        }
        if ($null -eq $MaxParallel -or [int]$MaxParallel -lt 1) {
            $MaxParallel = 1
        }
        $MaxParallel = [Math]::Min([int]$MaxParallel, $targetList.Count)

        # 3. 并发前提：每个目标一份会话副本。非 bolt 存储无法这样隔离，直接降为串行并告知原因。
        $useIsolatedStorage = ([string]$Storage -match 'type\s*=\s*bolt')
        $sessionFile = Join-Path $StorageDir $Namespace
        if ($useIsolatedStorage -and -not (Test-Path -LiteralPath $sessionFile)) {
            throw "找不到登录会话：$sessionFile。请先在界面扫码登录后再转发。"
        }
        if (-not $useIsolatedStorage) {
            $MaxParallel = 1
            Write-Output '当前 tdl 存储类型不是 bolt，无法为每个目标隔离会话，已自动降为串行执行。'
        }

        $workerRoot = Join-Path $DataDir ("multi-forward-{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        New-Item -ItemType Directory -Force -Path $workerRoot | Out-Null
        $historyPath = Join-Path $DataDir 'forward-history.json'
        $history = Read-ForwardHistoryFile $historyPath

        # 4. 先按时间顺序取出本次要转发的记录；轮询切分作用在反转之后，保证「第 1 条」的语义一致。
        $base = @($messages[0..($Total - 1)])
        if ($Reverse) {
            [Array]::Reverse($base)
        }

        $plans = New-Object System.Collections.Generic.List[object]
        $allBatchCount = 0
        for ($targetIndex = 0; $targetIndex -lt $targetList.Count; $targetIndex++) {
            $target = $targetList[$targetIndex]
            $label = Get-TargetLabel $target $targetIndex
            $historyKey = "{0}|{1}" -f $payload.id, $target
            $historyIds = @{}
            if ($history.Contains($historyKey)) {
                foreach ($id in @($history[$historyKey])) {
                    $historyIds[[string]$id] = $true
                }
            }

            $selected = if ($SplitMode -eq 'roundrobin') { Get-RoundRobinSlice $base $targetIndex $targetList.Count } else { $base }
            $matchedHistoryCount = 0
            if ($SkipHistory) {
                $selected = @($selected | Where-Object {
                    $isForwarded = $historyIds.ContainsKey([string]$_.id)
                    if ($isForwarded) {
                        $matchedHistoryCount++
                    }
                    -not $isForwarded
                })
            }

            $targetDir = Join-Path $workerRoot ("target-{0:D2}" -f ($targetIndex + 1))
            New-Item -ItemType Directory -Force -Path $targetDir | Out-Null

            # 5. 会话副本：bolt 库文件名就是命名空间，复制它即可得到一份可独立加锁的会话。
            $storagePath = $Storage
            if ($useIsolatedStorage) {
                $storageDir = Join-Path $workerRoot ("storage-{0:D2}" -f ($targetIndex + 1))
                New-Item -ItemType Directory -Force -Path $storageDir | Out-Null
                Copy-Item -LiteralPath $sessionFile -Destination (Join-Path $storageDir $Namespace) -Force
                $storagePath = "type=bolt,path=$storageDir"
            }

            $batches = New-Object System.Collections.Generic.List[object]
            $batchCount = [int][Math]::Ceiling($selected.Count / $BatchSize)
            for ($batchIndex = 0; $batchIndex -lt $batchCount; $batchIndex++) {
                $start = $batchIndex * $BatchSize
                $end = [Math]::Min($start + $BatchSize - 1, $selected.Count - 1)
                $chunk = @($selected[$start..$end])
                $batchPath = Join-Path $targetDir ("batch-{0:D4}-of-{1:D4}.json" -f ($batchIndex + 1), $batchCount)
                # 6. tdl 的 JSON 流式解析不识别 UTF-8 BOM，批次文件必须写成无 BOM UTF-8。
                [System.IO.File]::WriteAllText($batchPath, (ConvertTo-BatchJson $payload $chunk), (New-Object System.Text.UTF8Encoding -ArgumentList $false))
                $batches.Add([pscustomobject]@{
                        Index   = $batchIndex + 1
                        Path    = $batchPath
                        Chunk   = $chunk
                        Start   = $start
                        End     = $end
                        Retried = $false
                    })
            }

            $allBatchCount += $batches.Count
            $plans.Add([pscustomobject]@{
                    Index            = $targetIndex
                    Target           = $target
                    Label            = $label
                    HistoryKey       = $historyKey
                    HistoryIds       = $historyIds
                    Storage          = $storagePath
                    Batches          = $batches
                    NextIndex        = 0
                    Done             = 0
                    SuccessCount     = 0
                    SkippedBatch     = 0
                    SkippedMessage   = 0
                    SelectedCount    = $selected.Count
                    MatchedHistory   = $matchedHistoryCount
                    # 2026-12-06 上次休息时刻：用于按累计时长触发分段休息。
                    LastRestAt       = (Get-Date)
                })
        }

        # 7. 计划回显：并发前先把「每个目标发多少条」摆清楚，出错时可直接对照。
        Write-Output '多目标转发计划：'
        Write-Output "来源：$ExportPath"
        Write-Output "分发方式：$splitModeText"
        Write-Output ("目标数量：{0}；并发上限：{1}" -f $plans.Count, $MaxParallel)
        Write-Output "跳过已转发：$(if ($SkipHistory) { '开启' } else { '关闭' })"
        Write-Output "每批条数：$BatchSize"
        Write-Output ("批次合计：{0}" -f $allBatchCount)
        Write-Output "运行模式：$(if ($DryRun) { '试转发（不会发送到目标群组）' } else { '正式转发（会发送到目标群组）' })"
        Write-Output "历史文件：$historyPath"
        Write-Output "工作目录：$workerRoot"
        foreach ($plan in $plans) {
            Write-Output ("[{0}] 目标 {1}：候选 {2} 条，历史命中 {3} 条，本次 {4} 条，批次 {5}" -f $plan.Label, $plan.Target, (@($base).Count), $plan.MatchedHistory, $plan.SelectedCount, $plan.Batches.Count)
        }

        if ($allBatchCount -eq 0) {
            Write-Output '所有目标的历史过滤后都没有需要转发的记录，本次不执行任何发送。'
            return
        }

        # 8. 调度：同一目标的批必须串行（顺序不能乱），不同目标之间按并发上限并行。
        $running = New-Object System.Collections.Generic.List[object]
        $nextStartAt = @{}
        $completedBatches = 0
        $lastPidText = ''
        # 2026-12-06 连续超时计数：跨批次累计，用于指数退避。任一批正常完成即清零。
        $consecutiveTimeouts = 0
        # 2026-12-06 21:05:00 快速失败计数与两个中止标志：与单目标作业脚本保持同一套熔断语义。
        $consecutiveFastFailures = 0
        $authExpired = $false
        $fastFailureAborted = $false

        # 2026-12-06 21:05:00 授权失效或熔断触发后立即结束调度循环，不再启动新的批次。
        while ($completedBatches -lt $allBatchCount -and -not $authExpired -and -not $fastFailureAborted) {
            $now = Get-Date

            for ($planIndex = 0; $planIndex -lt $plans.Count; $planIndex++) {
                $plan = $plans[$planIndex]
                if ($plan.NextIndex -ge $plan.Batches.Count) {
                    continue
                }
                if ($running.Count -ge $MaxParallel) {
                    break
                }
                if (@($running.ToArray() | Where-Object { $_.TargetIndex -eq $planIndex }).Count -gt 0) {
                    continue
                }
                if ($nextStartAt.ContainsKey($planIndex) -and $now -lt $nextStartAt[$planIndex]) {
                    continue
                }

                $batch = $plan.Batches[$plan.NextIndex]
                # 2026-12-06 源头降速：与单目标一致，显式压低批内并发与消息间隔。
                $tdlArguments = @('--storage', $plan.Storage, '--ns', $Namespace) + $ProxyArguments + @(
                    'forward',
                    '--threads', [string]$ForwardThreads,
                    '--limit', [string]$ForwardLimit,
                    '--delay', ('{0}ms' -f $ForwardDelayMilliseconds),
                    '--from', $batch.Path, '--to', $plan.Target, '--mode', $Mode
                )
                if ($DryRun) {
                    $tdlArguments += '--dry-run'
                }
                elseif ($Silent) {
                    $tdlArguments += '--silent'
                }

                $startInfo = New-Object System.Diagnostics.ProcessStartInfo
                $startInfo.FileName = $Tdl
                $startInfo.Arguments = Join-NativeArguments $tdlArguments
                $startInfo.UseShellExecute = $false
                $startInfo.CreateNoWindow = $true
                $startInfo.RedirectStandardOutput = $true
                $startInfo.RedirectStandardError = $true
                $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

                $process = New-Object System.Diagnostics.Process
                $process.StartInfo = $startInfo
                [void]$process.Start()
                $plan.NextIndex++

                # 9. 超时按「本次启动 + 预算」计算，重试的那次重新计时，避免两次共用一个预算。
                $deadline = if ($BatchTimeoutSeconds -gt 0) { (Get-Date).AddSeconds($BatchTimeoutSeconds) } else { [DateTime]::MaxValue }
                $running.Add([pscustomobject]@{
                        TargetIndex = $planIndex
                        Batch       = $batch
                        Process     = $process
                        OutTask     = $process.StandardOutput.ReadToEndAsync()
                        ErrTask     = $process.StandardError.ReadToEndAsync()
                        Deadline    = $deadline
                        # 2026-12-06 21:05:00 记录启动时刻：快速失败熔断要靠它判断"这一批是不是秒失败"。
                        StartedAt   = (Get-Date)
                    })

                Write-Output ("[{0}] 第 {1}/{2} 批开始：记录 {3}-{4}" -f $plan.Label, $batch.Index, $plan.Batches.Count, ($batch.Start + 1), ($batch.End + 1))
            }

            # 10. 进程集合每次变化都刷新 PID 文件：停止任务时 GUI 靠它一次性收干净所有并发子进程。
            if ($ActivePidPath) {
                $pidText = ($running.ToArray() | ForEach-Object { $_.Process.Id }) -join "`r`n"
                if ($pidText -ne $lastPidText) {
                    if ([string]::IsNullOrWhiteSpace($pidText)) {
                        Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
                    }
                    else {
                        Set-Content -LiteralPath $ActivePidPath -Value $pidText -Encoding UTF8
                    }
                    $lastPidText = $pidText
                }
            }

            # [坑] 这里必须用 ToArray() 而不是 @($running)：PowerShell 5.1/7.6 对
            #   List[object] 做数组包装会抛「参数类型不匹配」，任务在调用点静默终止
            #   （表现为台账停在第一批开始、永远跑不完）。ToArray() 语义等价且不依赖枚举器。
            foreach ($entry in $running.ToArray()) {
                $expired = ($BatchTimeoutSeconds -gt 0) -and ((Get-Date) -ge $entry.Deadline)
                if (-not $entry.Process.HasExited -and -not $expired) {
                    continue
                }

                $plan = $plans[$entry.TargetIndex]
                $batch = $entry.Batch
                $timedOut = $false
                $exitCode = -1

                if ($entry.Process.HasExited) {
                    $exitCode = $entry.Process.ExitCode
                }
                else {
                    $timedOut = $true
                    try { $entry.Process.Kill() } catch { }
                    try { [void]$entry.Process.WaitForExit(3000) } catch { }
                }

                # 11. 收尾读取：进程刚退出时 ReadToEndAsync 未必已完成，带截止时间等一次，避免丢掉最后的报错行。
                $rawLines = @()
                foreach ($streamTask in @($entry.OutTask, $entry.ErrTask)) {
                    if ($null -eq $streamTask) {
                        continue
                    }
                    try {
                        if ($streamTask.Wait(3000)) {
                            $rawLines += @(Split-ProcessTextLines $streamTask.Result)
                        }
                    }
                    catch {
                    }
                }
                try { $entry.Process.Dispose() } catch { }
                $running.Remove($entry)

                # 2026-12-06 21:05:00 授权失效优先判定：不可重试错误，必须立刻中止整个调度循环。
                #   旧逻辑把它当普通失败「跳过该批」，多目标下会并发空转（实测单目标空转 343 批、13.5 分钟）。
                if (Test-AuthExpiredSignal $rawLines) {
                    $authExpired = $true
                    Write-Output ("[{0}] [中止] 第 {1}/{2} 批（记录 {3}-{4}）：Telegram 登录态已失效，本轮立即停止。" -f $plan.Label, $batch.Index, $plan.Batches.Count, ($batch.Start + 1), ($batch.End + 1))
                    Write-Output '[中止] 登录态失效后重发只会继续报同样的错。请点「重新扫码登录」完成登录后，再勾选「跳过已转发」重新发起。'
                    # 收掉其余还在跑的并发进程，避免它们继续向 Telegram 发请求。
                    foreach ($pending in $running.ToArray()) {
                        try {
                            if (-not $pending.Process.HasExited) {
                                $pending.Process.Kill()
                            }
                        }
                        catch {
                        }
                        try { $pending.Process.Dispose() } catch { }
                    }
                    $running.Clear()
                    continue
                }

                # 2026-12-06 21:05:00 快速失败熔断：连续多批秒级失败即判定为系统性问题。
                $batchElapsedSeconds = if ($entry.StartedAt) { ((Get-Date) - $entry.StartedAt).TotalSeconds } else { 0 }
                if ($exitCode -ne 0 -and $batchElapsedSeconds -lt $fastFailureSeconds) {
                    $consecutiveFastFailures++
                }
                else {
                    $consecutiveFastFailures = 0
                }
                if ($consecutiveFastFailures -ge $maxConsecutiveFastFailures) {
                    $fastFailureAborted = $true
                    Write-Output ("[中止] 连续 {0} 批快速失败（每批均不足 {1} 秒），判定为系统性问题，本轮立即停止。" -f $consecutiveFastFailures, $fastFailureSeconds)
                    Write-Output '[中止] 请查看上方最后一条 tdl 错误输出定位根因；已成功转发的记录保留在历史中。'
                    foreach ($pending in $running.ToArray()) {
                        try {
                            if (-not $pending.Process.HasExited) {
                                $pending.Process.Kill()
                            }
                        }
                        catch {
                        }
                        try { $pending.Process.Dispose() } catch { }
                    }
                    $running.Clear()
                    continue
                }

                if ($timedOut -and -not $batch.Retried) {
                    $batch.Retried = $true
                    # 12. 判定为限流：先退避暂停让限流窗口过去，再重试同一条批。
                    #     Telegram 限流是账号级而非目标级的，因此暂停期间整个调度循环一起停，
                    #     否则其它并发目标会继续发请求，把刚等到的窗口又顶开。
                    $consecutiveTimeouts++
                    $backoffSeconds = Get-FloodWaitBackoffSeconds $consecutiveTimeouts $FloodWaitBaseSeconds $FloodWaitMaxSeconds
                    # 13. 重试同一条批：把该目标的游标退回一拍，同一目标串行，退回后仍会按原顺序重发这一批。
                    $plan.NextIndex--
                    $nextStartAt[$plan.Index] = (Get-Date).AddSeconds([Math]::Max(1, $DelaySeconds))
                    Write-Output ("[{0}] 第 {1}/{2} 批超过 {3} 秒未完成（连续第 {4} 批），判定为限流。" -f $plan.Label, $batch.Index, $plan.Batches.Count, $BatchTimeoutSeconds, $consecutiveTimeouts)
                    Wait-FloodBackoff $backoffSeconds ("第 {0}/{1} 批触发限流" -f $batch.Index, $plan.Batches.Count)
                    Write-Output ("[{0}] 第 {1}/{2} 批：限流窗口已过，重新执行当前批次（第 1/{3} 次重试）。" -f $plan.Label, $batch.Index, $plan.Batches.Count, $maxBatchTimeoutRetries)
                    continue
                }

                # 12.1 非超时失败但带限流信号：同样按限流处理，退避后重试该批而不是直接跳过。
                $floodSignal = Test-FloodWaitSignal $rawLines
                if ((-not $timedOut) -and $floodSignal -and (-not $batch.Retried) -and $exitCode -ne 0) {
                    $batch.Retried = $true
                    $consecutiveTimeouts++
                    $backoffSeconds = Get-FloodWaitBackoffSeconds $consecutiveTimeouts $FloodWaitBaseSeconds $FloodWaitMaxSeconds
                    $plan.NextIndex--
                    $nextStartAt[$plan.Index] = (Get-Date).AddSeconds([Math]::Max(1, $DelaySeconds))
                    Write-Output ("[{0}] 第 {1}/{2} 批报出限流错误（退出码 {3}，连续第 {4} 批）。" -f $plan.Label, $batch.Index, $plan.Batches.Count, $exitCode, $consecutiveTimeouts)
                    Wait-FloodBackoff $backoffSeconds ("第 {0}/{1} 批触发限流" -f $batch.Index, $plan.Batches.Count)
                    Write-Output ("[{0}] 第 {1}/{2} 批：限流窗口已过，重新执行当前批次（第 1/{3} 次重试）。" -f $plan.Label, $batch.Index, $plan.Batches.Count, $maxBatchTimeoutRetries)
                    continue
                }

                $completedBatches++
                $plan.Done++
                foreach ($line in (Select-ImportantTdlLines $rawLines)) {
                    Write-Output ("[{0}] {1}" -f $plan.Label, [string]$line)
                }

                if ($timedOut) {
                    $plan.SkippedBatch++
                    $plan.SkippedMessage += $batch.Chunk.Count
                    Write-Output ("[{0}] [跳过] 第 {1}/{2} 批（记录 {3}-{4}）：超过 {5} 秒未完成（重试 {6} 次）。本批不计入已转发历史。" -f $plan.Label, $batch.Index, $plan.Batches.Count, ($batch.Start + 1), ($batch.End + 1), $BatchTimeoutSeconds, $maxBatchTimeoutRetries)
                }
                elseif ($exitCode -ne 0) {
                    $plan.SkippedBatch++
                    $plan.SkippedMessage += $batch.Chunk.Count
                    Write-Output ("[{0}] [跳过] 第 {1}/{2} 批（记录 {3}-{4}）：退出码 {5}，tdl 报错。本批未写入历史。" -f $plan.Label, $batch.Index, $plan.Batches.Count, ($batch.Start + 1), ($batch.End + 1), $exitCode)
                }
                else {
                    if (-not $DryRun) {
                        foreach ($message in $batch.Chunk) {
                            $plan.HistoryIds[[string]$message.id] = $true
                        }
                        $history[$plan.HistoryKey] = @($plan.HistoryIds.Keys)
                        Save-ForwardHistoryFile $history $historyPath
                        $plan.SuccessCount += $batch.Chunk.Count
                    }
                    # 2026-12-06 本批成功：连续超时计数清零，退避随之复位。
                    $consecutiveTimeouts = 0
                    Write-Output ("[{0}] 第 {1}/{2} 批完成：记录 {3}-{4}" -f $plan.Label, $batch.Index, $plan.Batches.Count, ($batch.Start + 1), ($batch.End + 1))
                }

                # 13. 节奏：批次之间按「批次间隔秒」等待；跨过分段边界时改用「段间休息」这个更大的值。
                #     2026-12-06 修正：原判定用「批数取模」，每段批数 = 段容量/批大小，
                #     批越小段越大，休息间隔被拉到几十分钟一次，等于没有休息。
                #     现在同时按累计时长判定：距离上次休息超过段间隔时长就休息，不再只依赖批数。
                $pauseSeconds = [int]$DelaySeconds
                $segmentBatches = if ($SegmentSize -gt 0 -and $BatchSize -gt 0) { [Math]::Max(1, [int][Math]::Ceiling($SegmentSize / $BatchSize)) } else { 0 }
                $segmentRestSeconds = [int]$SegmentDelaySeconds
                $batchBoundaryReached = ($segmentBatches -gt 0) -and (($plan.Done % $segmentBatches) -eq 0)
                $timeBoundaryReached = $false
                if ($segmentRestSeconds -gt 0) {
                    if (-not $plan.LastRestAt) {
                        $plan.LastRestAt = Get-Date
                    }
                    $sinceLastRest = ((Get-Date) - $plan.LastRestAt).TotalSeconds
                    if ($sinceLastRest -ge $segmentRestSeconds) {
                        $timeBoundaryReached = $true
                    }
                }
                if (($batchBoundaryReached -or $timeBoundaryReached) -and $segmentRestSeconds -gt 0) {
                    $pauseSeconds = [Math]::Max($pauseSeconds, $segmentRestSeconds)
                    $plan.LastRestAt = Get-Date
                    $restTrigger = if ($timeBoundaryReached) { '按时长' } else { '按批数' }
                    Write-Output ("[{0}] 已完成 {1} 批（{2}触发），按分段节奏休息 {3} 秒。" -f $plan.Label, $plan.Done, $restTrigger, $SegmentDelaySeconds)
                }
                $nextStartAt[$plan.Index] = (Get-Date).AddSeconds([Math]::Max(0, $pauseSeconds))
            }

            if ($completedBatches -lt $allBatchCount) {
                Start-Sleep -Milliseconds $pollMilliseconds
            }
        }

        if ($ActivePidPath) {
            Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
        }

        # 14. 汇总：每个目标单独报成功/跳过，任何缺口都必须显式说出来。
        $totalSuccess = 0
        $skippedTargets = 0
        foreach ($plan in $plans) {
            $totalSuccess += $plan.SuccessCount
            if ($plan.SkippedBatch -gt 0) {
                $skippedTargets++
            }
            Write-Output ("[{0}] 结果：成功 {1} 条；跳过 {2} 批共 {3} 条" -f $plan.Label, $plan.SuccessCount, $plan.SkippedBatch, $plan.SkippedMessage)
        }

        if ($authExpired) {
            Write-Output '多目标转发中止：Telegram 登录态已失效。已成功转发的记录保留在历史中，重新登录后勾选「跳过已转发」即可继续。'
        }
        elseif ($fastFailureAborted) {
            Write-Output '多目标转发中止：连续快速失败，已判定为系统性问题。已成功转发的记录保留在历史中。'
        }
        elseif ($DryRun) {
            Write-Output ("试转发完成，没有发送任何消息：目标 {0} 个，批次 {1} 个。" -f $plans.Count, $allBatchCount)
            return
        }
        Write-Output ("多目标转发结束：目标 {0} 个，成功 {1} 条，跳过目标 {2} 个。" -f $plans.Count, $totalSuccess, $skippedTargets)
        if ($skippedTargets -gt 0) {
            Write-Output '跳过批次未写入转发历史，稍后可用「跳过已转发」重新发起，只会补发未成功的记录。'
            # 15. 非零退出码标记「部分完成」，GUI 据此提示有缺口，而不是显示一句「完成」。
            [Environment]::Exit(2)
        }
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'tdl Telegram 消息批量转发助手'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(1280, 820)
$form.MinimumSize = New-Object System.Drawing.Size(1180, 700)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

$mainPanel = New-Object System.Windows.Forms.TableLayoutPanel
$mainPanel.Dock = 'Fill'
$mainPanel.RowCount = 5
$mainPanel.ColumnCount = 1
$mainPanel.Padding = New-Object System.Windows.Forms.Padding(12)
$mainPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 132))) | Out-Null
$mainPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 118))) | Out-Null
# 1. 转发分组加高到 200：新增「多目标转发」按钮后按钮要排两行，168 会把第二行挤出分组。
$mainPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 200))) | Out-Null
$mainPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100))) | Out-Null
$mainPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 34))) | Out-Null
$form.Controls.Add($mainPanel)

$basicGroup = New-Object System.Windows.Forms.GroupBox
$basicGroup.Text = '基础操作'
$basicGroup.Dock = 'Fill'
$mainPanel.Controls.Add($basicGroup, 0, 0)

$loginButton = New-Object System.Windows.Forms.Button
$loginButton.Text = '扫码登录'
$loginButton.SetBounds(16, 26, 110, 32)
$basicGroup.Controls.Add($loginButton)

$listChatsButton = New-Object System.Windows.Forms.Button
$listChatsButton.Text = '刷新聊天'
$listChatsButton.SetBounds(126, 26, 110, 32)
$basicGroup.Controls.Add($listChatsButton)

$chatListButton = New-Object System.Windows.Forms.Button
$chatListButton.Text = '查看聊天列表（0 条）'
$chatListButton.SetBounds(270, 26, 180, 32)
$basicGroup.Controls.Add($chatListButton)

$newChannelButton = New-Object System.Windows.Forms.Button
$newChannelButton.Text = '新增频道'
$newChannelButton.SetBounds(456, 26, 100, 32)
$basicGroup.Controls.Add($newChannelButton)

# 1. 批量设管理员：新建按钮放在「新增频道」右侧；同时把代理标签与输入框整体右移，
#    原先 proxyLabel(480) 与 newChannelButton(456-556) 坐标重叠，标签盖在按钮上。
$batchAdminButton = New-Object System.Windows.Forms.Button
$batchAdminButton.Text = '批量设管理员'
$batchAdminButton.SetBounds(562, 26, 120, 32)
$basicGroup.Controls.Add($batchAdminButton)

$openDataButton = New-Object System.Windows.Forms.Button
$openDataButton.Text = '打开数据目录'
$openDataButton.SetBounds(376, 26, 110, 32)
$openDataButton.Visible = $false
$basicGroup.Controls.Add($openDataButton)

$cliButton = New-Object System.Windows.Forms.Button
$cliButton.Text = '打开命令行菜单'
$cliButton.SetBounds(496, 26, 120, 32)
$cliButton.Visible = $false
$basicGroup.Controls.Add($cliButton)

$proxyLabel = New-Object System.Windows.Forms.Label
$proxyLabel.Text = '代理地址'
$proxyLabel.SetBounds(700, 32, 70, 22)
$basicGroup.Controls.Add($proxyLabel)

$proxyBox = New-Object System.Windows.Forms.TextBox
$proxyBox.SetBounds(766, 30, 240, 24)
$basicGroup.Controls.Add($proxyBox)

$loginStateLabel = New-Object System.Windows.Forms.Label
$loginStateLabel.AutoEllipsis = $true
$loginStateLabel.SetBounds(16, 60, 874, 18)
$basicGroup.Controls.Add($loginStateLabel)

$exportRecordLabel = New-Object System.Windows.Forms.Label
$exportRecordLabel.Text = '转发内容'
$exportRecordLabel.SetBounds(16, 82, 90, 22)
$basicGroup.Controls.Add($exportRecordLabel)

$exportRecordBox = New-Object System.Windows.Forms.ComboBox
$exportRecordBox.DropDownStyle = 'DropDownList'
$exportRecordBox.SetBounds(106, 80, 690, 24)
$exportRecordBox.Add_SelectedIndexChanged({
    $record = Get-SelectedExportRecord
    if ($record) {
        $exportPathBox.Text = $record.Path
        if ($totalBox) {
            $count = Get-SelectedExportTotalCount
            $totalBox.Value = [Math]::Max(1, [Math]::Min([int]$totalBox.Maximum, [int]$count))
        }
    }
})
$basicGroup.Controls.Add($exportRecordBox)

$exportRecordButton = New-Object System.Windows.Forms.Button
$exportRecordButton.Text = '查看导出记录'
$exportRecordButton.SetBounds(680, 78, 116, 28)
$exportRecordButton.Visible = $false
$basicGroup.Controls.Add($exportRecordButton)

$clearExportButton = New-Object System.Windows.Forms.Button
$clearExportButton.Text = '清空导出'
$clearExportButton.SetBounds(810, 78, 80, 28)
$basicGroup.Controls.Add($clearExportButton)

$exportPathLabel = New-Object System.Windows.Forms.Label
$exportPathLabel.Text = '导出的 JSON'
$exportPathLabel.SetBounds(16, 108, 90, 22)
$exportPathLabel.Visible = $false
$basicGroup.Controls.Add($exportPathLabel)

$exportPathBox = New-Object System.Windows.Forms.TextBox
$exportPathBox.SetBounds(106, 106, 690, 24)
$exportPathBox.Text = Get-DefaultExportPath
$exportPathBox.Visible = $false
$basicGroup.Controls.Add($exportPathBox)

$browseExportButton = New-Object System.Windows.Forms.Button
$browseExportButton.Text = '浏览'
$browseExportButton.SetBounds(810, 104, 80, 28)
$browseExportButton.Visible = $false
$basicGroup.Controls.Add($browseExportButton)

$exportGroup = New-Object System.Windows.Forms.GroupBox
$exportGroup.Text = '导出消息'
$exportGroup.Dock = 'Fill'
$mainPanel.Controls.Add($exportGroup, 0, 1)

$exportTypeButton = New-Object System.Windows.Forms.Button
$exportTypeButton.Text = '类型：全部类型'
$exportTypeButton.SetBounds(790, 65, 140, 30)
$exportGroup.Controls.Add($exportTypeButton)

$exportTimeRangeToolTip = New-Object System.Windows.Forms.ToolTip

$savedNameLabel = New-Object System.Windows.Forms.Label
$savedNameLabel.Text = '收藏夹'
$savedNameLabel.SetBounds(16, 28, 80, 22)
$exportGroup.Controls.Add($savedNameLabel)

$savedNameBox = New-Object System.Windows.Forms.TextBox
$savedNameBox.SetBounds(106, 26, 180, 24)
$savedNameBox.Text = 'saved-messages.json'
$savedNameBox.Visible = $false
$exportGroup.Controls.Add($savedNameBox)

$savedModeBox = New-Object System.Windows.Forms.ComboBox
$savedModeBox.DropDownStyle = 'DropDownList'
$savedModeBox.Items.AddRange(@('导出全部消息', '只导出最近 N 条', '按日期时间范围'))
$savedModeBox.SelectedIndex = 1
$savedModeBox.SetBounds(106, 26, 150, 24)
$savedModeBox.Add_SelectedIndexChanged({ Update-ExportModeControls })
$exportGroup.Controls.Add($savedModeBox)

$savedLatestCountBox = New-Object System.Windows.Forms.NumericUpDown
$savedLatestCountBox.Minimum = 1
$savedLatestCountBox.Maximum = 1000000
$savedLatestCountBox.Value = 1000
$savedLatestCountBox.SetBounds(266, 26, 90, 24)
$exportGroup.Controls.Add($savedLatestCountBox)

$savedRangeButton = New-Object System.Windows.Forms.Button
$savedRangeButton.Text = '日期范围'
$savedRangeButton.SetBounds(266, 24, 90, 30)
$savedRangeButton.Visible = $false
$exportGroup.Controls.Add($savedRangeButton)

$exportSavedButton = New-Object System.Windows.Forms.Button
$exportSavedButton.Text = '导出收藏夹'
$exportSavedButton.SetBounds(370, 24, 110, 30)
$exportGroup.Controls.Add($exportSavedButton)

$sourceLabel = New-Object System.Windows.Forms.Label
$sourceLabel.Text = '普通群组/频道'
$sourceLabel.SetBounds(16, 70, 100, 22)
$exportGroup.Controls.Add($sourceLabel)

$sourceBox = New-Object System.Windows.Forms.ComboBox
$sourceBox.DropDownStyle = 'DropDown'
$sourceBox.AutoCompleteMode = 'None'
$sourceBox.AutoCompleteSource = 'None'
$sourceBox.MaxDropDownItems = 12
$sourceBox.SetBounds(116, 68, 260, 24)
$sourceBox.Add_TextChanged({
    # 1. 粘贴链接时先换成带 ID 的下拉项，命中后不必再刷新过滤。
    if (Update-ChatComboFromPaste $sourceBox) { return }
    Update-ChatComboSearch $sourceBox -Expand
})
$sourceBox.Add_Enter({ Update-ChatComboSearch $sourceBox })
# 2. 在别处点一下就自动在线解析：用户不必知道「要按回车」才能补上列表里没有的频道。
$sourceBox.Add_Leave({ Invoke-ChatComboAutoResolve $sourceBox })
# 2. 本地列表里没有的频道（tdl chat ls 是分页的），回车直接发起在线解析，不用先去导出一遍试错。
$sourceBox.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
        $e.SuppressKeyPress = $true
        Start-ChannelResolve $sourceBox.Text $sourceBox
    }
})
$exportGroup.Controls.Add($sourceBox)

$chatNameLabel = New-Object System.Windows.Forms.Label
$chatNameLabel.Text = '输出文件名'
$chatNameLabel.SetBounds(370, 70, 80, 22)
$chatNameLabel.Visible = $false
$exportGroup.Controls.Add($chatNameLabel)

$chatNameBox = New-Object System.Windows.Forms.TextBox
$chatNameBox.SetBounds(450, 68, 160, 24)
$chatNameBox.Text = 'source-chat.json'
$chatNameBox.Visible = $false
$exportGroup.Controls.Add($chatNameBox)

$exportModeBox = New-Object System.Windows.Forms.ComboBox
$exportModeBox.DropDownStyle = 'DropDownList'
$exportModeBox.Items.AddRange(@('导出全部消息', '只导出最近 N 条', '按日期时间范围'))
$exportModeBox.SelectedIndex = 1
$exportModeBox.SetBounds(392, 68, 150, 24)
$exportModeBox.Add_SelectedIndexChanged({ Update-ExportModeControls })
$exportGroup.Controls.Add($exportModeBox)

$latestCountBox = New-Object System.Windows.Forms.NumericUpDown
$latestCountBox.Minimum = 1
$latestCountBox.Maximum = 1000000
$latestCountBox.Value = 1000
$latestCountBox.SetBounds(552, 68, 90, 24)
$exportGroup.Controls.Add($latestCountBox)

$chatRangeButton = New-Object System.Windows.Forms.Button
$chatRangeButton.Text = '日期范围'
$chatRangeButton.SetBounds(552, 65, 90, 30)
$chatRangeButton.Visible = $false
$exportGroup.Controls.Add($chatRangeButton)

$exportChatButton = New-Object System.Windows.Forms.Button
$exportChatButton.Text = '导出群组/频道'
$exportChatButton.SetBounds(656, 65, 120, 30)
$exportGroup.Controls.Add($exportChatButton)

$forwardGroup = New-Object System.Windows.Forms.GroupBox
$forwardGroup.Text = '转发控制'
$forwardGroup.Dock = 'Fill'
$mainPanel.Controls.Add($forwardGroup, 0, 2)

$targetLabel = New-Object System.Windows.Forms.Label
$targetLabel.Text = '目标群组/频道'
$targetLabel.SetBounds(16, 30, 100, 22)
$forwardGroup.Controls.Add($targetLabel)

$targetBox = New-Object System.Windows.Forms.ComboBox
$targetBox.DropDownStyle = 'DropDown'
$targetBox.AutoCompleteMode = 'None'
$targetBox.AutoCompleteSource = 'None'
$targetBox.MaxDropDownItems = 12
$targetBox.SetBounds(116, 28, 260, 24)
$targetBox.Add_TextChanged({
    # 1. 粘贴链接时先换成带 ID 的下拉项，命中后不必再刷新过滤。
    if (Update-ChatComboFromPaste $targetBox) { return }
    Update-ChatComboSearch $targetBox -Expand
})
$targetBox.Add_Enter({ Update-ChatComboSearch $targetBox })
# 2. 目标频道同样支持回车在线解析：未加入前也能拿到 ID 并补进聊天列表。
$targetBox.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
        $e.SuppressKeyPress = $true
        Start-ChannelResolve $targetBox.Text $targetBox
    }
})
# 3. 失焦即自动在线解析，与源频道行为一致。
$targetBox.Add_Leave({ Invoke-ChatComboAutoResolve $targetBox })
$forwardGroup.Controls.Add($targetBox)

$modeLabel = New-Object System.Windows.Forms.Label
$modeLabel.Text = '转发模式'
$modeLabel.SetBounds(392, 30, 70, 22)
$forwardGroup.Controls.Add($modeLabel)

$modeBox = New-Object System.Windows.Forms.ComboBox
$modeBox.DropDownStyle = 'DropDownList'
$modeBox.Items.AddRange(@('保留来源', '复制内容'))
# 1. 默认「复制内容」（clone）：副本不带原频道转发头，避免目标频道里每条都挂着来源链接。
$modeBox.SelectedIndex = 1
$modeBox.SetBounds(462, 28, 90, 24)
$forwardGroup.Controls.Add($modeBox)

$silentCheck = New-Object System.Windows.Forms.CheckBox
$silentCheck.Text = '静默发送'
$silentCheck.SetBounds(570, 29, 90, 22)
$silentCheck.Visible = $false
$forwardGroup.Controls.Add($silentCheck)

$dryRunButton = New-Object System.Windows.Forms.Button
$dryRunButton.Text = '试转发'
$dryRunButton.SetBounds(680, 24, 100, 30)
$dryRunButton.Visible = $false
$forwardGroup.Controls.Add($dryRunButton)

$forwardButton = New-Object System.Windows.Forms.Button
$forwardButton.Text = '正式转发'
$forwardButton.SetBounds(790, 24, 100, 30)
$forwardButton.Visible = $false
$forwardGroup.Controls.Add($forwardButton)

$totalLabel = New-Object System.Windows.Forms.Label
$totalLabel.Text = '本次条数'
$totalLabel.SetBounds(16, 76, 70, 22)
$totalLabel.Visible = $false
$forwardGroup.Controls.Add($totalLabel)

$totalBox = New-Object System.Windows.Forms.NumericUpDown
$totalBox.Minimum = 1
$totalBox.Maximum = 1000000
$totalBox.Value = 1000
$totalBox.SetBounds(86, 74, 90, 24)
$totalBox.Visible = $false
$forwardGroup.Controls.Add($totalBox)

$batchLabel = New-Object System.Windows.Forms.Label
$batchLabel.Text = '每批条数'
$batchLabel.SetBounds(16, 76, 70, 22)
$forwardGroup.Controls.Add($batchLabel)

$batchSizeBox = New-Object System.Windows.Forms.NumericUpDown
$batchSizeBox.Minimum = 1
$batchSizeBox.Maximum = 10000
# 2026-12-06 每批条数默认 5 -> 3 -> 2：实测 5 条/批已触发 Telegram 限流（连续 12 批超时卡死），3 条/批仍有触发，进一步降到 2。
$batchSizeBox.Value = 2
$batchSizeBox.SetBounds(86, 74, 80, 24)
$forwardGroup.Controls.Add($batchSizeBox)

$delayLabel = New-Object System.Windows.Forms.Label
$delayLabel.Text = '批次间隔秒'
$delayLabel.SetBounds(190, 76, 80, 22)
$forwardGroup.Controls.Add($delayLabel)

$delayBox = New-Object System.Windows.Forms.NumericUpDown
$delayBox.Minimum = 0
$delayBox.Maximum = 3600
$delayBox.Value = 1
$delayBox.SetBounds(270, 74, 80, 24)
$forwardGroup.Controls.Add($delayBox)

$skipHistoryCheck = New-Object System.Windows.Forms.CheckBox
$skipHistoryCheck.Text = '跳过已转发'
$skipHistoryCheck.Checked = $true
$skipHistoryCheck.SetBounds(376, 75, 100, 22)
$forwardGroup.Controls.Add($skipHistoryCheck)

# 1. 超时可配置：四个输入框在「转发控制」第二行的独立小分组内，2×2 排布。
# 最近修改时间 2026-12-03 00:30:00 原先挤在第一行右侧、超出窗体宽度导致看不全，改为独占一行并放大窗体。
# 2026-12-04 23:30:00 单行排布时「转发单批超时(秒)」「导出单段超时(秒)」被截断成两行只剩「秒)」，
#   且「保存超时」按钮与第 4 个输入框坐标重叠被完全遮住；改为 2×2、标签与输入框同列对齐。
$timeoutGroup = New-Object System.Windows.Forms.GroupBox
# 1. 标题只留"超时配置"：整句提示会让标题文字压到第一行标签上（截图里两行字叠在一起）。
#    原来括号里的说明改成组内独立标签，位置在第二行输入框下方。
$timeoutGroup.Text = '超时配置'
$timeoutGroup.SetBounds(506, 58, 640, 100)
$forwardGroup.Controls.Add($timeoutGroup)

$timeoutHint = New-Object System.Windows.Forms.Label
$timeoutHint.Text = '0 表示不限；改完点「保存超时」生效，任务运行中不可改'
$timeoutHint.SetBounds(10, 72, 616, 16)
$timeoutGroup.Controls.Add($timeoutHint)

$timeoutLabels = @()
$timeoutBoxes = @{}
# X 为列起点：标签与下方的输入框共用同一 X，标签宽度按最长文案留足，输入框另给 68 像素。
$timeoutLayout = @(
    @{ Key = 'BatchTimeoutSeconds'; LabelX = 10;  LabelW = 130; BoxX = 142; Y = 16 },
    @{ Key = 'StallTimeoutSeconds'; LabelX = 224; LabelW = 110; BoxX = 336; Y = 16 },
    @{ Key = 'SegmentMaxSeconds';   LabelX = 10;  LabelW = 130; BoxX = 142; Y = 46 },
    @{ Key = 'SegmentMaxMessages';  LabelX = 224; LabelW = 110; BoxX = 336; Y = 46 }
)
$definitions = Get-TimeoutSettingDefinitions
foreach ($item in $timeoutLayout) {
    $definition = $definitions[$item.Key]
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $definition.Label
    $label.SetBounds($item.LabelX, $item.Y, $item.LabelW, 20)
    $timeoutGroup.Controls.Add($label)
    $timeoutLabels += $label

    $box = New-Object System.Windows.Forms.NumericUpDown
    $box.Minimum = [int]$definition.Min
    $box.Maximum = [int]$definition.Max
    # 输入框与标签同列，纵向错开 2 像素让文字基线看起来对齐。
    $box.SetBounds($item.BoxX, ($item.Y - 2), 68, 24)
    $timeoutGroup.Controls.Add($box)
    $timeoutBoxes[$item.Key] = $box
}

$saveTimeoutsButton = New-Object System.Windows.Forms.Button
$saveTimeoutsButton.Text = '保存超时'
$saveTimeoutsButton.SetBounds(430, 42, 88, 26)
$timeoutGroup.Controls.Add($saveTimeoutsButton)

$saveTimeoutsButton.Add_Click({
    # 1. 任务运行中改超时会让当前进程的判定逻辑前后不一致，直接拒绝并提示。
    if ($script:CurrentJob) {
        [System.Windows.Forms.MessageBox]::Show('任务运行中不能修改超时，请先停止当前任务。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    $definitions = Get-TimeoutSettingDefinitions
    $values = @{}
    foreach ($key in $timeoutBoxes.Keys) {
        $values[$key] = [int]$timeoutBoxes[$key].Value
    }

    # 2. 统一走 Apply-TimeoutValues 做范围钳制并落盘，界面与运行期共用同一份校验。
    Apply-TimeoutValues $values $true
    & $applyTimeoutsToUi
    Add-Log ("超时配置已保存：{0}" -f (Format-TimeoutSummary))
})

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-12-02 23:30:00 用配置值回填界面控件，启动与保存后都走这一条路径，避免两处赋值漂移。
$applyTimeoutsToUi = {
    if (-not $timeoutBoxes -or $timeoutBoxes.Count -eq 0) {
        return
    }
    $current = @{
        'BatchTimeoutSeconds' = $script:TdlBatchTimeoutSeconds
        'StallTimeoutSeconds' = $script:JobStallTimeoutSeconds
        'SegmentMaxSeconds'   = $script:ExportSegmentMaxSeconds
        'SegmentMaxMessages'  = $script:ExportSegmentMaxMessages
    }
    foreach ($key in $timeoutBoxes.Keys) {
        $value = [decimal]$current[$key]
        $box = $timeoutBoxes[$key]
        if ($value -lt $box.Minimum) { $value = $box.Minimum }
        if ($value -gt $box.Maximum) { $value = $box.Maximum }
        $box.Value = $value
    }
}

$clearHistoryButton = New-Object System.Windows.Forms.Button
$clearHistoryButton.Text = '清空历史'
# 1. 原坐标 (506,70) 落在「超时配置」分组 (506,58,640,100) 内部，控件被完全遮挡；
#    这里与其它操作按钮并排放在同一行，右边界 496 保持在分组左边之外。
# 2026-12-06 16:40:00 新增「多目标转发」按钮后按钮改成两行排布，清空/清空历史下移到第二行。
$clearHistoryButton.SetBounds(126, 142, 100, 30)
$forwardGroup.Controls.Add($clearHistoryButton)

$reverseCheck = New-Object System.Windows.Forms.CheckBox
$reverseCheck.Text = '先反转顺序'
$reverseCheck.SetBounds(742, 75, 100, 22)
$reverseCheck.Visible = $false
$forwardGroup.Controls.Add($reverseCheck)

$batchDryRunCheck = New-Object System.Windows.Forms.CheckBox
$batchDryRunCheck.Text = '分批先试转发'
$batchDryRunCheck.Checked = $false
$batchDryRunCheck.SetBounds(16, 110, 120, 22)
$batchDryRunCheck.Visible = $false
$forwardGroup.Controls.Add($batchDryRunCheck)

$batchForwardButton = New-Object System.Windows.Forms.Button
$batchForwardButton.Text = '开始正式转发'
$batchForwardButton.SetBounds(16, 106, 150, 30)
$forwardGroup.Controls.Add($batchForwardButton)

# 1. 多目标转发：一份 JSON 同时发往多个目标，单目标入口保持不变，避免既有流程被拆开。
$multiTargetButton = New-Object System.Windows.Forms.Button
$multiTargetButton.Text = '多目标转发'
$multiTargetButton.SetBounds(176, 106, 130, 30)
$forwardGroup.Controls.Add($multiTargetButton)

$clearLogButton = New-Object System.Windows.Forms.Button
$clearLogButton.Text = '清空日志'
$clearLogButton.SetBounds(16, 142, 100, 30)
$forwardGroup.Controls.Add($clearLogButton)

$stopJobButton = New-Object System.Windows.Forms.Button
$stopJobButton.Text = '停止转发'
$stopJobButton.SetBounds(316, 106, 100, 30)
$stopJobButton.Enabled = $false
$forwardGroup.Controls.Add($stopJobButton)

$logBox = New-Object System.Windows.Forms.TextBox
$logBox.Multiline = $true
$logBox.ScrollBars = 'Both'
$logBox.ReadOnly = $true
$logBox.WordWrap = $false
$logBox.Dock = 'Fill'
$mainPanel.Controls.Add($logBox, 0, 3)

$statusPanel = New-Object System.Windows.Forms.Panel
$statusPanel.Dock = 'Fill'
$mainPanel.Controls.Add($statusPanel, 0, 4)

$statusLabel = New-Object System.Windows.Forms.Label
$statusLabel.Text = '空闲'
$statusLabel.SetBounds(0, 8, 500, 22)
$statusPanel.Controls.Add($statusLabel)

$progressBar = New-Object System.Windows.Forms.ProgressBar
$progressBar.SetBounds(690, 7, 250, 18)
$statusPanel.Controls.Add($progressBar)

$script:CurrentJob = $null
$script:CurrentJobName = ''
$script:CurrentJobOutputCount = 0
$script:CurrentJobLastOutputAt = $null
$script:LoginProcess = $null
$script:LoginQrPath = ''
$script:LoginQrShown = $false
$script:LoginStartedAt = $null
$script:LoginQrForm = $null
$script:LoginQrPicture = $null
$script:ChatListForm = $null
$script:ChatListView = $null
$script:ChatListPathLabel = $null
$script:ChatComboRows = @()
$script:ExportTypeFilters = @()
$script:ChatComboUpdating = $false
# 1. 按控件句柄记录上一次文本，用于区分"粘贴/整段替换"与逐字输入、删除。
$script:ChatComboLastText = @{}
$script:ExportRecords = @()
$script:PendingExportRecord = $null
$script:SavedExportRangeStart = (Get-Date).Date.AddDays(-7)
$script:SavedExportRangeEnd = Get-Date
$script:ChatExportRangeStart = (Get-Date).Date.AddDays(-7)
$script:ChatExportRangeEnd = Get-Date
$tdlJobScript = New-TdlJobScript
$batchForwardJobScript = New-BatchForwardJobScript
# 2026-12-06 23:15 修复多目标转发点击即崩：原代码只初始化了上面两个作业脚本，
#   $multiTargetForwardJobScript 从未赋值，Start-GuiJob 收到 null ScriptBlock，
#   报「无法将参数绑定到参数 ScriptBlock，因为该参数是空值」。
$multiTargetForwardJobScript = New-MultiTargetForwardJobScript

$loginTimer = New-Object System.Windows.Forms.Timer
$loginTimer.Interval = 800
$loginTimer.Add_Tick({
    if (-not $script:LoginProcess) {
        $loginTimer.Stop()
        return
    }

    if (-not $script:LoginQrShown -and (Test-Path -LiteralPath $script:LoginQrPath)) {
        $script:LoginQrShown = $true
        Show-LoginQrDialog
    }

    if (-not $script:LoginQrShown -and $script:LoginStartedAt -and ((Get-Date) - $script:LoginStartedAt).TotalSeconds -gt 45) {
        $script:LoginQrShown = $true
        Add-Log '45 秒内没有生成二维码，请检查代理地址是否可用。'
        [System.Windows.Forms.MessageBox]::Show('45 秒内没有生成二维码。请填写可用代理地址，例如 socks5://127.0.0.1:7890，然后重新点击扫码登录。', '二维码未生成', 'OK', 'Warning') | Out-Null
    }

    if ($script:LoginProcess.HasExited) {
        $loginTimer.Stop()
        if ($script:LoginProcess.ExitCode -eq 0) {
            Add-Log '扫码登录完成。'
            Close-LoginQrDialog
            Update-LoginStateUi
        }
        else {
            Add-Log "扫码登录结束，退出码：$($script:LoginProcess.ExitCode)"
            Update-LoginStateUi
        }
        $script:LoginProcess.Dispose()
        $script:LoginProcess = $null
    }
})

$jobTimer = New-Object System.Windows.Forms.Timer
$jobTimer.Interval = 600
$jobTimer.Add_Tick({
    if (-not $script:CurrentJob) {
        return
    }

    $errors = @()
    $allOutput = @(Receive-Job -Job $script:CurrentJob -Keep -ErrorAction SilentlyContinue -ErrorVariable errors)
    # 1. Start-Job 输出流会保留历史内容，这里只追加本次尚未显示的新行。
    if ($allOutput.Count -gt $script:CurrentJobOutputCount) {
        $output = @($allOutput[$script:CurrentJobOutputCount..($allOutput.Count - 1)])
        $script:CurrentJobOutputCount = $allOutput.Count
    }
    else {
        $output = @()
    }
    foreach ($line in $output) {
        $lineText = $line.ToString()
        # 1. 后台任务把 tdl 进度包成 §PROGRESS§{json}，这里只更新状态栏，不写进日志正文。
        if ($lineText.StartsWith('§PROGRESS§')) {
            try {
                $progress = $lineText.Substring('§PROGRESS§'.Length) | ConvertFrom-Json
            }
            catch {
                continue
            }
            Update-ExportProgressUi -Progress $progress
            continue
        }
        # 2. 频道在线解析结果由后台任务标记回传，交给 UI 线程写入 chats.txt 后刷新下拉。
        if ($lineText.StartsWith('__RESOLVED__')) {
            Save-ResolvedChatRow ($lineText.Substring('__RESOLVED__'.Length))
            continue
        }
        Add-Log $lineText
    }
    if ($output.Count -gt 0) {
        $script:CurrentJobLastOutputAt = Get-Date
    }

    $isForwardJob = $script:CurrentJobName -in @('试转发', '正式转发', '分批转发')
    $isExportJob = $script:CurrentJobName -in @('导出收藏夹', '导出指定聊天')
    # 1. 转发任务内部已有单批超时重试，外层不能再因为暂时无输出把整轮转发停掉。
    # 2. 导出改为按段落盘并实时回传进度，超时由分段逻辑按段接管，外层不再整轮强杀。
    # 3. 查频道要等 tgm 建连 + resolveUsername，输出本来就稀疏，不能被静默超时误杀。
    $isLookupJob = $script:CurrentJobName -like '查频道*'
    if ((-not $isForwardJob) -and (-not $isExportJob) -and (-not $isLookupJob) -and $script:CurrentJobLastOutputAt -and ((Get-Date) - $script:CurrentJobLastOutputAt).TotalSeconds -gt $script:JobStallTimeoutSeconds) {
        Add-Log "任务超过 $script:JobStallTimeoutSeconds 秒没有新输出，已自动停止。可稍后重试，勾选'跳过已转发'会继续剩余记录。"
        Stop-CurrentJob
        return
    }

    if ($script:CurrentJob.State -in @('Completed', 'Failed', 'Stopped')) {
        $jobTimer.Stop()
        $finishedJobName = $script:CurrentJobName
        $remaining = @(Receive-Job -Job $script:CurrentJob -ErrorAction SilentlyContinue -ErrorVariable errors)
        # 2. 任务收尾时再次按游标过滤，避免完成瞬间重复打印同一批日志。
        if ($remaining.Count -gt $script:CurrentJobOutputCount) {
            $remaining = @($remaining[$script:CurrentJobOutputCount..($remaining.Count - 1)])
        }
        else {
            $remaining = @()
        }
        $hasSkippedBatch = $false
        # 1. 导出分段超时跳过与转发批次跳过要分开提示：两者的补救动作不同。
        $hasSkippedSegment = $false
        # 2026-12-06 21:05:00 登录态失效/快速失败熔断属于「中止」，补救动作与「跳过批次」完全不同：
        #   跳过只需补发，中止必须先重新登录或排查环境，因此单独识别并提示。
        $hasAuthExpired = $false
        $hasFastFailureAborted = $false
        foreach ($line in $remaining) {
            $lineText = $line.ToString()
            if ($lineText.StartsWith('§PROGRESS§')) {
                try {
                    $progress = $lineText.Substring('§PROGRESS§'.Length) | ConvertFrom-Json
                }
                catch {
                    continue
                }
                Update-ExportProgressUi -Progress $progress
                continue
            }
            # 1. 跳过批次不代表整轮失败，但必须显式提示，避免看到「完成：分批转发」就以为全部发完了。
            #    多目标转发的行以「[目标N] [跳过]」开头，因此改用包含匹配而不是前缀匹配。
            if ($lineText.Contains('[跳过]')) {
                $hasSkippedBatch = $true
                if ($lineText.Contains('[跳过] 分段')) {
                    $hasSkippedSegment = $true
                }
            }
            if ($lineText.Contains('[中止]')) {
                if ($lineText.Contains('登录态已失效')) {
                    $hasAuthExpired = $true
                }
                else {
                    $hasFastFailureAborted = $true
                }
            }
            Add-Log $lineText
        }
        foreach ($err in $errors) {
            Add-Log "错误：$($err.Exception.Message)"
        }
            if ($script:CurrentJob.State -eq 'Completed') {
            if ($hasAuthExpired) {
                Add-Log "任务已中止：Telegram 登录态失效，请点「扫码登录」重新登录后重试：$script:CurrentJobName。已成功转发的记录保留在历史中。"
            }
            elseif ($hasFastFailureAborted) {
                Add-Log "任务已中止：连续快速失败，请查看上方最后一条 tdl 错误定位原因：$script:CurrentJobName。已成功转发的记录保留在历史中。"
            }
            elseif ($hasSkippedSegment) {
                Add-Log "任务已结束但存在超时跳过的导出分段：$script:CurrentJobName。上方「导出有缺口」列出了具体时间窗口，重新导出同一范围可补齐。"
            }
            elseif ($hasSkippedBatch) {
                Add-Log "任务已结束但存在跳过的批次：$script:CurrentJobName。可勾选「跳过已转发」重新发起，只会补发未成功的记录。"
            }
            else {
                Add-Log "完成：$script:CurrentJobName"
            }
            if ($script:PendingExportRecord -and $finishedJobName -in @('导出收藏夹', '导出指定聊天')) {
                if ($script:PendingExportRecord.TypeFilters) {
                    # 1. 未导完（达到单段上限）时不能裁剪：这份文件是下次续导的基底，
                    #    裁掉未命中的原始消息会让续导从更早的时间点重新开始，最终条数反而凑不够。
                    $recordComplete = $true
                    if (Test-Path -LiteralPath $script:PendingExportRecord.Path) {
                        try {
                            $recordPayload = Get-Content -LiteralPath $script:PendingExportRecord.Path -Raw -Encoding UTF8 | ConvertFrom-Json
                            if ($null -ne $recordPayload.checkpoint) { $recordComplete = [bool]$recordPayload.checkpoint.complete }
                        }
                        catch {
                            $recordComplete = $true
                        }
                    }
                    if ($recordComplete) {
                        $filteredCount = Apply-ExportTypeFilter $script:PendingExportRecord.Path @($script:PendingExportRecord.TypeFilters)
                        Add-Log "已按导出类型筛选：$($script:PendingExportRecord.TypeFilterText)，保留 $filteredCount 条。"
                    }
                    else {
                        Add-Log '本次导出未完成（达到单段上限），暂不裁剪类型：保留原始记录以便下次续导，导出全部完成后会自动筛选。'
                    }
                }
                Add-ExportRecord `
                    -Path $script:PendingExportRecord.Path `
                    -SourceType $script:PendingExportRecord.SourceType `
                    -SourceName $script:PendingExportRecord.SourceName `
                    -SourceId $script:PendingExportRecord.SourceId `
                    -ExportMode $script:PendingExportRecord.ExportMode
                Add-Log '已写入导出记录，可在“转发内容”中选择。'
            }
        }
        else {
            Add-Log "任务结束但未成功：$($script:CurrentJob.State)"
        }
        $script:PendingExportRecord = $null
        Remove-Job -Job $script:CurrentJob -Force
        $script:CurrentJob = $null
        $script:CurrentJobLastOutputAt = $null
        Set-UiBusy $false
        if ($finishedJobName -in @('列出聊天', '刷新聊天列表') -and $script:ChatListView) {
            Refresh-ChatListWindow
        }
        if ($finishedJobName -in @('列出聊天', '刷新聊天列表')) {
            Refresh-ChatComboOptions
        }
    }
})

$loginButton.Add_Click({
    Start-LoginWindow
})

$listChatsButton.Add_Click({
    Start-ChatListRefresh
})

$chatListButton.Add_Click({
    Refresh-ChatComboOptions
    Show-ChatListWindow
})

$exportRecordButton.Add_Click({
    Show-ExportRecordsWindow
})

$exportTypeButton.Add_Click({
    Show-ExportTypeFilterDialog
})

$savedRangeButton.Add_Click({
    $range = Show-ExportTimeRangeDialog '选择收藏夹导出日期范围' $script:SavedExportRangeStart $script:SavedExportRangeEnd
    if ($range) {
        $script:SavedExportRangeStart = $range.Start
        $script:SavedExportRangeEnd = $range.End
        Update-ExportModeControls
    }
})

$chatRangeButton.Add_Click({
    $range = Show-ExportTimeRangeDialog '选择群组/频道导出日期范围' $script:ChatExportRangeStart $script:ChatExportRangeEnd
    if ($range) {
        $script:ChatExportRangeStart = $range.Start
        $script:ChatExportRangeEnd = $range.End
        Update-ExportModeControls
    }
})

$clearExportButton.Add_Click({
    Clear-CurrentExportContent
})

$clearHistoryButton.Add_Click({
    Clear-CurrentForwardHistory
})

$exportSavedButton.Add_Click({
    # 1. 文件名属于内部实现细节，界面只让用户选择导出收藏夹或普通群组/频道。
    $output = Join-Path $Script:DataDir 'saved-messages.json'
    $exportPathBox.Text = $output
    $typeFilters = Get-SelectedExportTypeFilters
    $typeFilterText = Format-ExportTypeFilters $typeFilters
    # 1. Saved Messages 不指定 --chat 即为收藏夹；分段导出统一用绝对时间窗口推进，光标处不再一次性传 --all。
    $nowSeconds = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $spec = New-ExportSpec 'Saved Messages' 0 $nowSeconds 0 $typeFilters
    $modeText = '全部消息（分段续传）'
    if ($savedModeBox.SelectedIndex -eq 1) {
        $spec = New-ExportSpec 'Saved Messages' 0 $nowSeconds ([int]$savedLatestCountBox.Value) $typeFilters
        $modeText = if ($typeFilters.Count -gt 0) { "最近 $([int]$savedLatestCountBox.Value) 条（类型筛选后，分段续传）" } else { "最近 $([int]$savedLatestCountBox.Value) 条（分段续传）" }
    }
    elseif ($savedModeBox.SelectedIndex -eq 2) {
        $startSeconds = Convert-DateTimeToUnixSeconds $script:SavedExportRangeStart
        $endSeconds = Convert-DateTimeToUnixSeconds $script:SavedExportRangeEnd
        $spec = New-ExportSpec 'Saved Messages' $startSeconds $endSeconds 0 $typeFilters
        $modeText = "日期范围 $(Format-ExportTimeRange $script:SavedExportRangeStart $script:SavedExportRangeEnd)（分段续传）"
    }
    Reset-ExportProgress
    $started = Start-GuiJob '导出收藏夹' $tdlJobScript @(
        $Script:Tdl, $Script:Storage, $Script:Namespace, (Get-ProxyArguments), @(), $output, (Get-ActiveTdlPidPath),
        $spec, 'Saved Messages', '收藏夹 Saved Messages',
        $script:ExportSegmentMaxMessages, $script:ExportSegmentMaxSeconds
    )
    if ($started) {
        $script:PendingExportRecord = @{
            Path = $output
            SourceType = '收藏夹'
            SourceName = '收藏夹 Saved Messages'
            SourceId = 'Saved Messages'
            ExportMode = "$modeText；类型：$typeFilterText"
            TypeFilters = $typeFilters
            TypeFilterText = $typeFilterText
        }
    }
})

$exportChatButton.Add_Click({
    $chat = Resolve-ChatInput $sourceBox.Text
    if ([string]::IsNullOrWhiteSpace($chat)) {
        [System.Windows.Forms.MessageBox]::Show('请先选择或填写源聊天/群组/频道。', '提示', 'OK', 'Information') | Out-Null
        return
    }
    # 1. tdl 的 --chat 只接受 ID 或 @用户名；中文名称会被当成 domain 报 validate domain 而每段都失败。
    #    名称在聊天列表里找不到唯一 ID 时就地拦住，避免扫几百个空窗口后才提示"没有导出到任何消息"。
    if (-not (Test-ChatIdentifier $chat)) {
        $hint = "「$($sourceBox.Text.Trim())」不能直接交给 tdl：它只接受频道 ID、@用户名或 t.me 链接。`r`n`r`n" +
        "请先点「刷新聊天」再从下拉列表里选择（选项自带 ID），或在输入框改填 @用户名。"
        [System.Windows.Forms.MessageBox]::Show($hint, '来源无法识别', 'OK', 'Warning') | Out-Null
        $sourceBox.Focus()
        return
    }
    if ($chat -ne $sourceBox.Text.Trim()) {
        Add-Log ("来源已解析为：{0}" -f $chat)
    }
    # 2. 普通群组/频道固定写入默认导出文件，避免用户误把文件名当成业务选项。
    $output = Join-Path $Script:DataDir 'source-chat.json'
    $exportPathBox.Text = $output
    $typeFilters = Get-SelectedExportTypeFilters
    $typeFilterText = Format-ExportTypeFilters $typeFilters
    $nowSeconds = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $spec = New-ExportSpec $chat 0 $nowSeconds 0 $typeFilters
    $modeText = '全部消息（分段续传）'
    if ($exportModeBox.SelectedIndex -eq 1) {
        $spec = New-ExportSpec $chat 0 $nowSeconds ([int]$latestCountBox.Value) $typeFilters
        $modeText = if ($typeFilters.Count -gt 0) { "最近 $([int]$latestCountBox.Value) 条（类型筛选后，分段续传）" } else { "最近 $([int]$latestCountBox.Value) 条（分段续传）" }
    }
    elseif ($exportModeBox.SelectedIndex -eq 2) {
        $startSeconds = Convert-DateTimeToUnixSeconds $script:ChatExportRangeStart
        $endSeconds = Convert-DateTimeToUnixSeconds $script:ChatExportRangeEnd
        $spec = New-ExportSpec $chat $startSeconds $endSeconds 0 $typeFilters
        $modeText = "日期范围 $(Format-ExportTimeRange $script:ChatExportRangeStart $script:ChatExportRangeEnd)（分段续传）"
    }
    $sourceName = Get-ChatDisplayName $sourceBox
    Reset-ExportProgress
    $started = Start-GuiJob '导出指定聊天' $tdlJobScript @(
        $Script:Tdl, $Script:Storage, $Script:Namespace, (Get-ProxyArguments), @(), $output, (Get-ActiveTdlPidPath),
        $spec, $chat, $sourceName,
        $script:ExportSegmentMaxMessages, $script:ExportSegmentMaxSeconds
    )
    if ($started) {
        $script:PendingExportRecord = @{
            Path = $output
            SourceType = '聊天/群组'
            SourceName = $sourceName
            SourceId = $chat
            ExportMode = "$modeText；类型：$typeFilterText"
            TypeFilters = $typeFilters
            TypeFilterText = $typeFilterText
        }
    }
})

$dryRunButton.Add_Click({
    $export = Get-ExportPath
    $total = Get-RequiredForwardTotalCount
    if ($total -lt 1) {
        return
    }
    $target = Resolve-ChatInput $targetBox.Text
    if ([string]::IsNullOrWhiteSpace($target)) {
        [System.Windows.Forms.MessageBox]::Show('请先选择或填写目标群组/频道。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    # 1. 试转发也走分批逻辑，这样能按同一套历史规则预览会跳过哪些已转发消息。
    Start-GuiJob '试转发' $batchForwardJobScript @(
        $Script:Tdl, $Script:Storage, $Script:Namespace, $Script:DataDir, $export, $target,
        $total, ([int]$batchSizeBox.Value), (Get-SelectedForwardMode),
        $true, [bool]$reverseCheck.Checked, [bool]$silentCheck.Checked,
        ([int]$delayBox.Value), [bool]$skipHistoryCheck.Checked, $false,
        (Get-ProxyArguments), (Get-ActiveTdlPidPath), $script:TdlBatchTimeoutSeconds,
        $script:ForwardSegmentSize, $script:ForwardSegmentDelaySeconds,
        # 2026-12-06 限流退避参数与 tdl 速率控制。
        $script:FloodWaitBaseSeconds, $script:FloodWaitMaxSeconds, $script:FloodWaitThreshold,
        $script:TdlForwardThreads, 1, $script:TdlForwardDelayMilliseconds
    )
})

$forwardButton.Add_Click({
    $export = Get-ExportPath
    $total = Get-RequiredForwardTotalCount
    if ($total -lt 1) {
        return
    }
    $target = Resolve-ChatInput $targetBox.Text
    if ([string]::IsNullOrWhiteSpace($target)) {
        [System.Windows.Forms.MessageBox]::Show('请先选择或填写目标群组/频道。', '提示', 'OK', 'Information') | Out-Null
        return
    }
    if (-not (Confirm-Action '确认正式转发' '这会向目标群组/频道发送消息。确定继续吗？')) {
        return
    }
    # 1. 普通正式转发也走分批逻辑，避免绕过 forward-history.json 后重复发送相同记录。
    Start-GuiJob '正式转发' $batchForwardJobScript @(
        $Script:Tdl, $Script:Storage, $Script:Namespace, $Script:DataDir, $export, $target,
        $total, ([int]$batchSizeBox.Value), (Get-SelectedForwardMode),
        $false, [bool]$reverseCheck.Checked, [bool]$silentCheck.Checked,
        ([int]$delayBox.Value), [bool]$skipHistoryCheck.Checked, $false,
        (Get-ProxyArguments), (Get-ActiveTdlPidPath), $script:TdlBatchTimeoutSeconds,
        $script:ForwardSegmentSize, $script:ForwardSegmentDelaySeconds,
        # 2026-12-06 限流退避参数与 tdl 速率控制。
        $script:FloodWaitBaseSeconds, $script:FloodWaitMaxSeconds, $script:FloodWaitThreshold,
        $script:TdlForwardThreads, 1, $script:TdlForwardDelayMilliseconds
    )
})

$batchForwardButton.Add_Click({
    $export = Get-ExportPath
    $total = Get-RequiredForwardTotalCount
    if ($total -lt 1) {
        return
    }
    $target = Resolve-ChatInput $targetBox.Text
    if ([string]::IsNullOrWhiteSpace($target)) {
        [System.Windows.Forms.MessageBox]::Show('请先选择或填写目标群组/频道。', '提示', 'OK', 'Information') | Out-Null
        return
    }
    if (-not $batchDryRunCheck.Checked) {
        if (-not (Confirm-Action '确认正式分批转发' '这会按批次向目标群组/频道发送消息。确定继续吗？')) {
            return
        }
    }

    Start-GuiJob '分批转发' $batchForwardJobScript @(
        $Script:Tdl, $Script:Storage, $Script:Namespace, $Script:DataDir, $export, $target,
        $total, ([int]$batchSizeBox.Value), (Get-SelectedForwardMode),
        [bool]$batchDryRunCheck.Checked, [bool]$reverseCheck.Checked, [bool]$silentCheck.Checked,
        ([int]$delayBox.Value), [bool]$skipHistoryCheck.Checked, $false,
        (Get-ProxyArguments), (Get-ActiveTdlPidPath), $script:TdlBatchTimeoutSeconds,
        $script:ForwardSegmentSize, $script:ForwardSegmentDelaySeconds,
        # 2026-12-06 限流退避参数与 tdl 速率控制。
        $script:FloodWaitBaseSeconds, $script:FloodWaitMaxSeconds, $script:FloodWaitThreshold,
        $script:TdlForwardThreads, 1, $script:TdlForwardDelayMilliseconds
    )
})

$browseExportButton.Add_Click({
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.InitialDirectory = $Script:DataDir
    $dialog.Filter = 'JSON 文件 (*.json)|*.json|所有文件 (*.*)|*.*'
    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $exportPathBox.Text = $dialog.FileName
        Refresh-ExportRecordOptions
    }
})

$openDataButton.Add_Click({
    Invoke-Item -LiteralPath $Script:DataDir
})

$clearLogButton.Add_Click({
    $logBox.Clear()
})

$stopJobButton.Add_Click({
    Stop-CurrentJob
})

$cliButton.Add_Click({
    Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Script:Root 'run-menu.ps1')) -WorkingDirectory $Script:Root
})

# [参数] $Text：用户输入的频道名称，可含末段数字区间，如「小说保存 13-15」。
# [返回] 哈希表：Titles（展开后的标题数组）、Error（解析失败时的说明，成功为空）。
# 最近修改时间 2026-12-03 01:50:00 批量创建支持。本函数与 tools/tgm/batch.go 的 ExpandChannelTitles
#   规则必须完全一致，否则界面预览与实际创建会不一致；一致性由 test/test-batch-titles.ps1 交叉校验。
function Expand-ChannelTitlesLocal {
    param([string]$Text)

    $maxBatchCount = 50
    $result = @{ Titles = @(); Error = $null }

    $raw = "$Text".Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $result.Error = '频道名称不能为空'
        return $result
    }

    $seen = @{}
    $titles = New-Object System.Collections.Generic.List[string]

    foreach ($segment in ($raw -split ',')) {
        $segment = $segment.Trim()
        if ([string]::IsNullOrWhiteSpace($segment)) { continue }

        # 1. 从尾部向前扫描，取出连续的数字与连字符片段；前缀原样保留。
        $trimmed = $segment.TrimEnd()
        $idx = $trimmed.Length
        while ($idx -gt 0) {
            $ch = $trimmed.Substring($idx - 1, 1)
            if ($ch -match '^[0-9-]$') { $idx--; continue }
            break
        }
        $spec = $trimmed.Substring($idx)
        $prefix = $trimmed.Substring(0, $idx)

        if ($spec -notmatch '^(\d+)(?:-(\d+))?$') {
            if (-not $seen.ContainsKey($segment)) {
                $seen[$segment] = $true
                $titles.Add($segment)
            }
            continue
        }

        $startText = $Matches[1]
        $endText = $Matches[2]
        $start = [int]$startText

        if ([string]::IsNullOrEmpty($endText)) {
            $single = $prefix + $spec
            if (-not $seen.ContainsKey($single)) {
                $seen[$single] = $true
                $titles.Add($single)
            }
            continue
        }

        $end = [int]$endText
        if ($end -lt $start) {
            $result.Error = "区间「$spec」的结束值小于起始值，请检查输入"
            return $result
        }

        $count = $end - $start + 1
        if ($count -gt $maxBatchCount) {
            $result.Error = "区间「$spec」展开为 $count 个频道，超过单次上限 $maxBatchCount"
            return $result
        }

        # 2. 补零宽度跟随用户写法：「01-03」得到 01/02/03，「7-9」保持不补零。
        $pad = ($startText[0] -eq '0') -or ($endText[0] -eq '0')
        $width = [Math]::Max($startText.Length, $endText.Length)

        for ($i = $start; $i -le $end; $i++) {
            $number = "$i"
            if ($pad) { $number = $number.PadLeft($width, '0') }
            $title = $prefix + $number
            if (-not $seen.ContainsKey($title)) {
                $seen[$title] = $true
                $titles.Add($title)
            }
        }
    }

    if ($titles.Count -eq 0) {
        $result.Error = '频道名称不能为空'
        return $result
    }
    if ($titles.Count -gt $maxBatchCount) {
        $result.Error = "一次最多创建 $maxBatchCount 个频道，当前输入展开为 $($titles.Count) 个"
        return $result
    }

    $result.Titles = $titles.ToArray()
    return $result
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-12-03 23:30:00 管理员权限统一定义：新增频道与批量设管理员共用同一份 16 项清单，
#   避免两个对话框各写一份导致漂移（历史上就出现过界面 9 项、Go 侧 10 项的不一致）。
$script:AdminRightDefinitions = @(
    @{ Key = 'change_info';            Text = '修改频道信息' },
    @{ Key = 'post_messages';          Text = '发布消息' },
    @{ Key = 'edit_messages';          Text = '编辑他人消息' },
    @{ Key = 'delete_messages';        Text = '删除消息' },
    @{ Key = 'invite_users';           Text = '邀请用户' },
    @{ Key = 'ban_users';              Text = '封禁用户' },
    @{ Key = 'pin_messages';           Text = '置顶消息' },
    @{ Key = 'add_admins';             Text = '添加管理员' },
    @{ Key = 'manage_call';            Text = '管理视频通话' },
    @{ Key = 'anonymous';              Text = '匿名发言' },
    @{ Key = 'manage_topics';          Text = '管理话题' },
    @{ Key = 'manage_other';           Text = '管理评论区' },
    @{ Key = 'post_stories';           Text = '发布动态' },
    @{ Key = 'edit_stories';           Text = '编辑他人动态' },
    @{ Key = 'delete_stories';         Text = '删除动态' },
    @{ Key = 'manage_direct_messages'; Text = '管理私信' }
)

# 频道下不下发的权限项：实测把这 3 项放进 channels.editAdmin 会让整次请求 403 RIGHT_FORBIDDEN
# （对照实验：同一频道/同一目标下发 16 项失败、下发 13 项成功），且频道后台本身也不提供这三项开关。
# 与 Go 侧 tools/tgm/admin_rights.go 的 channelUnsupportedRights 保持一致。
$script:ChannelUnsupportedRightKeys = @('pin_messages', 'anonymous', 'manage_topics')

# [参数] $Names：Go 侧返回的权限字段名数组（如 pin_messages）。
# [返回] 中文权限名数组；未收录的键原样保留，避免静默丢信息。
# 最近修改时间 2026-12-06 12:40:00 批量设管理员会把"因自身权限不足被下调的项"回显成中文。
function ConvertTo-AdminRightLabels {
    param([string[]] $Names)

    if (-not $Names -or $Names.Count -eq 0) {
        return @()
    }
    $labels = @{}
    foreach ($definition in $script:AdminRightDefinitions) {
        $labels[$definition.Key] = $definition.Text
    }
    return @($Names | ForEach-Object { if ($labels.ContainsKey($_)) { $labels[$_] } else { $_ } })
}

# [参数] $Text：目标频道输入框里的原始文本。
# [返回] 断好行的频道条目数组（已 Trim、已丢弃空项）。
# 最近修改时间 2026-12-06 13:00:00 新增频道解析：
#   目标频道/管理员两个多行框支持"一条一个"的粘贴：逗号、分号、顿号、制表符（Excel 复制）
#   都视为分隔；紧贴在一起的多条（-100...-100... / @a@b / t.me/x）在 -100 前缀、@、t.me/ 前补换行。
#   频道标题里的空格与普通连字符不会被拆开。
function Split-ChannelInputLines {
    param([string] $Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }

    $normalized = $Text -replace "`r`n|`r", "`n"
    $normalized = $normalized -replace "[\t,，;；、]+", "`n"
    # 1. 频道 ID 形如 -100 + 10 位以上数字；要求 8 位以上可避免把 "章节-1001" 这类标题拆坏。
    $normalized = $normalized -replace "(?<=[^\s`n])(?=-100\d{8,})", "`n"
    # 2. 用户名与 t.me 链接紧贴前一条时同样断开。
    $normalized = $normalized -replace "(?<=[^\s`n])(?=@)", "`n"
    $normalized = $normalized -replace "(?<=[^\s`n/])(?=t\.me/)", "`n"

    return @($normalized -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
}

# [参数] $Text：输入框里的原始文本。
# [返回] 按行断好的管理员条目数组（已 Trim、已丢弃空项）。
# 最近修改时间 2026-12-06 13:00:00 与频道规则同源，但不再按 -100 断行——管理员是用户，
#   数字 ID 不带频道前缀，按数字切会把一个 ID 拆成两段。
function Split-AdminInputLines {
    param([string] $Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }

    $normalized = $Text -replace "`r`n|`r", "`n"
    $normalized = $normalized -replace "[\t,，;；、]+", "`n"
    $normalized = $normalized -replace "(?<=[^\s`n])(?=@)", "`n"
    $normalized = $normalized -replace "(?<=[^\s`n/])(?=t\.me/)", "`n"

    return @($normalized -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
}

# [参数] $Text：输入框当前文本；$Channels：使用频道规则（含 -100 断行）。
# [返回] 已规范成"一行一个"的文本；保留用户末尾的换行，避免回车被吃掉。
function ConvertTo-SplitInputText {
    param([string] $Text, [switch] $Channels)

    $lines = if ($Channels) { @(Split-ChannelInputLines $Text) } else { @(Split-AdminInputLines $Text) }
    $tail = if ($Text -match "(`r`n|`n)$") { "`r`n" } else { '' }
    if ($lines.Count -eq 0) { return $tail }
    return (($lines -join "`r`n") + $tail)
}

# [参数] $Columns：每行放几列（默认 3）。
# [返回] 带坐标的权限项数组，每项含 Key / Text / X / Y。
# 最近修改时间 2026-12-03 23:30:00 从 $script:AdminRightDefinitions 派生坐标，两个对话框共用。
function Get-AdminRightItems {
    param([int]$Columns = 3, [int]$Rows = 6, [int]$StartX = 14, [int]$StartY = 24, [int]$ColWidth = 168, [int]$RowHeight = 22)

    $items = @()
    for ($i = 0; $i -lt $script:AdminRightDefinitions.Count; $i++) {
        $definition = $script:AdminRightDefinitions[$i]
        $col = [int][Math]::Floor($i / $Rows)
        $row = $i % $Rows
        $items += @{
            Key  = $definition.Key
            Text = $definition.Text
            X    = $StartX + $col * $ColWidth
            Y    = $StartY + $row * $RowHeight
        }
    }
    return $items
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-12-02 23:59:00 新增频道对话框：tdl 不支持写操作，调用 tools/tgm 复用同一份登录态完成创建与授权。
function Show-NewChannelDialog {
    if (-not (Test-Path -LiteralPath $script:TgmExe)) {
        [System.Windows.Forms.MessageBox]::Show(
            "未找到频道管理工具：$($script:TgmExe)`r`n`r`n首次使用需要在项目根执行：`r`n  cd tools\tgm`r`n  go build -o tgm.exe .",
            '工具缺失', 'OK', 'Warning') | Out-Null
        return
    }

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = '新增频道'
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ClientSize = New-Object System.Drawing.Size(560, 574)

    $titleLabel = New-Object System.Windows.Forms.Label
    $titleLabel.Text = '频道名称'
    $titleLabel.SetBounds(16, 18, 80, 22)
    $dialog.Controls.Add($titleLabel)

    $titleInput = New-Object System.Windows.Forms.TextBox
    $titleInput.SetBounds(100, 16, 440, 24)
    $titleInput.MaxLength = 128
    $dialog.Controls.Add($titleInput)

    # 0. 批量创建预览：输入「小说保存 13-15」时实时显示将创建哪些频道，避免按错区间就批量建一堆。
    $titleHint = New-Object System.Windows.Forms.Label
    $titleHint.ForeColor = [System.Drawing.Color]::Gray
    $titleHint.SetBounds(100, 40, 440, 20)
    $titleHint.Text = '支持批量：末尾写数字区间，如「小说保存 13-15」将创建 13、14、15 三个频道'
    $dialog.Controls.Add($titleHint)

    $aboutLabel = New-Object System.Windows.Forms.Label
    $aboutLabel.Text = '频道简介'
    $aboutLabel.SetBounds(16, 66, 80, 22)
    $dialog.Controls.Add($aboutLabel)

    $aboutInput = New-Object System.Windows.Forms.TextBox
    $aboutInput.SetBounds(100, 64, 440, 24)
    $aboutInput.MaxLength = 255
    $dialog.Controls.Add($aboutInput)

    # 1. 私有/公开互斥：私有频道靠邀请链接分发，公开频道需要全局唯一用户名。
    $publicCheck = New-Object System.Windows.Forms.CheckBox
    $publicCheck.Text = '创建为公开频道'
    $publicCheck.SetBounds(100, 94, 160, 22)
    $dialog.Controls.Add($publicCheck)

    $usernameLabel = New-Object System.Windows.Forms.Label
    $usernameLabel.Text = '用户名'
    $usernameLabel.SetBounds(16, 122, 80, 22)
    $usernameLabel.Visible = $false
    $dialog.Controls.Add($usernameLabel)

    $usernameInput = New-Object System.Windows.Forms.TextBox
    $usernameInput.SetBounds(100, 120, 200, 24)
    $usernameInput.Visible = $false
    $dialog.Controls.Add($usernameInput)

    $adminsLabel = New-Object System.Windows.Forms.Label
    $adminsLabel.Text = '管理员'
    $adminsLabel.SetBounds(16, 154, 80, 22)
    $dialog.Controls.Add($adminsLabel)

    $adminsInput = New-Object System.Windows.Forms.TextBox
    $adminsInput.Multiline = $true
    $adminsInput.ScrollBars = 'Vertical'
    $adminsInput.SetBounds(100, 152, 440, 90)
    $dialog.Controls.Add($adminsInput)

    # 6. 粘贴自动断行：逗号、分号、制表符与紧贴的 @用户名 都拆成一行一个，粘贴完计数与校验都立刻正确。
    $adminsInput.Add_TextChanged({
        param($sender, $e)
        if ($null -eq $sender) { $sender = $this }
        if ($null -eq $sender) { return }
        $normalized = ConvertTo-SplitInputText -Text $sender.Text
        if ($normalized -ne $sender.Text) {
            $sender.Text = $normalized
            $sender.SelectionStart = $sender.TextLength
        }
    })

    $adminsHint = New-Object System.Windows.Forms.Label
    $adminsHint.Text = '每行一个，支持 @用户名、t.me、数字 ID；粘贴逗号/换行自动断行；留空表示不添加'
    $adminsHint.ForeColor = [System.Drawing.Color]::Gray
    $adminsHint.SetBounds(100, 244, 440, 20)
    $dialog.Controls.Add($adminsHint)

    $presetLabel = New-Object System.Windows.Forms.Label
    $presetLabel.Text = '权限档位'
    $presetLabel.SetBounds(16, 272, 80, 22)
    $dialog.Controls.Add($presetLabel)

    $presetBox = New-Object System.Windows.Forms.ComboBox
    $presetBox.DropDownStyle = 'DropDownList'
    [void]$presetBox.Items.AddRange(@('只读管理', '常规管理', '完整管理'))
    $presetBox.SelectedIndex = 2
    $presetBox.SetBounds(100, 270, 140, 24)
    $dialog.Controls.Add($presetBox)

    $rankLabel = New-Object System.Windows.Forms.Label
    $rankLabel.Text = '头衔'
    $rankLabel.SetBounds(260, 272, 50, 22)
    $dialog.Controls.Add($rankLabel)

    $rankInput = New-Object System.Windows.Forms.TextBox
    $rankInput.SetBounds(310, 270, 230, 24)
    $rankInput.MaxLength = 16
    $dialog.Controls.Add($rankInput)

    # 2. 细粒度权限：与 tgm 的 rightsFields 一一对应（16 项），默认随档位联动，用户手动改动后以手动值为准。
    $rightsGroup = New-Object System.Windows.Forms.GroupBox
    $rightsGroup.Text = '管理员权限（完整管理 = 频道可授予的 13 项；修改后覆盖档位）'
    $rightsGroup.SetBounds(16, 304, 528, 186)
    $dialog.Controls.Add($rightsGroup)

    $rightsItems = Get-AdminRightItems -Columns 3 -Rows 6
    $rightsChecks = @{}
    foreach ($item in $rightsItems) {
        $check = New-Object System.Windows.Forms.CheckBox
        $check.Text = if ($script:ChannelUnsupportedRightKeys -contains $item.Key) { $item.Text + '（频道不下发）' } else { $item.Text }
        # 1. 统一外观：CheckBox 默认的 FlatStyle 在部分主题下会把"获得焦点"渲染成类似未勾选的样式，
        #    容易被误读成漏勾（截图里「匿名发言」就是这种情况）。固定为 Standard 并禁用焦点矩形。
        $check.FlatStyle = 'Standard'
        $check.UseVisualStyleBackColor = $true
        $check.SetBounds($item.X, $item.Y, 160, 22)
        $rightsGroup.Controls.Add($check)
        $rightsChecks[$item.Key] = $check
    }

    # 3. 档位预设与 tgm 的 PresetRights 保持一致，避免界面与命令行语义分裂。
    #    full 档位 = 频道可授予的 13 项（Go 侧 FullRights()）；置顶消息/匿名发言/管理话题
    #    在频道下不可授予，勾上会整批 403，因此不纳入预设与"全部勾选"。
    $allRightKeys = @($rightsItems | ForEach-Object { $_.Key })
    $channelRightKeys = @($allRightKeys | Where-Object { $script:ChannelUnsupportedRightKeys -notcontains $_ })
    $applyPreset = {
        $preset = $presetBox.SelectedIndex
        $enabled = switch ($preset) {
            0 { @() }
            1 { @('change_info', 'post_messages', 'edit_messages', 'delete_messages', 'invite_users', 'manage_call') }
            default { $channelRightKeys }
        }
        foreach ($key in $rightsChecks.Keys) {
            $rightsChecks[$key].Checked = ($enabled -contains $key)
        }
    }
    $presetBox.Add_SelectedIndexChanged({ & $applyPreset })
    & $applyPreset

    $allRightsButton = New-Object System.Windows.Forms.Button
    $allRightsButton.Text = '全部勾选'
    $allRightsButton.SetBounds(434, 156, 80, 24)
    $rightsGroup.Controls.Add($allRightsButton)
    $allRightsButton.Add_Click({
        foreach ($key in $channelRightKeys) {
            if ($rightsChecks.ContainsKey($key)) { $rightsChecks[$key].Checked = $true }
        }
    })

    $noneRightsButton = New-Object System.Windows.Forms.Button
    $noneRightsButton.Text = '全部取消'
    $noneRightsButton.SetBounds(346, 156, 80, 24)
    $rightsGroup.Controls.Add($noneRightsButton)
    $noneRightsButton.Add_Click({
        foreach ($key in $rightsChecks.Keys) {
            $rightsChecks[$key].Checked = $false
        }
    })

    # 4. 新建频道后的通知设置：默认勾选静音，避免新频道一建好就开始推送打扰。
    $muteCheck = New-Object System.Windows.Forms.CheckBox
    $muteCheck.Text = '新建频道默认静音（不推送通知）'
    $muteCheck.Checked = $true
    $muteCheck.SetBounds(16, 496, 260, 22)
    $dialog.Controls.Add($muteCheck)

    $muteUntilLabel = New-Object System.Windows.Forms.Label
    $muteUntilLabel.Text = '静音到期'
    $muteUntilLabel.SetBounds(290, 497, 60, 20)
    $muteUntilLabel.Enabled = $false
    $dialog.Controls.Add($muteUntilLabel)

    $muteUntilInput = New-Object System.Windows.Forms.DateTimePicker
    $muteUntilInput.Format = 'Custom'
    $muteUntilInput.CustomFormat = 'yyyy-MM-dd HH:mm'
    $muteUntilInput.ShowUpDown = $true
    $muteUntilInput.Value = (Get-Date).AddDays(30)
    $muteUntilInput.SetBounds(350, 494, 150, 24)
    $muteUntilInput.Enabled = $false
    $dialog.Controls.Add($muteUntilInput)

    # 5. 勾选「永久」时忽略到期时间，交给 tgm 的 --mute 默认语义处理。
    $muteForeverCheck = New-Object System.Windows.Forms.CheckBox
    $muteForeverCheck.Text = '永久'
    $muteForeverCheck.Checked = $false
    $muteForeverCheck.SetBounds(504, 496, 56, 22)
    $muteForeverCheck.Enabled = $false
    $dialog.Controls.Add($muteForeverCheck)

    $muteCheck.Add_CheckedChanged({
        $enabled = $muteCheck.Checked
        $muteUntilLabel.Enabled = $enabled
        $muteUntilInput.Enabled = $enabled
        $muteForeverCheck.Enabled = $enabled
        # 1. 取消静音时把"永久"也复位，避免下次勾选时误判。
        if (-not $enabled) {
            $muteForeverCheck.Checked = $false
        }
        $muteUntilInput.Enabled = $enabled -and (-not $muteForeverCheck.Checked)
    })

    $muteForeverCheck.Add_CheckedChanged({
        $muteUntilInput.Enabled = $muteCheck.Checked -and (-not $muteForeverCheck.Checked)
    })

    $dryRunCheck = New-Object System.Windows.Forms.CheckBox
    $dryRunCheck.Text = '仅校验参数，不实际创建'
    $dryRunCheck.SetBounds(16, 526, 200, 22)
    $dialog.Controls.Add($dryRunCheck)

    $createButton = New-Object System.Windows.Forms.Button
    $createButton.Text = '开始创建'
    $createButton.SetBounds(330, 520, 100, 32)
    $dialog.Controls.Add($createButton)

    # 0. 批量预览：与 Go 侧 ExpandChannelTitles 采用同一套规则（末尾数字/区间才展开），
    #    这样界面显示的就是实际会创建的频道，不会出现"预览 3 个、实建 5 个"的偏差。
    $updateTitleHint = {
        $text = $titleInput.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($text)) {
            $titleHint.ForeColor = [System.Drawing.Color]::Gray
            $titleHint.Text = '支持批量：末尾写数字区间，如「小说保存 13-15」将创建 13、14、15 三个频道'
            return
        }
        try {
            $expanded = Expand-ChannelTitlesLocal $text
            if ($expanded.Error) {
                $titleHint.ForeColor = [System.Drawing.Color]::Firebrick
                $titleHint.Text = $expanded.Error
                return
            }
            if ($expanded.Titles.Count -gt 1) {
                $titleHint.ForeColor = [System.Drawing.Color]::FromArgb(0, 100, 0)
                $shown = @($expanded.Titles | Select-Object -First 6)
                $preview = $shown -join '、'
                if ($expanded.Titles.Count -gt 6) { $preview += " 等 $($expanded.Titles.Count) 个" }
                $titleHint.Text = ("将批量创建 {0} 个频道：{1}" -f $expanded.Titles.Count, $preview)
            }
            else {
                $titleHint.ForeColor = [System.Drawing.Color]::Gray
                $titleHint.Text = ("将创建 1 个频道：{0}" -f $expanded.Titles[0])
            }
        }
        catch {
            $titleHint.ForeColor = [System.Drawing.Color]::Firebrick
            $titleHint.Text = "名称解析失败：$($_.Exception.Message)"
        }
    }
    $titleInput.Add_TextChanged({ & $updateTitleHint })
    & $updateTitleHint

    $publicCheck.Add_CheckedChanged({
        $usernameLabel.Visible = $publicCheck.Checked
        $usernameInput.Visible = $publicCheck.Checked
    })

    $cancelButton = New-Object System.Windows.Forms.Button
    $cancelButton.Text = '取消'
    $cancelButton.SetBounds(440, 520, 100, 32)
    $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dialog.Controls.Add($cancelButton)
    $dialog.CancelButton = $cancelButton

    $createButton.Add_Click({
        # 4. 输入校验放在界面层，错误就地提示，不必等工具启动后才报错。
        $titleText = $titleInput.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($titleText)) {
            [System.Windows.Forms.MessageBox]::Show('请填写频道名称。', '提示', 'OK', 'Information') | Out-Null
            $titleInput.Focus()
            return
        }
        if ($publicCheck.Checked -and [string]::IsNullOrWhiteSpace($usernameInput.Text)) {
            [System.Windows.Forms.MessageBox]::Show('创建公开频道必须填写用户名。', '提示', 'OK', 'Information') | Out-Null
            $usernameInput.Focus()
            return
        }

        # 1. 批量名称先在本地解析：区间倒序、超上限等问题就地拦截，避免 tgm 启动后才发现。
        $expansion = Expand-ChannelTitlesLocal $titleText
        if ($expansion.Error) {
            [System.Windows.Forms.MessageBox]::Show($expansion.Error, '提示', 'OK', 'Information') | Out-Null
            $titleInput.Focus()
            return
        }
        $plannedTitles = @($expansion.Titles)
        $isBatch = $plannedTitles.Count -gt 1
        if ($isBatch -and $publicCheck.Checked) {
            [System.Windows.Forms.MessageBox]::Show('批量创建不支持公开频道（每个频道需要唯一用户名）。', '提示', 'OK', 'Information') | Out-Null
            return
        }

        # 2. 批量是真实写操作，数量较多时二次确认，防止按错区间。
        if ($isBatch -and (-not $dryRunCheck.Checked)) {
            $previewTitles = ($plannedTitles | Select-Object -First 10) -join "`r`n"
            if ($plannedTitles.Count -gt 10) { $previewTitles += "`r`n…" }
            $confirmText = "即将创建 $($plannedTitles.Count) 个频道：`r`n`r`n$previewTitles`r`n`r`n确定继续吗？"
            $confirm = [System.Windows.Forms.MessageBox]::Show($confirmText, '确认批量创建', 'YesNo', 'Question')
            if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }

        $adminLines = @()
        foreach ($line in (Split-AdminInputLines $adminsInput.Text)) {
            $trimmed = $line.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                $adminLines += $trimmed
            }
        }

        $arguments = @('channel', 'create', '--title', $titleText, '--json')
        if (-not [string]::IsNullOrWhiteSpace($aboutInput.Text)) {
            $arguments += @('--about', $aboutInput.Text.Trim())
        }
        if ($publicCheck.Checked) {
            $arguments += @('--public', '--username', $usernameInput.Text.Trim())
        }
        if ($adminLines.Count -gt 0) {
            $arguments += @('--admins', ($adminLines -join ','))
        }
        $presetName = switch ($presetBox.SelectedIndex) { 0 { 'readonly' } 1 { 'standard' } default { 'full' } }
        $arguments += @('--preset', $presetName)

        # 5. 细粒度权限只在用户改动过时下发，未改动则完全交给档位决定。
        #    full 档位的默认值必须是「全部 16 项勾选」，与 Go 侧 FullRights() 完全等价，否则会出现
        #    "界面看着全选、实际漏授权限"（曾漏 add_admins / manage_direct_messages 等 6 项）。
        $overrides = @()
        foreach ($item in $rightsItems) {
            $check = $rightsChecks[$item.Key]
            $presetDefault = switch ($presetName) {
                'readonly' { $false }
                'standard' { $item.Key -in @('change_info', 'post_messages', 'edit_messages', 'delete_messages', 'invite_users', 'manage_call') }
                default { $script:ChannelUnsupportedRightKeys -notcontains $item.Key }
            }
            if ($check.Checked -ne $presetDefault) {
                $overrides += ("{0}={1}" -f $item.Key, $check.Checked.ToString().ToLower())
            }
        }
        if ($overrides.Count -gt 0) {
            $arguments += @('--rights', ($overrides -join ','))
        }
        if (-not [string]::IsNullOrWhiteSpace($rankInput.Text)) {
            $arguments += @('--rank', $rankInput.Text.Trim())
        }
        # 7. 静音只下发 --mute；勾了「永久」就不带 --mute-until（tgm 的默认语义即永久）。
        if ($muteCheck.Checked) {
            $arguments += '--mute'
            if (-not $muteForeverCheck.Checked) {
                $arguments += @('--mute-until', $muteUntilInput.Value.ToString('yyyy-MM-dd HH:mm:ss'))
            }
        }
        if ($dryRunCheck.Checked) {
            $arguments += '--dry-run'
        }

        # 6. 会话路径与代理沿用 GUI 当前设置，保证与导出使用同一登录态。
        $arguments += @('--session', (Join-Path $Script:StoragePath $Script:Namespace))
        $proxy = Get-ProxyArguments
        $proxyIndex = [array]::IndexOf($proxy, '--proxy')
        if ($proxyIndex -ge 0 -and ($proxyIndex + 1) -lt $proxy.Count) {
            $arguments += @('--proxy', $proxy[$proxyIndex + 1])
        }

        $dialog.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $createButton.Enabled = $false
        try {
            # 1. 批量由 tgm 在单个进程内逐个创建，频道之间固定间隔（tgm 的 --interval 默认 3 秒），
            #    这里先提示节奏，避免用户在等待期间以为界面卡死。
            if ($isBatch -and (-not $dryRunCheck.Checked)) {
                Add-Log ("批量创建 {0} 个频道：逐个进行，每个完成后间隔 3 秒再建下一个，完成前请勿关闭窗口。" -f $plannedTitles.Count)
            }
            Add-Log ("执行命令：tgm {0}" -f ($arguments -join ' '))
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $script:TgmExe
            $psi.Arguments = Join-ProcessArguments $arguments
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

            $process = [System.Diagnostics.Process]::Start($psi)

            # 1. 逐行流式读取：批量创建时每个频道的「[i/N] 频道已创建（ID …）」立刻出现在日志里，
            #    不必等整批跑完；stdout 完整累积，保证 --json 结果可解析。
            $stdout = Receive-ProcessStreaming $process $dialog

            # 2. 用户关窗后不再解析结果、不再弹汇总框，但已建好的频道仍然有效。
            if ($dialog.IsDisposed) {
                Add-Log '已关闭新建频道窗口：创建进程已终止，之前建好的频道仍然有效。'
                return
            }

            $result = $null
            if (-not [string]::IsNullOrWhiteSpace($stdout)) {
                try {
                    $result = $stdout | ConvertFrom-Json
                }
                catch {
                    foreach ($line in ($stdout -split "[`r`n]+")) {
                        Add-ProcessLine $line
                    }
                }
            }

            if ($null -eq $result) {
                [System.Windows.Forms.MessageBox]::Show("创建失败，未收到有效结果。`r`n`r`n详情见日志窗口。", '失败', 'OK', 'Error') | Out-Null
                return
            }

            if ($result.dry_run) {
                $dryMsg = "参数校验通过，未实际创建频道。"
                if ($result.count -and [int]$result.count -gt 1) {
                    $dryMsg += "`r`n`r`n将批量创建 $($result.count) 个频道："
                    foreach ($t in @($result.titles | Select-Object -First 10)) {
                        $dryMsg += "`r`n  · $t"
                    }
                    if ([int]$result.count -gt 10) { $dryMsg += "`r`n  …" }
                }
                [System.Windows.Forms.MessageBox]::Show($dryMsg, '校验通过', 'OK', 'Information') | Out-Null
                return
            }

            # 1. 批量结果走独立汇总：tgm 把每个频道放在 channels 数组里，逐个回显 ID 与链接。
            $batchChannels = @($result.channels | Where-Object { $null -ne $_ })
            if ($batchChannels.Count -gt 1) {
                $okList = @($batchChannels | Where-Object { $_.channel_id -and -not $_.error })
                $partialList = @($batchChannels | Where-Object { $_.channel_id -and $_.error })
                $failList = @($batchChannels | Where-Object { -not $_.channel_id })

                Add-Log ("批量创建完成：成功 {0} / 共 {1}" -f $okList.Count, $batchChannels.Count)
                foreach ($c in $batchChannels) {
                    if ($c.channel_id -and -not $c.error) {
                        Add-Log ("[成功] {0}（ID {1}）{2}" -f $c.title, $c.channel_id, $c.invite_link)
                    }
                    elseif ($c.channel_id) {
                        Add-Log ("[部分失败] {0}（ID {1}）：{2}" -f $c.title, $c.channel_id, $c.error)
                    }
                    else {
                        Add-Log ("[失败] {0}：{1}" -f $c.title, $c.error)
                    }
                }

                $summary = "批量创建完成：成功 $($okList.Count) / 共 $($batchChannels.Count)"
                foreach ($c in $batchChannels) {
                    if ($c.channel_id -and -not $c.error) {
                        $summary += "`r`n`r`n✓ $($c.title)`r`n   ID：$($c.channel_id)"
                        if ($c.invite_link) { $summary += "`r`n   链接：$($c.invite_link)" }
                    }
                    elseif ($c.channel_id) {
                        $summary += "`r`n`r`n△ $($c.title)（已创建，但后续步骤失败）`r`n   ID：$($c.channel_id)`r`n   原因：$($c.error)"
                    }
                    else {
                        $summary += "`r`n`r`n✗ $($c.title)`r`n   原因：$($c.error)"
                    }
                }
                if ($result.error) {
                    $summary += "`r`n`r`n整体中断：$($result.error)"
                }
                $title = if ($failList.Count -eq 0 -and $partialList.Count -eq 0) { '批量创建成功' } else { '批量创建结果' }
                $icon = if ($failList.Count -eq 0 -and $partialList.Count -eq 0) { 'Information' } else { 'Warning' }
                [System.Windows.Forms.MessageBox]::Show($summary, $title, 'OK', $icon) | Out-Null
                $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $dialog.Close()
                return
            }

            $channelId = $result.channel_id
            $inviteLink = $result.invite_link
            if ($channelId) {
                Add-Log ("频道已创建：{0}（ID {1}）" -f $result.title, $channelId)
                if ($inviteLink) { Add-Log ("邀请链接：{0}" -f $inviteLink) }

                # 1. tgm 在无管理员时返回 null，@() 包裹后计为 0 条；用 Where-Object 过滤空值，避免 $null 成员访问。
                $admins = @($result.admins | Where-Object { $null -ne $_ })
                if ($admins.Count -gt 0) {
                    $okCount = @($admins | Where-Object { $_.success }).Count
                    Add-Log ("管理员：成功 {0} / 共 {1}" -f $okCount, $admins.Count)
                }

                $summary = "频道「$($result.title)」已创建。`r`nID：$channelId"
                if ($inviteLink) { $summary += "`r`n邀请链接：$inviteLink" }

                # 2. 静音设置单独回显：失败不阻断创建，但要明确告诉用户没设上。
                if ($result.notify) {
                    if ($result.notify_error) {
                        $summary += "`r`n通知：设置失败（$($result.notify_error)），请在客户端手动静音"
                        Add-Log ("通知设置失败：{0}" -f $result.notify_error)
                    }
                    else {
                        $summary += "`r`n通知：$($result.notify)"
                        Add-Log ("通知：{0}" -f $result.notify)
                    }
                }

                if ($admins.Count -gt 0) {
                    $failed = @($admins | Where-Object { -not $_.success })
                    $summary += "`r`n`r`n管理员成功 $($admins.Count - $failed.Count) / 共 $($admins.Count)"
                    if ($failed.Count -gt 0) {
                        $summary += "`r`n以下用户未成功："
                        foreach ($f in $failed) {
                            $summary += "`r`n  · $($f.input)：$($f.error)"
                        }
                    }
                }
                [System.Windows.Forms.MessageBox]::Show($summary, '创建成功', 'OK', 'Information') | Out-Null
                $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $dialog.Close()
            }
            else {
                $errorText = if ($result.error) { $result.error } else { '未知错误' }
                Add-Log ("创建失败：{0}" -f $errorText)
                [System.Windows.Forms.MessageBox]::Show("创建失败：`r`n$errorText", '失败', 'OK', 'Error') | Out-Null
            }
        }
        catch {
            Add-Log ("调用频道管理工具失败：{0}" -f $_.Exception.Message)
            [System.Windows.Forms.MessageBox]::Show("调用失败：$($_.Exception.Message)", '错误', 'OK', 'Error') | Out-Null
        }
        finally {
            # 1. 用户中途关窗时对话框可能已释放，恢复动作各自兜底，避免掩盖真正的错误。
            try { $createButton.Enabled = $true } catch { }
            try { $dialog.Cursor = [System.Windows.Forms.Cursors]::Default } catch { }
        }
    })

    [void]$dialog.ShowDialog($form)
}

$newChannelButton.Add_Click({
    Show-NewChannelDialog
})

# [参数] 无。
# [返回] 用户勾选的频道 ID 数组（字符串），取消时返回空数组。
# 最近修改时间 2026-12-03 23:40:00 批量设管理员的频道来源：从已有 chats.txt 里勾选，避免手工抄 ID。
function Show-ChatPickerDialog {
    $rows = @(Get-ChatListRows | Where-Object { $_.Type -eq 'channel' -or $_.Type -eq 'group' })
    if ($rows.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "聊天列表里没有频道或群组。`r`n`r`n请先在主界面点「刷新聊天」，或直接在文本框里填频道 ID / @用户名。",
            '暂无数据', 'OK', 'Information') | Out-Null
        return @()
    }

    $picker = New-Object System.Windows.Forms.Form
    $picker.Text = "选择频道（共 $($rows.Count) 个可勾选）"
    $picker.StartPosition = 'CenterParent'
    $picker.FormBorderStyle = 'Sizable'
    $picker.MinimizeBox = $false
    $picker.ClientSize = New-Object System.Drawing.Size(620, 520)

    $searchLabel = New-Object System.Windows.Forms.Label
    $searchLabel.Text = '筛选'
    $searchLabel.SetBounds(16, 18, 40, 22)
    $picker.Controls.Add($searchLabel)

    $searchBox = New-Object System.Windows.Forms.TextBox
    $searchBox.SetBounds(58, 16, 300, 24)
    $picker.Controls.Add($searchBox)

    $checkAllButton = New-Object System.Windows.Forms.Button
    $checkAllButton.Text = '全选（当前筛选）'
    $checkAllButton.SetBounds(370, 14, 120, 26)
    $picker.Controls.Add($checkAllButton)

    $uncheckAllButton = New-Object System.Windows.Forms.Button
    $uncheckAllButton.Text = '全不选'
    $uncheckAllButton.SetBounds(496, 14, 108, 26)
    $picker.Controls.Add($uncheckAllButton)

    $listBox = New-Object System.Windows.Forms.CheckedListBox
    $listBox.CheckOnClick = $true
    $listBox.SetBounds(16, 48, 588, 420)
    $listBox.HorizontalScrollbar = $true
    $picker.Controls.Add($listBox)

    $statusLabel = New-Object System.Windows.Forms.Label
    $statusLabel.ForeColor = [System.Drawing.Color]::Gray
    $statusLabel.SetBounds(16, 474, 300, 20)
    $picker.Controls.Add($statusLabel)

    $okButton = New-Object System.Windows.Forms.Button
    $okButton.Text = '确定'
    $okButton.SetBounds(400, 472, 100, 32)
    $okButton.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $picker.Controls.Add($okButton)

    $pickerCancelButton = New-Object System.Windows.Forms.Button
    $pickerCancelButton.Text = '取消'
    $pickerCancelButton.SetBounds(506, 472, 100, 32)
    $pickerCancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $picker.Controls.Add($pickerCancelButton)
    $picker.CancelButton = $pickerCancelButton

    # 1. 已勾选状态按 ID 记住，重新筛选后仍能恢复，避免筛一次丢一次选择。
    $checked = New-Object 'System.Collections.Generic.HashSet[string]'
    $visibleRows = New-Object System.Collections.ArrayList

    $refreshList = {
        $listBox.BeginUpdate()
        try {
            $listBox.Items.Clear()
            $visibleRows.Clear()
            $keyword = $searchBox.Text.Trim().ToLower()
            foreach ($row in $rows) {
                $name = "$($row.VisibleName)"
                if ($keyword -ne '') {
                    $haystack = ("{0} {1} {2} {3}" -f $row.Id, $row.VisibleName, $row.Username, $row.Type).ToLower()
                    if (-not $haystack.Contains($keyword)) { continue }
                }
                $display = if ([string]::IsNullOrWhiteSpace($name)) { $row.Id } else { "$name  [$($row.Type) $($row.Id)]" }
                [void]$visibleRows.Add($row.Id)
                $index = $listBox.Items.Add($display)
                if ($checked.Contains($row.Id)) { $listBox.SetItemChecked($index, $true) }
            }
        }
        finally {
            $listBox.EndUpdate()
        }
        $statusLabel.Text = ("显示 {0} 个，已勾选 {1} 个" -f $visibleRows.Count, $checked.Count)
    }

    $searchBox.Add_TextChanged({ & $refreshList })

    $checkAllButton.Add_Click({
        for ($i = 0; $i -lt $listBox.Items.Count; $i++) {
            $listBox.SetItemChecked($i, $true)
            if ($i -lt $visibleRows.Count) { [void]$checked.Add($visibleRows[$i]) }
        }
        $statusLabel.Text = ("显示 {0} 个，已勾选 {1} 个" -f $visibleRows.Count, $checked.Count)
    })

    $uncheckAllButton.Add_Click({
        for ($i = 0; $i -lt $listBox.Items.Count; $i++) { $listBox.SetItemChecked($i, $false) }
        $checked.Clear()
        $statusLabel.Text = ("显示 {0} 个，已勾选 {1} 个" -f $visibleRows.Count, $checked.Count)
    })

    # 2. CheckedListBox 的勾选是延迟提交的：点完立刻点确定时 ItemCheck 可能还没触发，
    #    所以在关闭时再统一遍历一次真实状态，与 $checked 集合合并。
    $picker.Add_FormClosing({
        for ($i = 0; $i -lt $listBox.Items.Count; $i++) {
            $id = $visibleRows[$i]
            if ($listBox.GetItemChecked($i)) { [void]$checked.Add($id) } else { [void]$checked.Remove($id) }
        }
    })

    & $refreshList

    $result = $picker.ShowDialog($form)
    if ($result -ne [System.Windows.Forms.DialogResult]::OK) {
        return @()
    }

    # 3. 按原始列表顺序返回，保证结果可预期。
    $selected = @()
    foreach ($row in $rows) {
        if ($checked.Contains($row.Id)) { $selected += $row.Id }
    }
    return $selected
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-12-03 23:40:00 批量设管理员对话框：给一批已存在的频道统一添加同一组管理员。
#   频道来源两条路：从 chats.txt 勾选，或直接粘贴 ID / @用户名 / 标题。
function Show-BatchAdminDialog {
    if (-not (Test-Path -LiteralPath $script:TgmExe)) {
        [System.Windows.Forms.MessageBox]::Show(
            "未找到频道管理工具：$($script:TgmExe)`r`n`r`n首次使用需要在项目根执行：`r`n  cd tools\tgm`r`n  go build -o tgm.exe .",
            '工具缺失', 'OK', 'Warning') | Out-Null
        return
    }

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = '批量设管理员'
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ClientSize = New-Object System.Drawing.Size(600, 586)

    $channelsLabel = New-Object System.Windows.Forms.Label
    $channelsLabel.Text = '目标频道（每行一个）'
    $channelsLabel.SetBounds(16, 16, 200, 22)
    $dialog.Controls.Add($channelsLabel)

    $channelsInput = New-Object System.Windows.Forms.TextBox
    $channelsInput.Multiline = $true
    $channelsInput.ScrollBars = 'Vertical'
    $channelsInput.SetBounds(16, 40, 462, 120)
    $dialog.Controls.Add($channelsInput)

    # 1. 粘贴自动断行：逗号/分号/制表符、紧贴的 -100 频道 ID 与 @用户名 都拆成一行一个。
    #    放在数量提示之前挂载，保证提示里的"已填 N 个"读到的是断好的文本。
    $channelsInput.Add_TextChanged({
        param($sender, $e)
        if ($null -eq $sender) { $sender = $this }
        if ($null -eq $sender) { return }
        $normalized = ConvertTo-SplitInputText -Text $sender.Text -Channels
        if ($normalized -ne $sender.Text) {
            $sender.Text = $normalized
            $sender.SelectionStart = $sender.TextLength
        }
    })

    $pickButton = New-Object System.Windows.Forms.Button
    $pickButton.Text = '从聊天列表选择'
    $pickButton.SetBounds(486, 40, 98, 30)
    $dialog.Controls.Add($pickButton)

    $clearChannelsButton = New-Object System.Windows.Forms.Button
    $clearChannelsButton.Text = '清空'
    $clearChannelsButton.SetBounds(486, 76, 98, 26)
    $dialog.Controls.Add($clearChannelsButton)

    $channelsHint = New-Object System.Windows.Forms.Label
    $channelsHint.ForeColor = [System.Drawing.Color]::Gray
    $channelsHint.SetBounds(16, 164, 568, 20)
    $channelsHint.Text = '支持 ID（-100）、@用户名、t.me、标题；粘贴逗号/换行自动断行；已填 0 个'
    $dialog.Controls.Add($channelsHint)

    $adminsLabel = New-Object System.Windows.Forms.Label
    $adminsLabel.Text = '要添加的管理员（每行一个）'
    $adminsLabel.SetBounds(16, 190, 300, 22)
    $dialog.Controls.Add($adminsLabel)

    $adminsInput = New-Object System.Windows.Forms.TextBox
    $adminsInput.Multiline = $true
    $adminsInput.ScrollBars = 'Vertical'
    $adminsInput.SetBounds(16, 214, 568, 70)
    $dialog.Controls.Add($adminsInput)

    # 2. 管理员框同样自动断行（管理员是用户，不按 -100 切）。
    $adminsInput.Add_TextChanged({
        param($sender, $e)
        if ($null -eq $sender) { $sender = $this }
        if ($null -eq $sender) { return }
        $normalized = ConvertTo-SplitInputText -Text $sender.Text
        if ($normalized -ne $sender.Text) {
            $sender.Text = $normalized
            $sender.SelectionStart = $sender.TextLength
        }
    })

    $adminsHint = New-Object System.Windows.Forms.Label
    $adminsHint.ForeColor = [System.Drawing.Color]::Gray
    $adminsHint.SetBounds(16, 286, 568, 20)
    $adminsHint.Text = '支持 @用户名、t.me、数字 ID；粘贴逗号/换行自动断行；所有频道共用同一组'
    $dialog.Controls.Add($adminsHint)

    $presetLabel = New-Object System.Windows.Forms.Label
    $presetLabel.Text = '权限档位'
    $presetLabel.SetBounds(16, 312, 80, 22)
    $dialog.Controls.Add($presetLabel)

    $presetBox = New-Object System.Windows.Forms.ComboBox
    $presetBox.DropDownStyle = 'DropDownList'
    [void]$presetBox.Items.AddRange(@('只读管理', '常规管理', '完整管理'))
    $presetBox.SelectedIndex = 2
    $presetBox.SetBounds(100, 310, 140, 24)
    $dialog.Controls.Add($presetBox)

    $rankLabel = New-Object System.Windows.Forms.Label
    $rankLabel.Text = '头衔'
    $rankLabel.SetBounds(260, 312, 50, 22)
    $dialog.Controls.Add($rankLabel)

    $rankInput = New-Object System.Windows.Forms.TextBox
    $rankInput.SetBounds(310, 310, 274, 24)
    $rankInput.MaxLength = 16
    $dialog.Controls.Add($rankInput)

    $rightsGroup = New-Object System.Windows.Forms.GroupBox
    $rightsGroup.Text = '管理员权限（完整管理 = 频道可授予的 13 项；修改后覆盖档位）'
    $rightsGroup.SetBounds(16, 344, 568, 186)
    $dialog.Controls.Add($rightsGroup)

    $rightsItems = Get-AdminRightItems -Columns 3 -Rows 6 -ColWidth 178
    $rightsChecks = @{}
    foreach ($item in $rightsItems) {
        $check = New-Object System.Windows.Forms.CheckBox
        $check.Text = if ($script:ChannelUnsupportedRightKeys -contains $item.Key) { $item.Text + '（频道不下发）' } else { $item.Text }
        $check.FlatStyle = 'Standard'
        $check.UseVisualStyleBackColor = $true
        $check.SetBounds($item.X, $item.Y, 170, 22)
        $rightsGroup.Controls.Add($check)
        $rightsChecks[$item.Key] = $check
    }

    $allRightKeys = @($rightsItems | ForEach-Object { $_.Key })
    $channelRightKeys = @($allRightKeys | Where-Object { $script:ChannelUnsupportedRightKeys -notcontains $_ })
    $applyPreset = {
        $preset = $presetBox.SelectedIndex
        $enabled = switch ($preset) {
            0 { @() }
            1 { @('change_info', 'post_messages', 'edit_messages', 'delete_messages', 'invite_users', 'manage_call') }
            default { $channelRightKeys }
        }
        foreach ($key in $rightsChecks.Keys) {
            $rightsChecks[$key].Checked = ($enabled -contains $key)
        }
    }
    $presetBox.Add_SelectedIndexChanged({ & $applyPreset })
    & $applyPreset

    $allRightsButton = New-Object System.Windows.Forms.Button
    $allRightsButton.Text = '全部勾选'
    $allRightsButton.SetBounds(474, 156, 84, 24)
    $rightsGroup.Controls.Add($allRightsButton)
    $allRightsButton.Add_Click({
        foreach ($key in $channelRightKeys) {
            if ($rightsChecks.ContainsKey($key)) { $rightsChecks[$key].Checked = $true }
        }
    })

    $noneRightsButton = New-Object System.Windows.Forms.Button
    $noneRightsButton.Text = '全部取消'
    $noneRightsButton.SetBounds(384, 156, 84, 24)
    $rightsGroup.Controls.Add($noneRightsButton)
    $noneRightsButton.Add_Click({
        foreach ($key in $rightsChecks.Keys) { $rightsChecks[$key].Checked = $false }
    })

    $dryRunCheck = New-Object System.Windows.Forms.CheckBox
    $dryRunCheck.Text = '仅解析校验，不实际设置（推荐先跑一次）'
    $dryRunCheck.SetBounds(16, 540, 300, 22)
    $dialog.Controls.Add($dryRunCheck)

    $runButton = New-Object System.Windows.Forms.Button
    $runButton.Text = '开始设置'
    $runButton.SetBounds(370, 534, 100, 32)
    $dialog.Controls.Add($runButton)

    $cancelButton = New-Object System.Windows.Forms.Button
    $cancelButton.Text = '取消'
    $cancelButton.SetBounds(480, 534, 100, 32)
    $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dialog.Controls.Add($cancelButton)
    $dialog.CancelButton = $cancelButton

    # 1. 频道数量实时提示：粘贴一大段时能立刻看出是否多贴了行。
    $updateChannelCount = {
        $lines = @()
        foreach ($line in (Split-ChannelInputLines $channelsInput.Text)) {
            $trimmed = $line.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) { $lines += $trimmed }
        }
        $channelsHint.Text = ("支持 ID（-100）、@用户名、t.me、标题；粘贴逗号/换行自动断行；已填 {0} 个" -f $lines.Count)
    }
    $channelsInput.Add_TextChanged({ & $updateChannelCount })
    & $updateChannelCount

    $pickButton.Add_Click({
        $selected = Show-ChatPickerDialog
        if ($null -eq $selected -or $selected.Count -eq 0) { return }
        # 2. 追加而不是覆盖：用户可以先手填几个 ID，再从列表补充。
        $existing = @()
        foreach ($line in (Split-ChannelInputLines $channelsInput.Text)) {
            $trimmed = $line.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) { $existing += $trimmed }
        }
        $merged = @($existing)
        foreach ($id in $selected) {
            if ($existing -notcontains $id) { $merged += $id }
        }
        $channelsInput.Text = ($merged -join "`r`n")
        & $updateChannelCount
    })

    $clearChannelsButton.Add_Click({
        $channelsInput.Text = ''
        & $updateChannelCount
    })

    $runButton.Add_Click({
        $channelLines = @()
        foreach ($line in (Split-ChannelInputLines $channelsInput.Text)) {
            $trimmed = $line.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) { $channelLines += $trimmed }
        }
        if ($channelLines.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show('请至少填写一个目标频道。', '提示', 'OK', 'Information') | Out-Null
            $channelsInput.Focus()
            return
        }

        $adminLines = @()
        foreach ($line in (Split-AdminInputLines $adminsInput.Text)) {
            $trimmed = $line.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) { $adminLines += $trimmed }
        }
        if ($adminLines.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show('请填写要添加的管理员。', '提示', 'OK', 'Information') | Out-Null
            $adminsInput.Focus()
            return
        }

        # 1. 写操作前二次确认：批量改权限影响面大，数量与清单必须让用户看见。
        if (-not $dryRunCheck.Checked) {
            $previewChannels = ($channelLines | Select-Object -First 8) -join "`r`n"
            if ($channelLines.Count -gt 8) { $previewChannels += "`r`n…" }
            $confirmText = "即将给 $($channelLines.Count) 个频道添加 $($adminLines.Count) 个管理员：`r`n`r`n$previewChannels`r`n`r`n管理员：$($adminLines -join '、')`r`n`r`n确定继续吗？"
            $confirm = [System.Windows.Forms.MessageBox]::Show($confirmText, '确认批量设置', 'YesNo', 'Question')
            if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }

        # 2. 频道列表走临时文件而不是命令行参数：几百个 ID 放命令行会超出 Windows 上限（约 32767 字符）。
        $tempFile = Join-Path ([System.IO.Path]::GetTempPath()) ("tgm-channels-{0}.txt" -f [Guid]::NewGuid().ToString('N'))
        try {
            [System.IO.File]::WriteAllText($tempFile, ($channelLines -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        }
        catch {
            [System.Windows.Forms.MessageBox]::Show("写入临时频道列表失败：$($_.Exception.Message)", '错误', 'OK', 'Error') | Out-Null
            return
        }

        $arguments = @('channel', 'addadmins', '--channels-file', $tempFile, '--json')
        $arguments += @('--admins', ($adminLines -join ','))
        $presetName = switch ($presetBox.SelectedIndex) { 0 { 'readonly' } 1 { 'standard' } default { 'full' } }
        $arguments += @('--preset', $presetName)

        # 3. 细粒度权限只在用户改动过时下发，与新建频道保持同一套判断。
        $overrides = @()
        foreach ($item in $rightsItems) {
            $check = $rightsChecks[$item.Key]
            $presetDefault = switch ($presetName) {
                'readonly' { $false }
                'standard' { $item.Key -in @('change_info', 'post_messages', 'edit_messages', 'delete_messages', 'invite_users', 'manage_call') }
                default { $script:ChannelUnsupportedRightKeys -notcontains $item.Key }
            }
            if ($check.Checked -ne $presetDefault) {
                $overrides += ("{0}={1}" -f $item.Key, $check.Checked.ToString().ToLower())
            }
        }
        if ($overrides.Count -gt 0) { $arguments += @('--rights', ($overrides -join ',')) }
        if (-not [string]::IsNullOrWhiteSpace($rankInput.Text)) {
            $arguments += @('--rank', $rankInput.Text.Trim())
        }
        if ($dryRunCheck.Checked) { $arguments += '--dry-run' }

        # 4. 整体超时按频道数放大：每个频道约 40 秒（连接 35 秒兜底 + 请求），
        #    下限 300 秒。不传的话 tgm 默认 300 秒，20 个频道会中途被硬切断。
        $adminTimeoutSec = [Math]::Max(300, $channelLines.Count * 40)
        $arguments += @('--timeout', [string]$adminTimeoutSec)

        $arguments += @('--session', (Join-Path $Script:StoragePath $Script:Namespace))
        $proxy = Get-ProxyArguments
        $proxyIndex = [array]::IndexOf($proxy, '--proxy')
        if ($proxyIndex -ge 0 -and ($proxyIndex + 1) -lt $proxy.Count) {
            $arguments += @('--proxy', $proxy[$proxyIndex + 1])
        }

        $dialog.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $runButton.Enabled = $false
        try {
            Add-Log ("执行命令：tgm channel addadmins --channels-file <临时文件，{0} 个频道> --admins {1}" -f $channelLines.Count, ($adminLines -join ','))
            # 5. 先说明整体预算：tgm 连续几十秒没有新输出属正常（建连、读管理员表），
            #    提前告知可避免把"正常等待"误判成"卡死"。
            Add-Log ("整体超时 {0} 秒；期间若长时间无新日志，说明正在建连或等待 Telegram 回包。" -f $adminTimeoutSec)
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $script:TgmExe
            $psi.Arguments = Join-ProcessArguments $arguments
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

            $process = [System.Diagnostics.Process]::Start($psi)
            # 1. 批量设管理员同样是长任务，逐行流式回显，避免整批结束才看到日志。
            $stdout = Receive-ProcessStreaming $process $dialog
            if ($dialog.IsDisposed) {
                Add-Log '已关闭批量设管理员窗口：设置进程已终止，已完成的授权仍然有效。'
                return
            }

            $result = $null
            if (-not [string]::IsNullOrWhiteSpace($stdout)) {
                try { $result = $stdout | ConvertFrom-Json }
                catch {
                    foreach ($line in ($stdout -split "[`r`n]+")) {
                        Add-ProcessLine $line
                    }
                }
            }

            if ($null -eq $result) {
                [System.Windows.Forms.MessageBox]::Show("设置失败，未收到有效结果。`r`n`r`n详情见日志窗口。", '失败', 'OK', 'Error') | Out-Null
                return
            }

            $items = @($result.channels | Where-Object { $null -ne $_ })
            $okItems = @($items | Where-Object { -not $_.error })
            $badItems = @($items | Where-Object { $_.error })
            # 5. Telegram 只允许授予自己拥有的权限：被下调的频道必须显式提示，
            #    否则用户会以为"全权限已下发"，而实际少了置顶消息/匿名发言/管理话题。
            $downgradedItems = @($items | Where-Object { $null -ne $_.downgraded -and @($_.downgraded).Count -gt 0 })

            $summary = if ($result.dry_run) {
                "试运行完成：可定位 $($okItems.Count) / 共 $($items.Count) 个频道（未做任何修改）"
            }
            else {
                "批量设置完成：频道成功 $($okItems.Count) / 共 $($items.Count)"
            }

            foreach ($c in $items) {
                $name = if ($c.title) { $c.title } else { $c.input }
                if (-not $c.error) {
                    if ($result.dry_run) {
                        $summary += "`r`n`r`n✓ $name`r`n   ID：$($c.channel_id)"
                        Add-Log ("[可定位] {0}（ID {1}）" -f $name, $c.channel_id)
                    }
                    else {
                        $detail = "管理员成功 $($c.success_count)/$(@($c.admins).Count)"
                        if ($c.skipped_count -gt 0) {
                            $detail += "（其中 $($c.skipped_count) 个已具备权限、跳过）"
                        }
                        if ($null -ne $c.downgraded -and @($c.downgraded).Count -gt 0) {
                            $detail += "；少授：$((ConvertTo-AdminRightLabels $c.downgraded) -join '、')"
                        }
                        $summary += "`r`n`r`n✓ $name（ID $($c.channel_id)）  $detail"
                        Add-Log ("[成功] {0}（ID {1}）{2}" -f $name, $c.channel_id, $detail)
                    }
                }
                else {
                    $summary += "`r`n`r`n✗ $name`r`n   原因：$($c.error)"
                    Add-Log ("[失败] {0}：{1}" -f $name, $c.error)
                }
            }
            if ($result.error) { $summary += "`r`n`r`n整体中断：$($result.error)" }
            if ($downgradedItems.Count -gt 0) {
                $summary += "`r`n`r`n注意：$($downgradedItems.Count) 个频道因当前账号自身缺少部分权限，只下发了它能授予的那部分。`r`n要用完整权限授权，请改用频道创建者账号执行。"
                Add-Log ("[提示] {0} 个频道有权限被下调：当前账号在这些频道不是创建者，只能授予自己拥有的权限。" -f $downgradedItems.Count)
            }

            $title = if ($badItems.Count -eq 0) { '完成' } else { '部分失败' }
            $icon = if ($badItems.Count -eq 0) { 'Information' } else { 'Warning' }
            [System.Windows.Forms.MessageBox]::Show($summary, $title, 'OK', $icon) | Out-Null

            # 4. 只有全部成功才关闭对话框；有失败时留在界面，方便调整后重试。
            if ($badItems.Count -eq 0) {
                $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $dialog.Close()
            }
        }
        catch {
            Add-Log ("调用频道管理工具失败：{0}" -f $_.Exception.Message)
            [System.Windows.Forms.MessageBox]::Show("调用失败：$($_.Exception.Message)", '错误', 'OK', 'Error') | Out-Null
        }
        finally {
            # 1. 用户中途关窗时对话框可能已释放，恢复动作各自兜底；临时文件始终清理。
            try { $runButton.Enabled = $true } catch { }
            try { $dialog.Cursor = [System.Windows.Forms.Cursors]::Default } catch { }
            if (Test-Path -LiteralPath $tempFile) { Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue }
        }
    })

    [void]$dialog.ShowDialog($form)
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-12-06 16:45:00 新增多目标转发对话框：一份 JSON 同时发往多个目标，
#   两种分发方式（每个目标都发全部 / 轮询分发不重复），并发上限可调。
function Show-MultiTargetDialog {
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = '多目标转发'
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ClientSize = New-Object System.Drawing.Size(600, 352)

    $targetsLabel = New-Object System.Windows.Forms.Label
    $targetsLabel.Text = '目标列表（每行一个）'
    $targetsLabel.SetBounds(16, 14, 200, 22)
    $dialog.Controls.Add($targetsLabel)

    $targetsInput = New-Object System.Windows.Forms.TextBox
    $targetsInput.Multiline = $true
    $targetsInput.ScrollBars = 'Vertical'
    $targetsInput.SetBounds(16, 38, 568, 104)
    $dialog.Controls.Add($targetsInput)

    # 1. 与批量设管理员共用同一套断行规则：粘贴逗号/制表符/紧贴的 -100 ID 都自动拆成一行一个。
    $targetsInput.Add_TextChanged({
        param($sender, $e)
        if ($null -eq $sender) { $sender = $this }
        if ($null -eq $sender) { return }
        $normalized = ConvertTo-SplitInputText -Text $sender.Text -Channels
        if ($normalized -ne $sender.Text) {
            $sender.Text = $normalized
            $sender.SelectionStart = $sender.TextLength
            return
        }
        if ($script:MultiTargetSummary) { & $script:MultiTargetSummary }
    })

    $targetsHint = New-Object System.Windows.Forms.Label
    $targetsHint.ForeColor = [System.Drawing.Color]::Gray
    $targetsHint.SetBounds(16, 146, 568, 20)
    $targetsHint.Text = '支持 ID（-100）、@用户名、t.me、标题；粘贴逗号/换行自动断行；已填 0 个'
    $dialog.Controls.Add($targetsHint)

    $modeLabel = New-Object System.Windows.Forms.Label
    $modeLabel.Text = '分发方式'
    $modeLabel.SetBounds(16, 176, 70, 22)
    $dialog.Controls.Add($modeLabel)

    $targetModeBox = New-Object System.Windows.Forms.ComboBox
    $targetModeBox.DropDownStyle = 'DropDownList'
    [void]$targetModeBox.Items.AddRange(@('每个目标都发全部（消息重复）', '轮询分发（消息不重复）'))
    # 2026-12-07 默认改为「轮询分发（消息不重复）」：多目标场景下重复发送会让同一批消息刷到
    #   多个目标，实际需求多数是分摊而非广播，故把不重复的分发方式设为默认项。
    $targetModeBox.SelectedIndex = 1
    $targetModeBox.SetBounds(86, 174, 300, 24)
    $dialog.Controls.Add($targetModeBox)

    $parallelLabel = New-Object System.Windows.Forms.Label
    $parallelLabel.Text = '并发数'
    $parallelLabel.SetBounds(400, 176, 56, 22)
    $dialog.Controls.Add($parallelLabel)

    # 2. 并发数上限按目标数量裁剪：同一目标的批必须串行，超过目标数没有额外收益。
    $parallelBox = New-Object System.Windows.Forms.NumericUpDown
    $parallelBox.Minimum = 1
    $parallelBox.Maximum = 8
    $parallelBox.Value = 3
    $parallelBox.SetBounds(462, 174, 60, 24)
    $dialog.Controls.Add($parallelBox)

    $modeHint = New-Object System.Windows.Forms.Label
    $modeHint.ForeColor = [System.Drawing.Color]::Gray
    $modeHint.SetBounds(16, 204, 568, 34)
    $dialog.Controls.Add($modeHint)

    $planLabel = New-Object System.Windows.Forms.Label
    $planLabel.SetBounds(16, 244, 568, 42)
    $dialog.Controls.Add($planLabel)

    $dryRunCheck = New-Object System.Windows.Forms.CheckBox
    $dryRunCheck.Text = '先试转发（不实际发送）'
    $dryRunCheck.SetBounds(16, 298, 200, 22)
    $dialog.Controls.Add($dryRunCheck)

    $runButton = New-Object System.Windows.Forms.Button
    $runButton.Text = '开始转发'
    $runButton.SetBounds(396, 294, 96, 28)
    $dialog.Controls.Add($runButton)

    $cancelButton = New-Object System.Windows.Forms.Button
    $cancelButton.Text = '取消'
    $cancelButton.SetBounds(502, 294, 82, 28)
    $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dialog.Controls.Add($cancelButton)
    $dialog.CancelButton = $cancelButton

    # 3. 条数在打开对话框时读一次：大文件解析 JSON 很慢，放在 TextChanged 里会让输入卡顿。
    $planTotal = Get-SelectedExportTotalCount

    $script:MultiTargetSummary = {
        $lines = @($targetsInput.Text -split "[`r`n]+" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $targetsHint.Text = ("支持 ID（-100）、@用户名、t.me、标题；粘贴逗号/换行自动断行；已填 {0} 个" -f $lines.Count)
        $roundRobin = $targetModeBox.SelectedIndex -eq 1
        $modeHint.Text = if ($roundRobin) {
            '轮询分发：第 1 条→目标1、第 2 条→目标2……按序轮转，目标之间不重复，每个目标约拿到 总数/目标数 条。'
        }
        else {
            '全部重复：每个目标都收到这 N 条，目标之间内容相同，适合一次上新到多个频道。'
        }

        $targetCount = $lines.Count
        if ($targetCount -eq 0 -or $planTotal -lt 1) {
            $planLabel.Text = '计划：先选好「转发内容」，并至少填写一个目标。'
            return
        }
        $batchText = "每批 $([int]$batchSizeBox.Value) 条、批次间隔 $([int]$delayBox.Value) 秒沿用主界面设置"
        if ($roundRobin) {
            $each = [int][Math]::Floor($planTotal / $targetCount)
            $extra = $planTotal % $targetCount
            $detail = if ($extra -gt 0) { "前 $extra 个目标各 $($each + 1) 条，其余各 $each 条" } else { "每个目标各 $each 条" }
            $planLabel.Text = ("计划：{0} 条 → {1} 个目标（轮询，不重复）；{2}；{3}。" -f $planTotal, $targetCount, $detail, $batchText)
        }
        else {
            $planLabel.Text = ("计划：{0} 条 → {1} 个目标（每个都收全部）；合计发送 {2} 条；{3}。" -f $planTotal, $targetCount, ($planTotal * $targetCount), $batchText)
        }
    }
    $targetModeBox.Add_SelectedIndexChanged({ & $script:MultiTargetSummary })
    $parallelBox.Add_ValueChanged({ & $script:MultiTargetSummary })
    & $script:MultiTargetSummary

    $runButton.Add_Click({
        $export = Get-ExportPath
        if (-not (Test-Path -LiteralPath $export)) {
            [System.Windows.Forms.MessageBox]::Show("找不到导出的 JSON：$export`r`n`r`n请先导出群组/频道或收藏夹。", '提示', 'OK', 'Warning') | Out-Null
            return
        }
        $total = Get-RequiredForwardTotalCount
        if ($total -lt 1) {
            return
        }

        $lines = @($targetsInput.Text -split "[`r`n]+" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($lines.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show('请至少填写一个目标群组/频道。', '提示', 'OK', 'Information') | Out-Null
            $targetsInput.Focus()
            return
        }

        # 1. 逐个目标过一遍 tdl 能识别的格式：中文标题、乱贴的链接在这里拦住，避免几百批全跑空。
        $resolvedTargets = New-Object System.Collections.Generic.List[string]
        $invalidTargets = New-Object System.Collections.Generic.List[string]
        $seen = @{}
        foreach ($line in $lines) {
            $value = Resolve-ChatInput $line
            if (-not (Test-ChatIdentifier $value)) {
                $invalidTargets.Add($line)
                continue
            }
            $key = $value.ToLowerInvariant()
            if ($seen.ContainsKey($key)) {
                continue
            }
            $seen[$key] = $true
            $resolvedTargets.Add($value)
        }
        if ($invalidTargets.Count -gt 0) {
            $preview = ($invalidTargets | Select-Object -First 6) -join "`r`n"
            if ($invalidTargets.Count -gt 6) { $preview += "`r`n…" }
            $hint = "以下目标无法识别（tdl 只接受频道 ID、@用户名或 t.me 链接）：`r`n`r`n$preview`r`n`r`n请先在「普通群组/频道」下拉里搜索选中（选项自带 ID）后再粘贴到这里。"
            [System.Windows.Forms.MessageBox]::Show($hint, '目标无法识别', 'OK', 'Warning') | Out-Null
            return
        }
        if ($resolvedTargets.Count -eq 0) {
            return
        }
        if ($resolvedTargets.Count -lt $lines.Count) {
            Add-Log ("多目标清单已去重：{0} 行 → {1} 个目标（重复目标只发一次）" -f $lines.Count, $resolvedTargets.Count)
        }

        $splitMode = if ($targetModeBox.SelectedIndex -eq 1) { 'roundrobin' } else { 'fanout' }
        $modeText = if ($splitMode -eq 'roundrobin') { '轮询分发（目标之间不重复）' } else { '每个目标都发全部（消息重复）' }
        $maxParallel = [Math]::Min([int]$parallelBox.Value, $resolvedTargets.Count)
        if ($resolvedTargets.Count -eq 1) {
            Add-Log '目标只有 1 个：本次等同于普通转发，两种分发方式结果相同。'
        }

        if (-not $dryRunCheck.Checked) {
            $preview = ($resolvedTargets | Select-Object -First 8) -join "`r`n"
            if ($resolvedTargets.Count -gt 8) { $preview += "`r`n…" }
            $confirmText = "即将把 $total 条以「$modeText」发往 $($resolvedTargets.Count) 个目标（并发 $maxParallel）：`r`n`r`n$preview`r`n`r`n确定继续吗？"
            if (-not (Confirm-Action '确认多目标转发' $confirmText)) {
                return
            }
        }

        Add-Log ("多目标转发：{0}；目标 {1} 个；并发 {2}；{3}" -f $modeText, $resolvedTargets.Count, $maxParallel, $(if ($dryRunCheck.Checked) { '试转发' } else { '正式转发' }))
        $started = Start-GuiJob '多目标转发' $multiTargetForwardJobScript @(
            $Script:Tdl, $Script:Storage, $Script:StoragePath, $Script:Namespace, $Script:DataDir, $export,
            ($resolvedTargets -join "`n"), $splitMode, $total,
            ([int]$batchSizeBox.Value), (Get-SelectedForwardMode), [bool]$dryRunCheck.Checked,
            [bool]$reverseCheck.Checked, [bool]$silentCheck.Checked,
            ([int]$delayBox.Value), [bool]$skipHistoryCheck.Checked,
            (Get-ProxyArguments), (Get-ActiveTdlPidPath), $script:TdlBatchTimeoutSeconds, $maxParallel,
            $script:ForwardSegmentSize, $script:ForwardSegmentDelaySeconds,
            # 2026-12-06 限流退避参数与 tdl 速率控制。
            $script:FloodWaitBaseSeconds, $script:FloodWaitMaxSeconds, $script:FloodWaitThreshold,
            $script:TdlForwardThreads, 1, $script:TdlForwardDelayMilliseconds
        )
        if ($started) {
            $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dialog.Close()
        }
    })

    [void]$dialog.ShowDialog($form)
    $script:MultiTargetSummary = $null
}

$batchAdminButton.Add_Click({
    Show-BatchAdminDialog
})

$multiTargetButton.Add_Click({
    Show-MultiTargetDialog
})

$form.Add_FormClosing({
    if ($script:CurrentJob) {
        $result = [System.Windows.Forms.MessageBox]::Show('当前还有任务正在执行，确定要关闭窗口吗？', '确认关闭', 'YesNo', 'Warning')
        if ($result -ne [System.Windows.Forms.DialogResult]::Yes) {
            $_.Cancel = $true
            return
        }
        Stop-CurrentJob
    }
    if ($script:LoginProcess -and -not $script:LoginProcess.HasExited) {
        Stop-Process -Id $script:LoginProcess.Id -Force -ErrorAction SilentlyContinue
    }
})

Update-LoginStateUi
if (Test-LoginSession) {
    Add-Log '界面已启动。已检测到本地登录记录，可直接刷新聊天并导出消息。'
}
else {
    Add-Log '界面已启动。未检测到本地登录记录，请先扫码登录。'
}
Update-ExportModeControls
Refresh-ChatComboOptions
Refresh-ExportRecordOptions
# 2. 启动时先加载 settings.json 再回填界面，并把生效值写进日志，便于用户核对。
Import-Timeouts
& $applyTimeoutsToUi

# 3. 崩溃追溯：WinForms 里未处理的异常默认只弹"继续/退出"框，用户点退出后窗口消失且不留痕迹。
#    这里把三处异常出口都写进 crash.log，并同步一条到界面日志（界面已失效时自动跳过）。
function Write-CrashRecord {
    param([string] $Source, $Exception)

    $lines = @(
        ('=' * 72)
        ("时间：{0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
        ("来源：{0}" -f $Source)
        ("异常：{0}" -f $Exception.GetType().FullName)
        ("消息：{0}" -f $Exception.Message)
        ("调用栈：{0}" -f $Exception.StackTrace)
    )
    if ($Exception.InnerException) {
        $lines += ("内层异常：{0}" -f $Exception.InnerException.Message)
    }
    if ($Exception -is [System.Management.Automation.RuntimeException] -and $Exception.ErrorRecord) {
        $lines += ("脚本位置：{0}" -f $Exception.ErrorRecord.InvocationInfo.PositionMessage)
    }
    try {
        [System.IO.File]::AppendAllText($script:CrashLogPath, ($lines -join [Environment]::NewLine) + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    }
    catch {
    }
    Add-Log ("未处理异常（{0}）：{1}，详情见 {2}" -f $Source, $Exception.Message, $script:CrashLogPath)
}

[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $eventArgs)
    Write-CrashRecord 'ThreadException' $eventArgs.Exception
    [System.Windows.Forms.MessageBox]::Show(
        ("界面线程异常：`r`n{0}`r`n`r`n详细信息已写入：`r`n{1}" -f $eventArgs.Exception.Message, $script:CrashLogPath),
        '程序异常', 'OK', 'Error') | Out-Null
})

[System.AppDomain]::CurrentDomain.add_UnhandledException({
    param($sender, $eventArgs)
    Write-CrashRecord 'UnhandledException' $eventArgs.ExceptionObject
})

Add-Log ("当前超时配置：{0}" -f (Format-TimeoutSummary))
try {
    [System.Windows.Forms.Application]::Run($form)
}
catch {
    Write-CrashRecord 'Application.Run' $_.Exception
    throw
}
finally {
    Add-Log '界面已退出。'
}

