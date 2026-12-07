# 导出源解析专项测试
# 覆盖：中文名称不再直接交给 tdl（validate domain 报错）、下拉项/ID/@用户名/链接归一化、首段失败即中止。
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

# 1. 从源码里取出解析函数，配合 stub 在测试进程内真实执行。
$resolveText = [regex]::Match($gui, '(?ms)^function Resolve-ChatInput \{.*?^\}').Value
$testIdText = [regex]::Match($gui, '(?ms)^function Test-ChatIdentifier \{.*?^\}').Value
$findByNameText = [regex]::Match($gui, '(?ms)^function Find-ChatIdByName \{.*?^\}').Value

Assert-That '已提取 Resolve-ChatInput' { $resolveText.Length -gt 300 }
Assert-That '已提取 Test-ChatIdentifier' { $testIdText.Length -gt 200 }
Assert-That '已提取 Find-ChatIdByName' { $findByNameText.Length -gt 300 }

# 2. 聊天列表用 stub 替代，避免测试依赖真实 chats.txt。
function global:Find-ChatIdByName { param([string] $Name) return '' }
Invoke-Expression $testIdText
Invoke-Expression $resolveText

Assert-That '下拉项「名称 | 类型 | ID @用户名」取 ID' {
    (Resolve-ChatInput 'smH小说 | channel | 2073138396 @hwmate60pro') -eq '2073138396'
}
Assert-That '纯数字 ID 原样返回' { (Resolve-ChatInput '2073138396') -eq '2073138396' }
Assert-That '@用户名 原样返回' { (Resolve-ChatInput '@hwmate60pro') -eq '@hwmate60pro' }
Assert-That 't.me 链接归一化为 @用户名' { (Resolve-ChatInput 'https://t.me/hwmate60pro') -eq '@hwmate60pro' }
Assert-That '空输入返回空字符串' { (Resolve-ChatInput '   ') -eq '' }

# 3. 名称命中聊天列表时换成 ID。
function global:Find-ChatIdByName { param([string] $Name) if ($Name -eq 'smH小说') { return '2073138396' } return '' }
Invoke-Expression $resolveText
Assert-That '中文名称命中列表时解析为 ID' { (Resolve-ChatInput 'smH小说') -eq '2073138396' }

# 4. 名称未命中时原样返回，并由 Test-ChatIdentifier 拦在导出前。
function global:Find-ChatIdByName { param([string] $Name) return '' }
Invoke-Expression $resolveText
Assert-That '中文名称未命中时原样返回' { (Resolve-ChatInput 'smH小说') -eq 'smH小说' }
Assert-That '中文名称被识别为不可用' { -not (Test-ChatIdentifier 'smH小说') }
Assert-That '裸数字 ID 可用' { Test-ChatIdentifier '2073138396' }
Assert-That '@用户名可用' { Test-ChatIdentifier '@hwmate60pro' }
Assert-That '裸 username 可用' { Test-ChatIdentifier 'hwmate60pro' }
Assert-That '空值不可用' { -not (Test-ChatIdentifier '') }

# 5. 源码级：导出入口与分段失败处理。
Assert-That '导出入口调用 Test-ChatIdentifier 拦截' { $gui -match '\$exportChatButton\.Add_Click\(\{[\s\S]{0,700}Test-ChatIdentifier \$chat' }
Assert-That '拦截提示说明只接受 ID/@用户名' { $gui -match '只接受频道 ID、@用户名或 t.me 链接' }
Assert-That '分段导出统计连续失败段数' { $gui -match '\$failedStreak = 0' -and $gui -match '\$failedStreak\+\+' }
Assert-That '首段失败立即中止' { $gui -match 'if \(\$segmentIndex -eq 1 -or \$failedStreak -ge 3\)' }
Assert-That '中止时明确提示检查聊天标识' { $gui -match '导出已中止：tdl 没有成功执行' }
# 2026-12-06：超时改为「重试 1 次后跳过」，非零退出码分支要排除超时，否则首段超时会把整轮导出掐掉。
Assert-That 'tdl 非零退出码不再当作空窗口' { $gui -match 'if \(\$exitCode -ne 0 -and \$segmentNew -eq 0 -and -not \$segmentTimedOut\)' }
Assert-That '超时跳过后继续下一段' { $gui -match '\[跳过\] 分段' }
Assert-That '裸 ID 说明加 -100 会失败' { $gui -match 'tdl 只认裸 ID' }

Write-Output ''
Write-Output ("共 {0} 项，通过 {1} 项，失败 {2} 项" -f ($script:passCount + $script:failCount), $script:passCount, $script:failCount)
if ($script:failCount -gt 0) { exit 1 }
