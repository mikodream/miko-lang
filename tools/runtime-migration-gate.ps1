[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Symbol = 'miko_to_string_i64',
    [string[]]$Symbols = @(),
    [string]$MikoSource = 'compiler/miko_runtime.miko',
    [string]$CRuntime = 'runtime/miko_runtime.c'
)

$ErrorActionPreference = 'Stop'
$mikoPath = Join-Path $RepoRoot $MikoSource
$cPath = Join-Path $RepoRoot $CRuntime
$mikoText = Get-Content -LiteralPath $mikoPath -Raw
$cText = Get-Content -LiteralPath $cPath -Raw
$check = if ($Symbols.Count -gt 0) { $Symbols } else { @($Symbol) }
foreach ($name in $check) {
    $escaped = [regex]::Escape($name)
    $mikoDefinition = [regex]::IsMatch($mikoText, "(?m)^\s*fn\s+$escaped\s*\(")
    $cDefinition = [regex]::IsMatch($cText, "(?m)^\s*(?!static\b)(?:char\s*\*|void|int|long\s+long|double)\s+$escaped\s*\(")

    if (-not $mikoDefinition) {
        Write-Error "runtime-migration: $name has no Miko definition in $MikoSource"
        exit 1
    }
    if ($cDefinition) {
        Write-Error "runtime-migration: $name still has a C definition in $CRuntime"
        exit 1
    }
    Write-Host "runtime-migration: $name is Miko-defined; no C definition remains"
}
exit 0
