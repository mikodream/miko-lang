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

# A C definition, not merely a declaration. The earlier pattern counted both, and
# miko_gc_mark is the case that exposed it: runtime/miko_runtime.c carries
# `void miko_gc_mark(void* object);` so the Miko definition can be called from C,
# and the audit reported the symbol as C-owned while the only body was Miko's.
# That inflated the C count and, worse, made a fully migrated symbol look
# unmigrated - the audit is what F (the C-runtime reduction) will be planned
# from, so a false positive here becomes work that should never have been
# scheduled.
#
# The rule: a definition's parameter list is followed by `{` (possibly after
# whitespace/newlines), a declaration's by `;`. Matching the closing paren plus
# what follows it separates them without needing to parse C.
$cNames = [regex]::Matches($cText, '(?m)^(?!static\b)[A-Za-z_][A-Za-z0-9_ \t\*]*?\b(miko_[A-Za-z0-9_]+)\s*\([^;{]*\)\s*\{') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
$cDeclaredOnly = [regex]::Matches($cText, '(?m)^(?!static\b)[A-Za-z_][A-Za-z0-9_ \t\*]*?\b(miko_[A-Za-z0-9_]+)\s*\([^;{]*\)\s*;') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
$cDeclaredOnly = @($cDeclaredOnly | Where-Object { $cNames -notcontains $_ })

$duplicates = @($cNames | Where-Object { $mikoNames -contains $_ })
if ($FailOnDuplicate -and $duplicates.Count -gt 0) {
    Write-Error ("runtime-symbol-audit: duplicate ownership: " + ($duplicates -join ', '))
    exit 1
}

if ($Json) {
    [pscustomobject]@{
        c = @($cNames)
        cDeclaredOnly = @($cDeclaredOnly)
        miko = @($mikoNames)
        duplicates = @($duplicates)
        cCount = $cNames.Count
        cDeclaredOnlyCount = $cDeclaredOnly.Count
        mikoCount = $mikoNames.Count
    } | ConvertTo-Json -Compress
    exit 0
}

foreach ($name in $cNames) {
    $owner = if ($mikoNames -contains $name) { 'both' } else { 'C' }
    "{0}`t{1}" -f $owner, $name
}
foreach ($name in $cDeclaredOnly) {
    "declared-only`t{0}" -f $name
}
exit 0
