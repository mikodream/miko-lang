# tools\\floor-xlang.ps1 - measure the startup floor for every implementation column.
#
# The floor is what a process costs before it does any work. Every ratio this
# project reports is gated on the benchmark being at least 10x its own floor,
# because below that the number is mostly the loader
# (docs/BENCH_CROSSLANG_PLAN.md 3.4).
#
# Measuring it per implementation, in the same session as the benchmarks, is not
# tidiness: the first version of this work used a floor measured from a binary that
# had never been built, and got 1.16 ms for a startup that actually costs 5.96 ms.
# A floor from another day, another shell or another binary is not this machine's
# floor.
#
# H0 is enforced here too: the floor binary must exist and run before it is timed.
#
#   pwsh -NoProfile -File tools/floor-xlang.ps1 -RepoRoot .
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [int]$Reps = 21,
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'floor-xlang.ps1 - measure process startup floor per implementation.'
    Write-Host 'Exit codes: 0 measured, 78 an artifact was missing or did not run.'
    exit 0
}

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$outRoot = Join-Path $RepoRoot 'out/xlang'
$columns = @('miko', 'go', 'rust', 'c-gcc', 'c-clang')

function Get-FloorStats {
    param([string]$Exe, [int]$Count)

    # H0. A missing binary returns from `&` immediately and the stopwatch records a
    # few hundred microseconds, which reads as the best floor ever measured.
    if (-not (Test-Path -LiteralPath $Exe)) {
        Write-Host "floor-xlang: ENV_UNREADY: missing $Exe"
        return $null
    }
    if ((Get-Item -LiteralPath $Exe).Length -le 0) {
        Write-Host "floor-xlang: ENV_UNREADY: empty artifact $Exe"
        return $null
    }

    $probe = & $Exe 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host "floor-xlang: ENV_UNREADY: $Exe exited $LASTEXITCODE on its probe run"
        Write-Host ($probe | Out-String)
        return $null
    }

    $samples = New-Object System.Collections.Generic.List[double]
    for ($i = 0; $i -lt $Count; $i++) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $null = & $Exe
        $sw.Stop()
        $samples.Add($sw.Elapsed.TotalMilliseconds)
    }

    $sorted = $samples.ToArray() | Sort-Object
    $n = $sorted.Count
    $median = if ($n % 2 -eq 1) { $sorted[($n - 1) / 2] } else { ($sorted[$n / 2 - 1] + $sorted[$n / 2]) / 2 }

    return [pscustomobject]@{
        Column = ''
        Min    = [math]::Round($sorted[0], 3)
        Median = [math]::Round($median, 3)
        P90    = [math]::Round($sorted[[int][math]::Floor(0.9 * ($n - 1))], 3)
        Max    = [math]::Round($sorted[$n - 1], 3)
        Reps   = $n
    }
}

$results = [ordered]@{}
$missing = New-Object System.Collections.Generic.List[string]

foreach ($column in $columns) {
    $exe = Join-Path $outRoot "$column/floor$exeSuffix"
    $stats = Get-FloorStats -Exe $exe -Count $Reps
    if ($null -eq $stats) {
        $missing.Add($column)
        continue
    }
    $stats.Column = $column
    $results[$column] = $stats
}

if ($Json) {
    # Measured once, consumed by every other tool: a floor re-measured per run would
    # make two runs incomparable for a reason that has nothing to do with the code.
    $path = Join-Path $outRoot 'floor.json'
    New-Item -ItemType Directory -Force -Path $outRoot | Out-Null
    [ordered]@{
        platform  = if ($env:OS -eq 'Windows_NT') { 'windows-x64' } else { 'posix' }
        recordedAt = (Get-Date).ToString('o')
        reps      = $Reps
        columns   = $results
    } | ConvertTo-Json -Depth 6 | Set-Content -Path $path -Encoding utf8
    Write-Host "floor-xlang: wrote $path"
}

Write-Host ''
Write-Host ("{0,-10} {1,8} {2,9} {3,8} {4,8} {5,6}" -f 'column', 'min ms', 'median ms', 'p90', 'max', 'reps')
Write-Host ('-' * 56)
foreach ($column in $results.Keys) {
    $s = $results[$column]
    Write-Host ("{0,-10} {1,8:N3} {2,9:N3} {3,8:N3} {4,8:N3} {5,6}" -f $s.Column, $s.Min, $s.Median, $s.P90, $s.Max, $s.Reps)
}

if ($missing.Count -gt 0) {
    foreach ($column in $missing) { Write-Host "floor-xlang: FAILED no floor for '$column'" }
    exit 78
}
Write-Host ''
Write-Host "floor-xlang: measured $($results.Count) column(s)"
exit 0
