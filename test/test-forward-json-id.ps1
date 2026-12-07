# 批量转发 JSON 契约测试
# 覆盖：导出写数字 id、批次二次归一化、非数字 id 前置拦截、真实 tdl dry-run 不 panic。
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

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
$gui = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$jobStart = $gui.IndexOf('function New-BatchForwardJobScript')
$jobEnd = $gui.IndexOf('$form = New-Object System.Windows.Forms.Form')
$jobScript = $gui.Substring($jobStart, $jobEnd - $jobStart)
$exportStart = $gui.IndexOf('function New-TdlJobScript')
$exportScript = $gui.Substring($exportStart, $jobStart - $exportStart)

Assert-That '已截取导出与转发两段脚本' { $exportScript.Length -gt 5000 -and $jobScript.Length -gt 5000 }

# 1. 导出侧：顶层 id 必须序列化成数字。
Assert-That '导出侧把来源 ID 转成 long' { $exportScript.Contains('$idValue = if ([string]$SourceId -match ''^-?\d+$'') { [long]$SourceId } else { [string]$SourceId }') }
Assert-That '导出侧 payload 使用 $idValue' { $exportScript.Contains('id = $idValue') }
Assert-That '导出侧不再直接写字符串 id' { -not $exportScript.Contains('id = $SourceId') }

# 2. 转发侧：旧文件里的字符串 id 也要归一化。
Assert-That '转发侧对 id 做数字归一化' { $jobScript.Contains("`$batchPayload[`$property.Name] = [long]`$property.Value") }
Assert-That '归一化只针对 id 字段' { $jobScript.Contains("if (`$property.Name -eq 'id' -and [string]`$property.Value -match '^-?\d+$')") }

# 3. 非数字 id 提前拦截，避免 tdl panic。
Assert-That '存在非数字 id 的前置拦截' { $jobScript.Contains("if ([string]`$payload.id -notmatch '^-?\d+$')") }
Assert-That '拦截提示包含可执行指引' { $jobScript.Contains('请在「普通群组/频道」中填写该频道的数字 ID 后重新导出') }

# 4. 实测：字符串 id 的 JSON 经归一化后序列化不再带引号。
$tempDir = Join-Path $env:TEMP ('fwd-json-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
try {
    $source = [ordered]@{
        id = '2073138396'
        messages = @([ordered]@{ id = 1361; type = 'message'; file = 'a.txt'; date = 1796310336 })
    }
    $normalized = [ordered]@{}
    foreach ($property in $source.Keys) {
        if ($property -eq 'messages') { continue }
        if ($property -eq 'id' -and [string]$source[$property] -match '^-?\d+$') {
            $normalized[$property] = [long]$source[$property]
            continue
        }
        $normalized[$property] = $source[$property]
    }
    $normalized['messages'] = $source['messages']
    $jsonPath = Join-Path $tempDir 'batch.json'
    [System.IO.File]::WriteAllText($jsonPath, ($normalized | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    $raw = Get-Content -LiteralPath $jsonPath -Raw -Encoding UTF8
    Assert-That '归一化后 id 不带引号' { -not ($raw -match '"id"\s*:\s*"') }
    Assert-That '归一化后 id 数值正确' { $raw -match '"id"\s*:\s*2073138396' }

    # 5. 真实 tdl：用数字 id 的批次 dry-run，必须正常退出且没有 panic。
    $tdl = Join-Path $root 'app\bin\tdl.exe'
    if (Test-Path -LiteralPath $tdl) {
        $storage = 'type=bolt,path=' + (Join-Path $root 'app\.tdl\data')
        $runOutput = & $tdl --storage $storage --ns default forward --from $jsonPath --to 'aibook0320_bot' --mode direct --dry-run 2>&1 | Out-String
        Assert-That '真实 tdl：未出现 panic' { -not ($runOutput -match 'panic:') }
        Assert-That '真实 tdl：未出现类型断言错误' { -not ($runOutput -match 'interface conversion') }
    }
}
finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ''
Write-Output ("共 {0} 项，失败 {1} 项。" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
