[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$MikoSource = 'compiler/miko_runtime.miko',
    [string]$CRuntime = 'runtime/miko_runtime.c',
    [switch]$FailOnDuplicate,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$mikoText = Get-Content -LiteralPath (Join-Path $RepoRoot $MikoSource) -Raw
$cText = Get-Content -LiteralPath (Join-Path $RepoRoot $CRuntime) -Raw
$mikoNames = [regex]::Matches($mikoText, '(?m)^\s*(?:pub\s+)?fn\s+(miko_[A-Za-z0-9_]+)\s*\(') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
$cNames = [regex]::Matches($cText, '(?m)^\s*(?!static\b)(?:char\s*\*|void|int|long\s+long|double|unsigned\s+long\s+long)\s+(miko_[A-Za-z0-9_]+)\s*\(') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique

$duplicates = @($cNames | Where-Object { $mikoNames -contains $_ })
if ($FailOnDuplicate -and $duplicates.Count -gt 0) {
    Write-Error ("runtime-symbol-audit: duplicate ownership: " + ($duplicates -join ', '))
    exit 1
}

if ($Json) {
    [pscustomobject]@{
        c = @($cNames)
        miko = @($mikoNames)
        duplicates = @($duplicates)
        cCount = $cNames.Count
        mikoCount = $mikoNames.Count
    } | ConvertTo-Json -Compress
    exit 0
}

foreach ($name in $cNames) {
    $owner = if ($mikoNames -contains $name) { 'both' } else { 'C' }
    "{0}`t{1}" -f $owner, $name
}
exit 0
