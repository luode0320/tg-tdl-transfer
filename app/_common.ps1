$ErrorActionPreference = 'Stop'

$Script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script:Tdl = Join-Path $Script:Root 'bin\tdl.exe'
$Script:DataDir = Join-Path $Script:Root 'data'
$Script:LogDir = Join-Path $Script:Root 'logs'
$Script:TdlHome = Join-Path $Script:Root '.tdl'
$Script:StoragePath = Join-Path $Script:TdlHome 'data'
$Script:Storage = "type=bolt,path=$Script:StoragePath"
$Script:Namespace = 'default'

New-Item -ItemType Directory -Force -Path $Script:DataDir, $Script:LogDir, $Script:TdlHome | Out-Null

if (-not (Test-Path -LiteralPath $Script:Tdl)) {
    throw "tdl.exe not found: $Script:Tdl"
}

$env:USERPROFILE = $Script:Root
$env:HOMEDRIVE = Split-Path -Qualifier $Script:Root
$env:HOMEPATH = $Script:Root.Substring($env:HOMEDRIVE.Length)
$env:TDL_ROOT = $Script:Root

function Invoke-Tdl {
    param(
        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]] $Arguments
    )

    & $Script:Tdl --storage $Script:Storage --ns $Script:Namespace @Arguments
}

function Read-Required {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Prompt
    )

    do {
        $value = Read-Host $Prompt
        $value = $value.Trim()
    } while ([string]::IsNullOrWhiteSpace($value))

    return $value
}

function Get-DefaultExportPath {
    $path = Join-Path $Script:DataDir 'saved-messages.json'
    if (Test-Path -LiteralPath $path) {
        return $path
    }

    $exports = Get-ChildItem -LiteralPath $Script:DataDir -Filter '*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending

    if ($exports.Count -gt 0) {
        return $exports[0].FullName
    }

    return $path
}

function Pause-IfInteractive {
    Write-Host ''
    Write-Host '按 Enter 键继续...'
    [void][Console]::ReadLine()
}

