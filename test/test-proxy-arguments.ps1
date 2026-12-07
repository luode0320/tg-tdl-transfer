$ErrorActionPreference = 'Stop'

# 回归测试：Get-ProxyArguments 的返回值必须始终是可索引的数组，未配置代理时为 0 长度而非 $null。
# 历史 bug：`return @()` 经管道展开后调用方拿到 $null，[array]::IndexOf($null, '--proxy') 抛
#   "使用 2 个参数调用 IndexOf 时发生异常：值不能为 null，参数名 array"，导致所有任务一启动就崩。
$root = Split-Path -Parent $PSScriptRoot
$content = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$start = $content.IndexOf('function Get-ProxyArguments {')
$end = $content.IndexOf('function Get-LoginSessionPath {', $start)
if ($start -lt 0 -or $end -lt 0) { throw '未定位到 Get-ProxyArguments 函数体' }
[System.IO.File]::WriteAllText((Join-Path $env:TEMP 'tdl-gui-proxy.ps1'), $content.Substring($start, $end - $start), [System.Text.UTF8Encoding]::new($true))
. (Join-Path $env:TEMP 'tdl-gui-proxy.ps1')

$script:passCount = 0
$script:failCount = 0
function Assert-That {
    param([string] $Name, [scriptblock] $Body)
    try {
        $ok = & $Body
        if ($ok) { $script:passCount++; Write-Output ("{0,-40} PASS" -f $Name) }
        else { $script:failCount++; Write-Output ("{0,-40} FAIL" -f $Name) }
    }
    catch {
        $script:failCount++
        Write-Output ("{0,-40} FAIL ({1})" -f $Name, $_.Exception.Message)
    }
}

# 1. 用真实文本框对象替换 proxyBox，模拟未填、填写两种状态。
Add-Type -AssemblyName System.Windows.Forms
$proxyBox = New-Object System.Windows.Forms.TextBox

$proxyBox.Text = ''
$empty = Get-ProxyArguments
Assert-That '空前缀: 返回非 null' { $null -ne $empty }
Assert-That '空前缀: 长度为 0' { @($empty).Count -eq 0 }
Assert-That '空前缀: IndexOf 不抛异常' {
    $result = 0
    try { $result = [array]::IndexOf($empty, '--proxy') } catch { return $false }
    $result -eq -1
}

$proxyBox.Text = '   '
$blank = Get-ProxyArguments
Assert-That '纯空白: 长度为 0' { @($blank).Count -eq 0 }
Assert-That '纯空白: IndexOf 不抛异常' {
    try { [void][array]::IndexOf($blank, '--proxy'); $true } catch { $false }
}

$proxyBox.Text = ' socks5://127.0.0.1:7890 '
$filled = Get-ProxyArguments
Assert-That '填写后: 长度为 2' { @($filled).Count -eq 2 }
Assert-That '填写后: 首项为 --proxy' { @($filled)[0] -eq '--proxy' }
Assert-That '填写后: 地址已去空格' { @($filled)[1] -eq 'socks5://127.0.0.1:7890' }
Assert-That '填写后: 可定位到 --proxy 且取到地址' {
    $index = [array]::IndexOf($filled, '--proxy')
    $index -ge 0 -and $filled[$index + 1] -eq 'socks5://127.0.0.1:7890'
}

# 2. 单元素数组必须保持数组语义，不能被管道展开成标量。
$single = , @('--proxy')
Assert-That '单元素数组未被展开' { @($single).Count -eq 1 }

Write-Output ("`n总计 {0} 项，失败 {1} 项" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
