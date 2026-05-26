. "$PSScriptRoot\_common.ps1"

$defaultExport = Get-DefaultExportPath
$export = Read-Host "导出的 JSON 路径 [$defaultExport]"
if ([string]::IsNullOrWhiteSpace($export)) {
    $export = $defaultExport
}

if (-not (Test-Path -LiteralPath $export)) {
    throw "找不到导出的 JSON: $export"
}

$payload = Get-Content -LiteralPath $export -Raw -Encoding UTF8 | ConvertFrom-Json
if ($null -eq $payload.id -or $null -eq $payload.messages) {
    throw "导出的 JSON 必须包含 'id' 和 'messages': $export"
}

$messages = @($payload.messages)
if ($messages.Count -eq 0) {
    throw "导出的 JSON 中没有消息: $export"
}

$totalInput = Read-Host "本次要转发多少条记录 [全部 $($messages.Count)]"
if ([string]::IsNullOrWhiteSpace($totalInput)) {
    $total = $messages.Count
}
else {
    $total = [int]$totalInput
}

if ($total -lt 1) {
    throw '转发总条数必须至少为 1。'
}
if ($total -gt $messages.Count) {
    Write-Host "请求转发 $total 条，但导出文件中只有 $($messages.Count) 条。将使用全部可用记录。"
    $total = $messages.Count
}

$batchInput = Read-Host '每批转发多少条 [5]'
if ([string]::IsNullOrWhiteSpace($batchInput)) {
    $batchSize = 5
}
else {
    $batchSize = [int]$batchInput
}

if ($batchSize -lt 1) {
    throw '每批条数必须至少为 1。'
}

$target = Read-Required '目标群组/频道的 username 或 ID'
$historyPath = Join-Path $Script:DataDir 'forward-history.json'
$historyKey = "{0}|{1}" -f $payload.id, $target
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

$clearHistoryChoice = Read-Host '是否先清空当前源到当前目标的转发历史？y/N'
if ($clearHistoryChoice -match '^(y|Y)') {
    $history.Remove($historyKey)
    $history | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $historyPath -Encoding UTF8
}

$skipHistoryChoice = Read-Host '是否跳过已经转发到该目标的记录？Y/n'
$skipForwarded = $skipHistoryChoice -notmatch '^(n|N)'

Write-Host ''
Write-Host '转发模式:'
Write-Host '1. direct - 保留 Telegram 原始转发来源'
Write-Host '2. clone  - 尽量复制/重发内容'
$modeChoice = Read-Host '请选择 [1]'
$mode = 'direct'
if ($modeChoice -eq '2') {
    $mode = 'clone'
}

$dryRunChoice = Read-Host '是否先试转发（不发送）？Y/n'
$dryRun = $dryRunChoice -notmatch '^(n|N)'

$reverseChoice = Read-Host '是否先整体反转选中的记录再分批？y/N'
$reverse = $reverseChoice -match '^(y|Y)'

$silent = $false
if (-not $dryRun) {
    $silentChoice = Read-Host '是否静默发送？y/N'
    $silent = $silentChoice -match '^(y|Y)'
}

$delayInput = Read-Host '每批之间等待多少秒 [0]'
if ([string]::IsNullOrWhiteSpace($delayInput)) {
    $delaySeconds = 0
}
else {
    $delaySeconds = [int]$delayInput
}

if ($delaySeconds -lt 0) {
    throw '等待秒数必须大于或等于 0。'
}

$historyIds = @{}
if ($history.Contains($historyKey)) {
    foreach ($id in @($history[$historyKey])) {
        $historyIds[[string]$id] = $true
    }
}

$selectedMessages = @($messages[0..($total - 1)])
if ($skipForwarded) {
    $selectedMessages = @($selectedMessages | Where-Object { -not $historyIds.ContainsKey([string]$_.id) })
}

if ($selectedMessages.Count -eq 0) {
    Write-Host ''
    Write-Host '历史过滤后没有需要转发的记录。'
    if ($clearHistoryChoice -match '^(y|Y)') {
        $history | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $historyPath -Encoding UTF8
    }
    Pause-IfInteractive
    exit
}

if ($reverse) {
    [Array]::Reverse($selectedMessages)
}

$batchCount = [int][Math]::Ceiling($selectedMessages.Count / $batchSize)
$forwardedIds = New-Object System.Collections.Generic.List[string]
$batchRoot = Join-Path $Script:DataDir ("batch-forward-{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force -Path $batchRoot | Out-Null

Write-Host ''
Write-Host '分批转发计划:'
Write-Host "来源:       $export"
Write-Host "目标:       $target"
Write-Host "请求条数:   $total"
Write-Host "历史命中:   $($total - $selectedMessages.Count)"
Write-Host "实际转发:   $($selectedMessages.Count)"
Write-Host "每批条数:   $batchSize"
Write-Host "批次数量:   $batchCount"
Write-Host "转发模式:   $mode"
Write-Host "试转发:     $dryRun"
Write-Host "反转顺序:   $reverse"
Write-Host "历史文件:   $historyPath"
Write-Host "批次目录:   $batchRoot"
if ($delaySeconds -gt 0) {
    Write-Host "批次等待:   $delaySeconds 秒"
}
Write-Host ''

if (-not $dryRun) {
    $confirm = Read-Host '请输入 FORWARD 确认继续'
    if ($confirm -ne 'FORWARD') {
        Write-Host '已取消。'
        Pause-IfInteractive
        exit
    }
}

for ($batchIndex = 0; $batchIndex -lt $batchCount; $batchIndex++) {
    $start = $batchIndex * $batchSize
    $end = [Math]::Min($start + $batchSize - 1, $selectedMessages.Count - 1)
    $chunk = @($selectedMessages[$start..$end])
    $batchPath = Join-Path $batchRoot ("batch-{0:D4}-of-{1:D4}.json" -f ($batchIndex + 1), $batchCount)

    [ordered]@{
        id = $payload.id
        messages = $chunk
    } | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $batchPath -Encoding UTF8

    Write-Host ''
    Write-Host ("第 {0}/{1} 批：记录 {2}-{3}" -f ($batchIndex + 1), $batchCount, ($start + 1), ($end + 1))

    if ($dryRun) {
        Invoke-Tdl forward --from $batchPath --to $target --mode $mode --dry-run
    }
    elseif ($silent) {
        Invoke-Tdl forward --from $batchPath --to $target --mode $mode --silent
    }
    else {
        Invoke-Tdl forward --from $batchPath --to $target --mode $mode
    }

    if (-not $dryRun) {
        foreach ($message in $chunk) {
            [void]$forwardedIds.Add([string]$message.id)
            $historyIds[[string]$message.id] = $true
        }
        $history[$historyKey] = @($historyIds.Keys)
        $history | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $historyPath -Encoding UTF8
    }

    if ($delaySeconds -gt 0 -and $batchIndex -lt ($batchCount - 1)) {
        Start-Sleep -Seconds $delaySeconds
    }
}

Write-Host ''
if ($dryRun) {
    Write-Host '试转发完成，没有发送任何消息。'
}
else {
    Write-Host '分批转发完成。'
    Write-Host "转发历史已更新: $historyPath"
}

Pause-IfInteractive

