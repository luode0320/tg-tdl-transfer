# 转发模式默认项测试
# 覆盖：默认选中「复制内容」、下拉项顺序、中文选项到 tdl 参数的映射。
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

# 1. 下拉项顺序与默认选中项。
Assert-That '下拉项为「保留来源, 复制内容」' { $gui.Contains("`$modeBox.Items.AddRange(@('保留来源', '复制内容'))") }
Assert-That '默认选中索引为 1' { $gui -match "(?m)^\`$modeBox\.SelectedIndex = 1\s*$" }
Assert-That '不再默认选中索引 0' { -not ($gui -match "(?m)^\`$modeBox\.SelectedIndex = 0\s*$") }

# 2. 映射函数可执行验证：索引 1 对应 clone（复制内容），索引 0 对应 direct（保留来源）。
$start = $gui.IndexOf('function Get-SelectedForwardMode {')
$end = $gui.IndexOf('# [参数] 无。', $start)
if ($start -lt 0 -or $end -le $start) { throw '未找到 Get-SelectedForwardMode' }
Invoke-Expression $gui.Substring($start, $end - $start)

$modeBox = [pscustomobject]@{ SelectedIndex = 1 }
Assert-That '索引 1 映射为 clone' { (Get-SelectedForwardMode) -eq 'clone' }
$modeBox.SelectedIndex = 0
Assert-That '索引 0 映射为 direct' { (Get-SelectedForwardMode) -eq 'direct' }

# 3. 默认值组合：默认选中项跑一遍映射，必须落到 clone。
$defaultIndex = [int][regex]::Match($gui, '(?m)^\$modeBox\.SelectedIndex = (\d+)\s*$').Groups[1].Value
$modeBox.SelectedIndex = $defaultIndex
Assert-That '默认选中项即 clone' { (Get-SelectedForwardMode) -eq 'clone' }

Write-Output ''
Write-Output ("共 {0} 项，失败 {1} 项。" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
