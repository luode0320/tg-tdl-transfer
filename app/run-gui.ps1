. "$PSScriptRoot\_common.ps1"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:MaxLogCharacters = 120000
$script:KeepLogCharacters = 80000
$script:TdlBatchTimeoutSeconds = 180
$script:JobStallTimeoutSeconds = 360
$script:ForwardSegmentSize = 1000
$script:ForwardSegmentDelaySeconds = 10

# [参数] $Text: 写入日志窗口的文本。
# [返回] 无。
# 最近修改时间 2026-05-25 07:05:00 日志超过上限时滚动删除旧内容，只保留最近输出。
function Add-Log {
    param([string] $Text)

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
        $line = "[{0}] {1}{2}" -f (Get-Date -Format 'HH:mm:ss'), $safeText, [Environment]::NewLine
        # 2. 日志窗口滚动保留最近内容，避免清空后用户看不到刚才的批次进度。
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
}

# [参数] 无。
# [返回] 保存当前 GUI 后台 tdl 进程 ID 的文件路径。
# 最近修改时间 2026-05-25 00:35:00 记录 tdl 子进程，避免窗口中途退出后残留进程占用数据库。
function Get-ActiveTdlPidPath {
    return (Join-Path $Script:DataDir 'active-tdl.pid')
}

# [参数] 无。
# [返回] 无。
# 最近修改时间 2026-05-25 00:35:00 清理上次异常退出残留的 tdl 进程。
function Stop-TrackedTdlProcess {
    $pidPath = Get-ActiveTdlPidPath
    if (-not (Test-Path -LiteralPath $pidPath)) {
        return
    }

    $pidText = (Get-Content -LiteralPath $pidPath -Raw -Encoding UTF8).Trim()
    Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
    if ($pidText -notmatch '^\d+$') {
        return
    }

    # 1. 只清理由本 GUI 记录过的 tdl.exe 进程，避免误杀用户手动启动的其它 PowerShell 任务。
    $process = Get-Process -Id ([int]$pidText) -ErrorAction SilentlyContinue
    if ($process -and $process.ProcessName -ieq 'tdl') {
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        Add-Log "已清理上次未退出的 tdl 进程：$($process.Id)"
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
    Set-UiBusy $false
    Add-Log "已停止：$jobName。已成功转发的记录会保留在历史中，下次勾选'跳过已转发'会从剩余记录继续。"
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

# [参数] $Busy: 是否进入任务执行状态。
# [返回] 无。
# 最近修改时间 2026-05-24 23:30:00 保留聊天列表查看和数据目录按钮可用，方便任务中随时查看文件。
function Set-UiBusy {
    param([bool] $Busy)

    $buttons = @(
        $loginButton, $listChatsButton, $exportSavedButton, $exportChatButton,
        $dryRunButton, $forwardButton, $batchForwardButton, $browseExportButton,
        $exportRecordButton, $clearExportButton, $clearHistoryButton, $cliButton
    )
    foreach ($button in $buttons) {
        $button.Enabled = -not $Busy
    }
    if ($stopJobButton) {
        $stopJobButton.Enabled = $Busy
    }
    $progressBar.Style = if ($Busy) { 'Marquee' } else { 'Blocks' }
    $statusLabel.Text = if ($Busy) { "正在执行：$script:CurrentJobName" } else { '空闲' }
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
# [返回] 当前代理参数数组；未填写时返回空数组。
# 最近修改时间 2026-05-24 22:45:00 增加 GUI 代理配置，解决 Telegram 登录拿不到二维码的问题。
function Get-ProxyArguments {
    $proxy = $proxyBox.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($proxy)) {
        return @()
    }

    return @('--proxy', $proxy)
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

# [参数] 无。
# [返回] 聊天列表文件完整路径。
# 最近修改时间 2026-05-24 23:25:00 新增聊天列表窗口复用的路径入口。
function Get-ChatListPath {
    return (Join-Path $Script:DataDir 'chats.txt')
}

# [参数] $Line: chats.txt 中的一行固定宽度文本。
# [返回] 拆分后的聊天列表字段对象，无法解析时返回 null。
# 最近修改时间 2026-05-25 00:05:00 新增聊天列表表格解析，避免只用文本框显示。
function ConvertFrom-ChatListLine {
    param([string] $Line)

    if ([string]::IsNullOrWhiteSpace($Line) -or $Line -match '^\s*ID\s+Type\s+VisibleName\s+Username\s+Topics\s*$') {
        return $null
    }

    # 1. tdl chat ls 输出是固定宽度表格，按两个及以上空格切分可保留中文名称中的单空格。
    $parts = @($Line -split '\s{2,}' | Where-Object { $_ -ne '' })
    if ($parts.Count -lt 2) {
        return $null
    }

    [pscustomobject]@{
        Id = $parts[0].Trim()
        Type = $parts[1].Trim()
        VisibleName = if ($parts.Count -ge 3) { $parts[2].Trim() } else { '' }
        Username = if ($parts.Count -ge 4) { $parts[3].Trim() } else { '' }
        Topics = if ($parts.Count -ge 5) { ($parts[4..($parts.Count - 1)] -join '  ').Trim() } else { '' }
    }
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

# [参数] $ComboBox: 正在输入搜索词的下拉框。
# [返回] 无。
# 最近修改时间 2026-05-25 01:25:00 输入关键词后立即展开匹配列表，减少用户再点下拉箭头的操作。
function Update-ChatComboSearch {
    param([System.Windows.Forms.ComboBox] $ComboBox)

    if ($script:ChatComboUpdating) {
        return
    }

    $script:ChatComboUpdating = $true
    try {
        $filterText = $ComboBox.Text
        Set-ChatComboItems $ComboBox $script:ChatComboRows $filterText
        # 1. 用户正在输入时直接展示过滤结果；无匹配项则收起，避免空白下拉框误导。
        if ($ComboBox.Focused) {
            $ComboBox.DroppedDown = ($ComboBox.Items.Count -gt 0)
            $ComboBox.SelectionStart = $ComboBox.Text.Length
            $ComboBox.SelectionLength = 0
            [System.Windows.Forms.Cursor]::Current = [System.Windows.Forms.Cursors]::Default
        }
    }
    finally {
        $script:ChatComboUpdating = $false
    }
}

# [参数] $Text: 下拉框当前文本。
# [返回] 如果文本来自下拉选项则返回其中 ID，否则返回原始输入。
# 最近修改时间 2026-05-25 00:25:00 提交给 tdl 前从“名称 | 类型 | ID”显示文本中提取聊天 ID。
function Resolve-ChatInput {
    param([string] $Text)

    $value = $Text.Trim()
    if ($value -match '^.+\s\|\s.+\s\|\s(?<id>-?\d+)(?:\s|$)') {
        return $Matches['id']
    }
    return $value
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
        param($Tdl, $Storage, $Namespace, $ProxyArguments, $TdlArguments, $OutputFile, $ActivePidPath)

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

        # [参数] $FileName: tdl.exe 路径；$Arguments: tdl 参数数组。
        # [返回] 包含退出码、标准输出、标准错误和日志行的对象。
        # 最近修改时间 2026-05-24 23:35:00 使用 UTF-8 解码 tdl 输出，避免中文在 PowerShell 中乱码。
        function Invoke-TdlUtf8 {
            param(
                [string] $FileName,
                [string[]] $Arguments
            )

            $startInfo = New-Object System.Diagnostics.ProcessStartInfo
            $startInfo.FileName = $FileName
            $startInfo.Arguments = Join-NativeArguments $Arguments
            $startInfo.UseShellExecute = $false
            $startInfo.CreateNoWindow = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            # 1. tdl 原生命令输出是 UTF-8，这里绕过 Windows PowerShell 默认代码页，避免中文在写入文件前已经变成乱码。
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
            $process.WaitForExit()

            try {
                return [pscustomobject]@{
                    ExitCode = $process.ExitCode
                    StdOut = $stdoutTask.Result
                    StdErr = $stderrTask.Result
                    Lines = @((Split-ProcessTextLines $stdoutTask.Result) + (Split-ProcessTextLines $stderrTask.Result))
                }
            }
            finally {
                if ($ActivePidPath) {
                    Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
                }
                $process.Dispose()
            }
        }

        $arguments = @('--storage', $Storage, '--ns', $Namespace) + $ProxyArguments + $TdlArguments
        Write-Output ("执行命令：tdl {0}" -f ($TdlArguments -join ' '))
        $result = Invoke-TdlUtf8 $Tdl $arguments
        foreach ($line in $result.Lines) {
            Write-Output $line.ToString()
        }
        if ($OutputFile -and $result.ExitCode -eq 0) {
            $result.StdOut | Set-Content -LiteralPath $OutputFile -Encoding UTF8
            Write-Output "输出文件：$OutputFile"
        }
        if ($result.ExitCode -ne 0) {
            throw "tdl 执行失败，退出码：$($result.ExitCode)"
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
            $SegmentSize, $SegmentDelaySeconds
        )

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
        function Select-ImportantTdlLines {
            param([object[]] $Lines)

            return @($Lines | Where-Object {
                $line = [string]$_
                $line -match '(?i)(error|failed|panic|flood|wait|rpc|timeout|退出码|错误|失败|警告|unauthorized|forbidden|not enough|cannot|can''t)'
            })
        }

        # [参数] $FileName: tdl.exe 路径；$Arguments: tdl 参数数组；$TimeoutSeconds: 单批最长等待秒数。
        # [返回] 包含退出码和日志行的对象。
        # 最近修改时间 2026-05-26 01:05:00 单批超时只返回可重试状态，由外层重新执行当前批次。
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
            $finished = $process.WaitForExit($TimeoutSeconds * 1000)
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
                $stdoutText = if ($stdoutTask.IsCompleted) { $stdoutTask.Result } else { '' }
                $stderrText = if ($stderrTask.IsCompleted) { $stderrTask.Result } else { '' }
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
        Write-Output "自动分段：每 $SegmentSize 条重启节奏，共 $segmentCount 段，段间休息 $SegmentDelaySeconds 秒"
        Write-Output "运行模式：$(if ($DryRun) { '试转发（不会发送到目标群组）' } else { '正式转发（会发送到目标群组）' })"
        Write-Output "历史文件：$historyPath"
        Write-Output "批次目录：$batchRoot"

        $globalBatchIndex = 0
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
                    if ($property.Name -ne 'messages') {
                        $batchPayload[$property.Name] = $property.Value
                    }
                }
                $batchPayload['messages'] = $chunk
                $batchJson = $batchPayload | ConvertTo-Json -Depth 100
                # 1. tdl 的 JSON 流式解析不识别 UTF-8 BOM，批次文件必须写成无 BOM UTF-8。
                [System.IO.File]::WriteAllText($batchPath, $batchJson, (New-Object System.Text.UTF8Encoding -ArgumentList $false))

                Write-Output ("第 {0}/{1} 批：记录 {2}-{3}" -f ($batchIndex + 1), $batchCount, ($start + 1), ($end + 1))
                $tdlArguments = @('--storage', $Storage, '--ns', $Namespace) + $ProxyArguments + @('forward', '--from', $batchPath, '--to', $Target, '--mode', $Mode)
                if ($DryRun) {
                    $tdlArguments += '--dry-run'
                }
                elseif ($Silent) {
                    $tdlArguments += '--silent'
                }

                $retryCount = 0
                do {
                    $result = Invoke-TdlUtf8 $Tdl $tdlArguments $BatchTimeoutSeconds
                    foreach ($line in $result.Lines) {
                        Write-Output $line.ToString()
                    }
                    if ($result.TimedOut) {
                        $retryCount++
                        if ($ActivePidPath) {
                            Remove-Item -LiteralPath $ActivePidPath -Force -ErrorAction SilentlyContinue
                        }
                        Write-Output ("第 {0}/{1} 批超过 {2} 秒未完成，正在重新执行当前批次，第 {3} 次重试。" -f ($batchIndex + 1), $batchCount, $BatchTimeoutSeconds, $retryCount)
                        Start-Sleep -Seconds ([Math]::Max(3, $DelaySeconds))
                    }
                } while ($result.TimedOut)

                if ($result.RawLineCount -gt 0 -and $result.Lines.Count -eq 0) {
                    Write-Output ("第 {0}/{1} 批完成，tdl 输出 {2} 行进度信息已折叠。" -f ($batchIndex + 1), $batchCount, $result.RawLineCount)
                }
                if ($result.ExitCode -ne 0) {
                    throw "第 $($batchIndex + 1) 批转发失败，退出码：$($result.ExitCode)"
                }

                if (-not $DryRun) {
                    foreach ($message in $chunk) {
                        $historyIds[[string]$message.id] = $true
                    }
                    $history[$historyKey] = @($historyIds.Keys)
                    $history | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $historyPath -Encoding UTF8
                }

                if ($DelaySeconds -gt 0 -and $batchIndex -lt ($batchCount - 1)) {
                    Start-Sleep -Seconds $DelaySeconds
                }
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

        if ($DryRun) {
            Write-Output '试转发完成，没有发送任何消息。'
        }
        else {
            Write-Output "分批转发完成，历史已更新：$historyPath"
        }
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'tdl Telegram 消息批量转发助手'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(980, 760)
$form.MinimumSize = New-Object System.Drawing.Size(920, 700)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

$mainPanel = New-Object System.Windows.Forms.TableLayoutPanel
$mainPanel.Dock = 'Fill'
$mainPanel.RowCount = 5
$mainPanel.ColumnCount = 1
$mainPanel.Padding = New-Object System.Windows.Forms.Padding(12)
$mainPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 132))) | Out-Null
$mainPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 118))) | Out-Null
$mainPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 145))) | Out-Null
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
$proxyLabel.SetBounds(480, 32, 70, 22)
$basicGroup.Controls.Add($proxyLabel)

$proxyBox = New-Object System.Windows.Forms.TextBox
$proxyBox.SetBounds(546, 30, 260, 24)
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
$sourceBox.Add_TextChanged({ Update-ChatComboSearch $sourceBox })
$sourceBox.Add_Enter({ Update-ChatComboSearch $sourceBox })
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
$targetBox.Add_TextChanged({ Update-ChatComboSearch $targetBox })
$targetBox.Add_Enter({ Update-ChatComboSearch $targetBox })
$forwardGroup.Controls.Add($targetBox)

$modeLabel = New-Object System.Windows.Forms.Label
$modeLabel.Text = '转发模式'
$modeLabel.SetBounds(392, 30, 70, 22)
$forwardGroup.Controls.Add($modeLabel)

$modeBox = New-Object System.Windows.Forms.ComboBox
$modeBox.DropDownStyle = 'DropDownList'
$modeBox.Items.AddRange(@('保留来源', '复制内容'))
$modeBox.SelectedIndex = 0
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
$batchSizeBox.Value = 10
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

$clearHistoryButton = New-Object System.Windows.Forms.Button
$clearHistoryButton.Text = '清空历史'
$clearHistoryButton.SetBounds(506, 70, 90, 30)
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
$batchForwardButton.SetBounds(16, 106, 160, 30)
$forwardGroup.Controls.Add($batchForwardButton)

$clearLogButton = New-Object System.Windows.Forms.Button
$clearLogButton.Text = '清空日志'
$clearLogButton.SetBounds(196, 106, 110, 30)
$forwardGroup.Controls.Add($clearLogButton)

$stopJobButton = New-Object System.Windows.Forms.Button
$stopJobButton.Text = '停止转发'
$stopJobButton.SetBounds(326, 106, 110, 30)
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
$script:ExportRecords = @()
$script:PendingExportRecord = $null
$script:SavedExportRangeStart = (Get-Date).Date.AddDays(-7)
$script:SavedExportRangeEnd = Get-Date
$script:ChatExportRangeStart = (Get-Date).Date.AddDays(-7)
$script:ChatExportRangeEnd = Get-Date
$tdlJobScript = New-TdlJobScript
$batchForwardJobScript = New-BatchForwardJobScript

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
        Add-Log $line.ToString()
    }
    if ($output.Count -gt 0) {
        $script:CurrentJobLastOutputAt = Get-Date
    }

    $isForwardJob = $script:CurrentJobName -in @('试转发', '正式转发', '分批转发')
    # 1. 转发任务内部已有单批超时重试，外层不能再因为暂时无输出把整轮转发停掉。
    if ((-not $isForwardJob) -and $script:CurrentJobLastOutputAt -and ((Get-Date) - $script:CurrentJobLastOutputAt).TotalSeconds -gt $script:JobStallTimeoutSeconds) {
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
        foreach ($line in $remaining) {
            Add-Log $line.ToString()
        }
        foreach ($err in $errors) {
            Add-Log "错误：$($err.Exception.Message)"
        }
        if ($script:CurrentJob.State -eq 'Completed') {
            Add-Log "完成：$script:CurrentJobName"
            if ($script:PendingExportRecord -and $finishedJobName -in @('导出收藏夹', '导出指定聊天')) {
                if ($script:PendingExportRecord.TypeFilters) {
                    $filteredCount = Apply-ExportTypeFilter $script:PendingExportRecord.Path @($script:PendingExportRecord.TypeFilters)
                    Add-Log "已按导出类型筛选：$($script:PendingExportRecord.TypeFilterText)，保留 $filteredCount 条。"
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
    # 1. Saved Messages 不指定 --chat 即为收藏夹；根据界面模式拼出 tdl 原生支持的导出类型。
    $arguments = @('chat', 'export', '--all', '--with-content', '--output', $output)
    $modeText = '全部消息'
    if ($savedModeBox.SelectedIndex -eq 1) {
        $arguments = @('chat', 'export', '--type', 'last', '--input', ([string][int]$savedLatestCountBox.Value), '--all', '--with-content', '--output', $output)
        $modeText = "最近 $([int]$savedLatestCountBox.Value) 条"
    }
    elseif ($savedModeBox.SelectedIndex -eq 2) {
        $startSeconds = Convert-DateTimeToUnixSeconds $script:SavedExportRangeStart
        $endSeconds = Convert-DateTimeToUnixSeconds $script:SavedExportRangeEnd
        $arguments = @('chat', 'export', '--type', 'time', '--input', "$startSeconds,$endSeconds", '--all', '--with-content', '--output', $output)
        $modeText = "日期范围 $(Format-ExportTimeRange $script:SavedExportRangeStart $script:SavedExportRangeEnd)"
    }
    $started = Start-GuiJob '导出收藏夹' $tdlJobScript @($Script:Tdl, $Script:Storage, $Script:Namespace, (Get-ProxyArguments), $arguments, $null, (Get-ActiveTdlPidPath))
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
    # 1. 普通群组/频道固定写入默认导出文件，避免用户误把文件名当成业务选项。
    $output = Join-Path $Script:DataDir 'source-chat.json'
    $exportPathBox.Text = $output
    $typeFilters = Get-SelectedExportTypeFilters
    $typeFilterText = Format-ExportTypeFilters $typeFilters
    $arguments = @('chat', 'export', '--chat', $chat, '--all', '--with-content', '--output', $output)
    $modeText = '全部消息'
    if ($exportModeBox.SelectedIndex -eq 1) {
        $arguments = @('chat', 'export', '--chat', $chat, '--type', 'last', '--input', ([string][int]$latestCountBox.Value), '--all', '--with-content', '--output', $output)
        $modeText = "最近 $([int]$latestCountBox.Value) 条"
    }
    elseif ($exportModeBox.SelectedIndex -eq 2) {
        $startSeconds = Convert-DateTimeToUnixSeconds $script:ChatExportRangeStart
        $endSeconds = Convert-DateTimeToUnixSeconds $script:ChatExportRangeEnd
        $arguments = @('chat', 'export', '--chat', $chat, '--type', 'time', '--input', "$startSeconds,$endSeconds", '--all', '--with-content', '--output', $output)
        $modeText = "日期范围 $(Format-ExportTimeRange $script:ChatExportRangeStart $script:ChatExportRangeEnd)"
    }
    $sourceName = Get-ChatDisplayName $sourceBox
    $started = Start-GuiJob '导出指定聊天' $tdlJobScript @($Script:Tdl, $Script:Storage, $Script:Namespace, (Get-ProxyArguments), $arguments, $null, (Get-ActiveTdlPidPath))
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
        $script:ForwardSegmentSize, $script:ForwardSegmentDelaySeconds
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
        $script:ForwardSegmentSize, $script:ForwardSegmentDelaySeconds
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
        $script:ForwardSegmentSize, $script:ForwardSegmentDelaySeconds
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
[System.Windows.Forms.Application]::Run($form)

