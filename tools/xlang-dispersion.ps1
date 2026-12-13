# tools\\xlang-dispersion.ps1 - measure how much wider 3 rounds is than 9 rounds.
#
# The CI tier runs fewer rounds than a local run (a full 9-round sweep of the
# comparison columns takes about 5 minutes, and a gate people skip is worse than no
# gate). Fewer rounds means a wider spread, so the CI tier cannot reuse the
# tolerance calibrated at 9 rounds -- that would be a threshold nobody measured.
#
# This script answers one question with numbers: for each (benchmark, column), how
# wide is p90/min at 3 rounds, and how does that compare with the same pair at 7 and
# at 15? The tolerance for each tier is then set from the measured spread rather
# than assumed.
#
# Reads the same artifacts tools/build-xlang.ps1 produced and the same sizes
# tools/bench-xlang.ps1 uses.
#
#   pwsh -NoProfile -File tools/xlang-dispersion.ps1 -RepoRoot .
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$RoundCountList = '3,9',
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

# -File cannot carry an array: `pwsh -File x.ps1 -RoundCounts 3,9` binds "3,9" as a
# single string and [int[]] coerces it to the integer 39. Measured, and it is why the
# first run reported "39 rounds" instead of two.
#
# That is the same class of defect as T81's guard: a parameter silently became
# something other than what the caller wrote, and the output still looked like a
# result. Taking a string and parsing it makes the caller's intent explicit and
# rejects nonsense instead of reinterpreting it.
$RoundCounts = @()
foreach ($part in ($RoundCountList -split '[,; ]+' | Where-Object { $_ })) {
    $parsed = 0
    if (-not [int]::TryParse($part, [ref]$parsed) -or $parsed -lt 2) {
        Write-Host "xlang-dispersion: EX_CONFIG: '$part' in -RoundCountList is not a round count >= 2"
        exit 1
    }
    $RoundCounts += $parsed
}
if ($RoundCounts.Count -eq 0) {
    Write-Host 'xlang-dispersion: EX_CONFIG: -RoundCountList named no round counts'
    exit 1
}

if ($Help) {
    Write-Host 'xlang-dispersion.ps1 - measure spread at several round counts.'
    Write-Host 'Exit codes: 0 measured, 78 an artifact or floor file was missing.'
    exit 0
}

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$outRoot = Join-Path $RepoRoot 'out/xlang'

# Same sizes as tools/bench-xlang.ps1. If those change, this list has to change with
# them: a dispersion measured at a different size is not the dispersion of the run it
# is calibrating.
$benchmarks = @(
    @{ Name = 'int_loop';      Args = @('60000000') }
    @{ Name = 'float_loop';    Args = @('160000000') }
    @{ Name = 'str_build';     Args = @('16000000') }
    @{ Name = 'str_scan';      Args = @('benchmarks/str_scan.txt', '28000') }
    @{ Name = 'array_walk';    Args = @('4000000') }
    @{ Name = 'vec_growth';    Args = @('24000000') }
    @{ Name = 'call_overhead'; Args = @('40000000') }
    @{ Name = 'fib';           Args = @('28', '128') }
    @{ Name = 'perf_compare';  Args = @('8') }
)
$columns = @('miko', 'go', 'rust', 'c-gcc', 'c-clang')

$floorPath = Join-Path $outRoot 'floor.json'
if (-not (Test-Path -LiteralPath $floorPath)) {
    Write-Host 'xlang-dispersion: ENV_UNREADY: no floor.json - run tools/floor-xlang.ps1 -Json first'
    exit 78
}
$floors = @{}
foreach ($property in (Get-Content $floorPath -Raw | ConvertFrom-Json).columns.PSObject.Properties) {
    $floors[$property.Name] = [double]$property.Value.Median
}

# H0 before any timer.
foreach ($bench in $benchmarks) {
    foreach ($column in $columns) {
        $path = Join-Path $outRoot "$column/$($bench.Name)$exeSuffix"
        if (-not (Test-Path -LiteralPath $path)) {
            Write-Host "xlang-dispersion: ENV_UNREADY: missing $column/$($bench.Name) - run tools/build-xlang.ps1"
            exit 78
        }
    }
}

function Measure-Once {
    param([string]$Exe, [string[]]$ArgumentList)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Push-Location $RepoRoot
    try {
        $null = & $Exe @ArgumentList 2>&1
        $status = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    $sw.Stop()
    if ($status -ne 0) { return $null }
    return $sw.Elapsed.TotalMilliseconds
}

$maxRounds = ($RoundCounts | Measure-Object -Maximum).Maximum

# Collect the longest run once, then take the first N of each pair for the shorter
# counts. One collection pass keeps the three counts on the same thermal window,
# which is what makes them comparable at all (discipline 36).
$collected = @{}
foreach ($bench in $benchmarks) {
    foreach ($column in $columns) {
        $key = "$($bench.Name)/$column"
        $collected[$key] = New-Object System.Collections.Generic.List[double]
    }
}

foreach ($bench in $benchmarks) {
    foreach ($column in $columns) {
        $null = Measure-Once -Exe (Join-Path $outRoot "$column/$($bench.Name)$exeSuffix") -ArgumentList $bench.Args
    }
}

for ($round = 0; $round -lt $maxRounds; $round++) {
    foreach ($bench in $benchmarks) {
        foreach ($column in $columns) {
            $ms = Measure-Once -Exe (Join-Path $outRoot "$column/$($bench.Name)$exeSuffix") -ArgumentList $bench.Args
            if ($null -ne $ms) { $collected["$($bench.Name)/$column"].Add($ms) }
        }
    }
}

function Get-Spread {
    param([double[]]$Values, [int]$Count)
    if ($Values.Count -lt 2) { return $null }
    $take = $Values[0..([Math]::Min($Count, $Values.Count) - 1)] | Sort-Object
    $min = $take[0]
    $p90 = $take[[int][math]::Floor(0.9 * ($take.Count - 1))]
    $median = if ($take.Count % 2 -eq 1) { $take[($take.Count - 1) / 2] } else { ($take[$take.Count / 2 - 1] + $take[$take.Count / 2]) / 2 }
    return [pscustomobject]@{
        Spread = if ($min -gt 0) { ($p90 - $min) / $min * 100 } else { 0 }
        Median = $median
        Min    = $min
        P90    = $p90
    }
}

# For each round count: the worst spread over all pairs, and the 90th percentile of
# the spreads. The tolerance has to cover the worst, not the typical - a threshold
# that holds for 90% of pairs is a threshold that fails 10% of the time by design.
# NOT $rounds. The loop below uses a variable of that name, and PowerShell variable
# names are case-insensitive, so a loop over the counts would overwrite the caller's
# list mid-iteration. Measured: passing -RoundCounts 3,9 reported a single entry of
# "39 rounds" - the loop variable had replaced the array and concatenated its
# elements. Same shape as the T81 guard bug: a name collided with a parameter and the
# code silently did something else.
Write-Host ''
$summary = [ordered]@{}
$roundCounts = @($RoundCounts | Sort-Object)
foreach ($count in $roundCounts) {
    $spreads = @()
    $worstPair = ''
    $worst = 0
    foreach ($key in $collected.Keys) {
        $st = Get-Spread -Values $collected[$key].ToArray() -Count $count
        if ($null -eq $st) { continue }
        $spreads += $st.Spread
        if ($st.Spread -gt $worst) { $worst = $st.Spread; $worstPair = $key }
    }
    if ($spreads.Count -eq 0) { continue }
    $sorted = $spreads | Sort-Object
    $p90 = $sorted[[int][math]::Floor(0.9 * ($sorted.Count - 1))]
    $medianSpread = $sorted[[int][math]::Floor(0.5 * ($sorted.Count - 1))]
    Write-Host ("{0,3} rounds: median spread {1,5:N1}%   p90 {2,5:N1}%   worst {3,5:N1}%  ({4})" -f `
            $count, $medianSpread, $p90, $worst, $worstPair)
    $summary["$count"] = [ordered]@{
        rounds       = $count
        medianSpread = [math]::Round($medianSpread, 1)
        p90Spread    = [math]::Round($p90, 1)
        worstSpread  = [math]::Round($worst, 1)
        worstPair    = $worstPair
    }
}

Write-Host ''
Write-Host 'xlang-dispersion: spread = (p90 - min) / min over all 45 pairs'
if ($Json) {
    $path = Join-Path $outRoot 'dispersion.json'
    [ordered]@{
        platform   = if ($env:OS -eq 'Windows_NT') { 'windows-x64' } else { 'posix' }
        recordedAt = (Get-Date).ToString('o')
        counts     = $summary
    } | ConvertTo-Json -Depth 6 | Set-Content -Path $path -Encoding utf8
    Write-Host "xlang-dispersion: wrote $path"
}
exit 0
