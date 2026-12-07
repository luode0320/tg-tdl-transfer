# 语法检查 + 编码检查：直接调用 PowerShell 解析器，不执行脚本。
# 1. 确认 run-gui.ps1 无语法错误。
# 2. 确认所有含中文的 .ps1 都带 UTF-8 BOM。
#    原因：Windows PowerShell 5.1 在文件无 BOM 时按系统 ANSI（GBK）解码，
#    中文全角引号「”」（UTF-8 为 E2 80 9D）的末字节 0x9D 会被当成前导字节吞掉后续换行，
#    导致整片代码被并入字符串，表现为几百条语法错误而根因只有一个缺失的 BOM。
$ErrorActionPreference = 'Stop'

$root = 'F:\tg-tdl-transfer'
$path = Join-Path $root 'app\run-gui.ps1'
$failed = $false

$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)

if ($null -eq $errors -or $errors.Count -eq 0) {
    Write-Output 'PARSE OK'
}
else {
    foreach ($e in $errors) {
        Write-Output ("{0}:{1}  {2}" -f $e.Extent.StartLineNumber, $e.Extent.StartColumnNumber, $e.Message)
    }
    Write-Output ("PARSE FAIL: {0} errors" -f $errors.Count)
    $failed = $true
}

$skipped = @('\\.git\\', '\\.workbuddy\\')
$missingBom = New-Object System.Collections.Generic.List[string]

Get-ChildItem -Path $root -Recurse -Filter *.ps1 -File | ForEach-Object {
    $full = $_.FullName
    foreach ($pattern in $skipped) {
        if ($full -match $pattern) { return }
    }

    $bytes = [System.IO.File]::ReadAllBytes($full)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    if ($hasBom) { return }

    # 只对含中文的文件强制 BOM；纯 ASCII 文件无 BOM 也能被 ANSI 正确解码。
    $text = [System.IO.File]::ReadAllText($full, [System.Text.Encoding]::UTF8)
    if ($text -match '[\u4e00-\u9fff]') {
        $missingBom.Add($full)
    }
}

if ($missingBom.Count -eq 0) {
    Write-Output 'ENCODING OK'
}
else {
    foreach ($file in $missingBom) {
        Write-Output ("MISSING BOM: {0}" -f $file)
    }
    Write-Output ("ENCODING FAIL: {0} file(s) with CJK text but no UTF-8 BOM" -f $missingBom.Count)
    $failed = $true
}

if ($failed) { exit 1 }
exit 0
