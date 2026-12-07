# 超时配置区布局测试
# 覆盖：标签文字不被截断、输入框与保存按钮不重叠、转发分组内无控件被超时分组遮挡。
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Drawing

$script:passCount = 0
$script:failCount = 0
function Assert-That {
    param([string] $Name, [scriptblock] $Body)
    try {
        if (& $Body) { $script:passCount++; Write-Output ("{0,-54} PASS" -f $Name) }
        else { $script:failCount++; Write-Output ("{0,-54} FAIL" -f $Name) }
    }
    catch {
        $script:failCount++
        Write-Output ("{0,-54} FAIL ({1})" -f $Name, $_.Exception.Message)
    }
}

$root = Split-Path -Parent $PSScriptRoot
$gui = Get-Content -LiteralPath (Join-Path $root 'app\run-gui.ps1') -Raw -Encoding UTF8
$start = $gui.IndexOf('$forwardGroup = New-Object')
$end = $gui.IndexOf('$statusPanel = New-Object')
if ($start -lt 0 -or $end -le $start) { throw '未找到转发分组段落' }
$section = $gui.Substring($start, $end - $start)

# 1. 解析分组与控件坐标。
$groupMatch = [regex]::Match($section, '\$timeoutGroup\.SetBounds\((\d+),\s*(\d+),\s*(\d+),\s*(\d+)\)')
if (-not $groupMatch.Success) { throw '未找到超时分组坐标' }
$groupRect = @{
    X = [int]$groupMatch.Groups[1].Value; Y = [int]$groupMatch.Groups[2].Value
    W = [int]$groupMatch.Groups[3].Value; H = [int]$groupMatch.Groups[4].Value
}

$layout = @()
foreach ($m in [regex]::Matches($section, "Key = '(\w+)';\s*LabelX = (\d+);\s*LabelW = (\d+);\s*BoxX = (\d+);\s*Y = (\d+)")) {
    $layout += [pscustomobject]@{
        Key = $m.Groups[1].Value; LabelX = [int]$m.Groups[2].Value; LabelW = [int]$m.Groups[3].Value
        BoxX = [int]$m.Groups[4].Value; Y = [int]$m.Groups[5].Value
    }
}
$definitions = @{}
foreach ($m in [regex]::Matches($gui, "'(\w+)'\s*=\s*@\{\s*Label = '([^']+)';\s*Default")) {
    $definitions[$m.Groups[1].Value] = $m.Groups[2].Value
}

Assert-That '解析到 4 个超时控件' { $layout.Count -eq 4 }
Assert-That '解析到 4 个标签文案' { $definitions.Count -eq 4 }

# 2. 标签宽度必须容纳实际渲染宽度（9pt 默认字体），否则会折行被裁切。
$font = New-Object System.Drawing.Font('Microsoft Sans Serif', 9)
$bitmap = New-Object System.Drawing.Bitmap 4, 4
$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
try {
    foreach ($item in $layout) {
        $text = $definitions[$item.Key]
        $measured = [int][Math]::Ceiling($graphics.MeasureString($text, $font).Width)
        $name = "标签不折行：$text"
        $required = $measured + 4
        Assert-That $name { $item.LabelW -ge $required }
    }
}
finally {
    $graphics.Dispose()
    $bitmap.Dispose()
    $font.Dispose()
}

# 3. 输入框在分组内、且不与「保存超时」按钮重叠。
$buttonMatch = [regex]::Match($section, '\$saveTimeoutsButton\.SetBounds\((\d+),\s*(\d+),\s*(\d+),\s*(\d+)\)')
Assert-That '找到保存按钮坐标' { $buttonMatch.Success }
$button = @{
    X = [int]$buttonMatch.Groups[1].Value; Y = [int]$buttonMatch.Groups[2].Value
    W = [int]$buttonMatch.Groups[3].Value; H = [int]$buttonMatch.Groups[4].Value
}

function Test-Overlap {
    param($a, $b)
    return (($a.X -lt ($b.X + $b.W)) -and ($b.X -lt ($a.X + $a.W)) -and ($a.Y -lt ($b.Y + $b.H)) -and ($b.Y -lt ($a.Y + $a.H)))
}

foreach ($item in $layout) {
    $box = @{ X = $item.BoxX; Y = ($item.Y - 2); W = 68; H = 24 }
    $key = $item.Key
    Assert-That "输入框在分组内：$key" { ($box.X + $box.W) -le $groupRect.W -and ($box.Y + $box.H) -le $groupRect.H }
    Assert-That "输入框不与保存按钮重叠：$key" { -not (Test-Overlap $box $button) }
}

Assert-That '保存按钮在分组内' { ($button.X + $button.W) -le $groupRect.W -and ($button.Y + $button.H) -le $groupRect.H }

# 4. 转发分组里其它可见控件不得落进超时分组矩形（原「清空历史」就被完全遮住）。
$children = @()
foreach ($m in [regex]::Matches($section, '\$forwardGroup\.Controls\.Add\(\$(\w+)\)')) { $children += $m.Groups[1].Value }
$rects = @{}
foreach ($m in [regex]::Matches($section, '\$(\w+)\.SetBounds\((\d+),\s*(\d+),\s*(\d+),\s*(\d+)\)')) {
    $rects[$m.Groups[1].Value] = @{
        X = [int]$m.Groups[2].Value; Y = [int]$m.Groups[3].Value
        W = [int]$m.Groups[4].Value; H = [int]$m.Groups[5].Value
    }
}
$hidden = @()
foreach ($m in [regex]::Matches($section, '\$(\w+)\.Visible = \$false')) { $hidden += $m.Groups[1].Value }

$groupAbsolute = @{ X = $groupRect.X; Y = $groupRect.Y; W = $groupRect.W; H = $groupRect.H }
$covered = @()
foreach ($name in ($children | Select-Object -Unique)) {
    if ($name -eq 'timeoutGroup' -or $hidden -contains $name) { continue }
    if (-not $rects.ContainsKey($name)) { continue }
    if (Test-Overlap $rects[$name] $groupAbsolute) { $covered += $name }
}
Assert-That '无控件被超时分组遮挡' { $covered.Count -eq 0 }
if ($covered.Count -gt 0) { Write-Output ("   被遮挡：" + ($covered -join ', ')) }

# 5. 清空历史按钮必须排在超时分组左侧之外。
Assert-That '清空历史在按钮行' { $rects['clearHistoryButton'].Y -ge 100 }
Assert-That '清空历史不越过分组左边' { ($rects['clearHistoryButton'].X + $rects['clearHistoryButton'].W) -le $groupRect.X }

Write-Output ''
Write-Output ("共 {0} 项，失败 {1} 项。" -f ($script:passCount + $script:failCount), $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
