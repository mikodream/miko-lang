[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Symbol = 'miko_to_string_i64',
    [string[]]$Symbols = @(),
    [string]$MikoSource = 'compiler/miko_runtime.miko',
    # The runtime is split across two Miko modules. miko_gc.miko owns the
    # collector policy (miko_gc_mark, gc_sweep, the slab bit helpers) and
    # miko_runtime.miko owns string/file/formatting policy. A gate that reads
    # only the second one reports a fully migrated symbol as unmigrated -
    # measured: miko_gc_mark failed this check while its only body was Miko's.
    [string[]]$MikoSources = @('compiler/miko_runtime.miko', 'compiler/miko_gc.miko'),
    [string]$CRuntime = 'runtime/miko_runtime.c'
)

$ErrorActionPreference = 'Stop'
$cPath = Join-Path $RepoRoot $CRuntime
$sources = @($MikoSources)
if ($MikoSource -ne 'compiler/miko_runtime.miko' -and $sources -notcontains $MikoSource) {
    $sources += $MikoSource
}
$mikoText = ($sources | ForEach-Object { Get-Content -LiteralPath (Join-Path $RepoRoot $_) -Raw }) -join "`n"
$cText = Get-Content -LiteralPath $cPath -Raw
$check = if ($Symbols.Count -gt 0) { $Symbols } else { @($Symbol) }
foreach ($name in $check) {
    $escaped = [regex]::Escape($name)
    $mikoDefinition = [regex]::IsMatch($mikoText, "(?m)^\s*fn\s+$escaped\s*\(")
    # A definition, not a declaration: the paren list is followed by `{`. The earlier
    # pattern matched declarations too, and it required one of six return types, so a
    # symbol returning `void*`, `MikoFile*` or any other pointer was invisible to this
    # gate - a C definition of such a symbol passed as "no C definition remains".
    # Measured against the tree: eight non-static definitions were being missed
    # (miko_file_open/read/write, miko_gc_alloc_object, miko_mutex_create,
    # miko_thread_create, miko_vec_new, miko_vec_reserve). A gate that cannot see a
    # definition cannot prove one is gone, so this is matched to
    # runtime-symbol-audit.ps1's rule.
    $cDefinition = [regex]::IsMatch($cText, "(?m)^(?!static\b)[A-Za-z_][A-Za-z0-9_ \t\*]*?\b$escaped\s*\([^;{]*\)\s*\{")

    if (-not $mikoDefinition) {
        Write-Error ("runtime-migration: $name has no Miko definition in " + ($sources -join ', '))
        exit 1
    }
    if ($cDefinition) {
        Write-Error "runtime-migration: $name still has a C definition in $CRuntime"
        exit 1
    }
    Write-Host "runtime-migration: $name is Miko-defined; no C definition remains"
}
exit 0
