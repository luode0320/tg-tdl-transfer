$ErrorActionPreference = 'Stop'

# 进度回传专项测试：用一个消息量较大的聊天，验证 tdl 进度行能被解析并以 §PROGRESS§ 回传。
$root = Split-Path -Parent $PSScriptRoot
$content = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$start = $content.IndexOf('function New-TdlJobScript {')
$end = $content.IndexOf('function New-BatchForwardJobScript {', $start)
[System.IO.File]::WriteAllText((Join-Path $env:TEMP 'tdl-gui-jobscript.ps1'), $content.Substring($start, $end - $start), [System.Text.UTF8Encoding]::new($true))
. (Join-Path $env:TEMP 'tdl-gui-jobscript.ps1')

$jobScript = New-TdlJobScript
$Tdl = Join-Path $root 'app\bin\tdl.exe'
$Storage = "type=bolt,path=" + (Join-Path $root 'app\.tdl\data')
$DataDir = Join-Path $root 'app\data'
$output = Join-Path $DataDir '_progress.json'

foreach ($chat in @('3362124595', '1688813578', '2097035912')) {
    Remove-Item -LiteralPath $output -Force -ErrorAction SilentlyContinue
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $spec = [pscustomobject]@{ Chat = $chat; StartSeconds = [long]($now - 90 * 86400); EndSeconds = [long]$now; MaxMessages = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lines = @(& $jobScript -Tdl $Tdl -Storage $Storage -Namespace 'default' -ProxyArguments @() -TdlArguments @() `
        -OutputFile $output -ActivePidPath (Join-Path $DataDir 'active-tdl.pid') -ExportSpec $spec -OutputEncodingName 'UTF8' `
        -SourceId $chat -SourceName 'probe' -SegmentMaxMessages 20000 -SegmentMaxSeconds 1800)
    $sw.Stop()
    $progress = @($lines | Where-Object { ([string]$_).StartsWith('§PROGRESS§') })
    $count = 0
    if (Test-Path -LiteralPath $output) {
        $count = @((Get-Content -LiteralPath $output -Raw -Encoding UTF8 | ConvertFrom-Json).messages).Count
    }
    Write-Output ("chat {0}: {1}s / messages {2} / progress lines {3}" -f $chat, [int]$sw.Elapsed.TotalSeconds, $count, $progress.Count)
    foreach ($p in @($progress | Select-Object -First 6)) {
        $obj = ([string]$p).Substring('§PROGRESS§'.Length) | ConvertFrom-Json
        Write-Output ("    count={0} elapsed={1} rate={2} done={3}" -f $obj.Count, $obj.Elapsed, $obj.Rate, $obj.Done)
    }
}
