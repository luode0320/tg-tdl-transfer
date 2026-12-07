# 下拉框首次点击被收回专项测试
# 覆盖：Enter 只重建列表不展开、TextChanged 输入即展开、重建列表保留展开状态。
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

# 1. 从源码中截取两个关键函数的函数体，避免跨函数误判。
$searchBody = [regex]::Match($gui, 'function Update-ChatComboSearch \{[\s\S]*?\r?\n\}').Value
$fillBody = [regex]::Match($gui, 'function Set-ChatComboItems \{[\s\S]*?\r?\n\}').Value

Assert-That '已截取到 Update-ChatComboSearch 函数体' { $searchBody.Length -gt 200 }
Assert-That '已截取到 Set-ChatComboItems 函数体' { $fillBody.Length -gt 200 }

# 2. 核心：展开动作必须收在 -Expand 开关内，聚焦事件不得触发 DroppedDown。
Assert-That '搜索函数声明 -Expand 开关' { $searchBody -match '\[switch\]\s*\$Expand' }
Assert-That '展开逻辑位于 $Expand 分支' { $searchBody -match 'if \(\$Expand\) \{\s*\$ComboBox\.DroppedDown' }
Assert-That '函数内 DroppedDown 赋值仅一处' { ([regex]::Matches($searchBody, 'DroppedDown\s*=')).Count -eq 1 }
Assert-That '函数内保留光标复位' { $searchBody -match 'if \(\$ComboBox\.Focused\)' -and $searchBody -match 'Cursors\]::Default' }

# 3. 事件绑定：TextChanged 带 -Expand，Enter 不带。
#    2026-12-06：TextChanged 里先做「粘贴链接→换成带 ID 的下拉项」，再刷新过滤并展开，
#    因此按处理块整体断言，不再要求单行写法。
$sourceHandler = [regex]::Match($gui, '(?s)\$sourceBox\.Add_TextChanged\(\{(?<body>.*?)\r?\n\}\)').Groups['body'].Value
$targetHandler = [regex]::Match($gui, '(?s)\$targetBox\.Add_TextChanged\(\{(?<body>.*?)\r?\n\}\)').Groups['body'].Value
Assert-That '来源框 TextChanged 先解析粘贴再展开' {
    $sourceHandler -match 'Update-ChatComboFromPaste \$sourceBox' -and
    $sourceHandler -match 'Update-ChatComboSearch \$sourceBox -Expand' -and
    ($sourceHandler.IndexOf('Update-ChatComboFromPaste') -lt $sourceHandler.IndexOf('Update-ChatComboSearch'))
}
Assert-That '目标框 TextChanged 先解析粘贴再展开' {
    $targetHandler -match 'Update-ChatComboFromPaste \$targetBox' -and
    $targetHandler -match 'Update-ChatComboSearch \$targetBox -Expand' -and
    ($targetHandler.IndexOf('Update-ChatComboFromPaste') -lt $targetHandler.IndexOf('Update-ChatComboSearch'))
}
Assert-That '来源框 Enter 不主动展开' { $gui -match 'Add_Enter\(\{ Update-ChatComboSearch \$sourceBox \}\)' }
Assert-That '目标框 Enter 不主动展开' { $gui -match 'Add_Enter\(\{ Update-ChatComboSearch \$targetBox \}\)' }
Assert-That '不存在 Enter 绑定 -Expand 的回归' { -not ($gui -match 'Add_Enter\(\{ Update-ChatComboSearch \$\w+ -Expand') }

# 4. 重建列表时保存并恢复展开状态，避免 Items.Clear() 导致下拉闪收。
Assert-That '重建前记录 DroppedDown' { $fillBody -match '\$wasDropped = \$ComboBox\.DroppedDown' }
Assert-That '重建后按原状恢复展开' { $fillBody -match 'if \(\$wasDropped -and \$ComboBox\.Items\.Count -gt 0\)\s*\{\s*\$ComboBox\.DroppedDown = \$true' }
Assert-That '记录动作早于 Items.Clear()' {
    $fillBody.IndexOf('$wasDropped = $ComboBox.DroppedDown') -lt $fillBody.IndexOf('$ComboBox.Items.Clear()')
}

# 5. 两个下拉框保持可输入搜索风格，否则 -Expand 分支不会命中焦点输入场景。
Assert-That '来源框保持 DropDown 风格' { $gui -match '\$sourceBox\.DropDownStyle = ''DropDown''' }
Assert-That '目标框保持 DropDown 风格' { $gui -match '\$targetBox\.DropDownStyle = ''DropDown''' }

Write-Output ''
Write-Output ("共 {0} 项，通过 {1} 项，失败 {2} 项" -f ($script:passCount + $script:failCount), $script:passCount, $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
