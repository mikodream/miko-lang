# tools/xlang-run-to-run.ps1 - how much does the reported median move between runs?
#
# Why this exists, and why p90/min is not the right input for a tolerance
# ------------------------------------------------------------------------
# The first attempt at calibrating the CI tolerance used within-run p90/min and
# concluded that fewer rounds must need a wider tolerance. The measurement said the
# opposite: at 3 rounds the p90/min spread was *narrower* than at 9 (median 1.4% vs
# 10.4%). That is not a bug in either number - it is what p90/min does. With three
# samples the 90th percentile is essentially the maximum of three; with nine it is the
# eighth of nine, which has more chances to catch a genuinely slow run. More rounds
# sample more of the tail, so the estimate of the tail grows.
#
# So within-run spread answers "how noisy was this one run", which is not what a
# tolerance has to cover. A tolerance has to cover "how much will the number I report
# today differ from the number I reported yesterday, with nothing changed". That is
# the spread of the median across independent runs, and it is what this script
# measures.
#
# Method: run the whole interleaved sweep K times at each round count, keep the median
# per (benchmark, column) from each sweep, and report the spread of those medians.
# K sweeps of R rounds is what a tolerance actually has to absorb.
#
#   pwsh -NoProfile -File tools/xlang-run-to-run.ps1 -RepoRoot .
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # String, not int[]: `-File` binds "3,9" as one string and [int[]] coerces it to
    # 39. Measured - see the same note in tools/xlang-dispersion.ps1.
    [string]$RoundCountList = '3,9',
    [int]$Sweeps = 4,
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'xlang-run-to-run.ps1 - spread of the reported median across independent sweeps.'
    Write-Host 'Exit codes: 0 measured, 78 artifacts missing.'
    exit 0
}

$RoundCounts = @()
foreach ($part in ($RoundCountList -split '[,; ]+' | Where-Object { $_ })) {
    $parsed = 0
    if (-not [int]::TryParse($part, [ref]$parsed) -or $parsed -lt 2) {
        Write-Host "xlang-run-to-run: EX_CONFIG: '$part' is not a round count >= 2"
        exit 1
    }
    $RoundCounts += $parsed
}

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$outRoot = Join-Path $RepoRoot 'out/xlang'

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

foreach ($bench in $benchmarks) {
    foreach ($column in $columns) {
        if (-not (Test-Path -LiteralPath (Join-Path $outRoot "$column/$($bench.Name)$exeSuffix"))) {
            Write-Host "xlang-run-to-run: ENV_UNREADY: missing $column/$($bench.Name)"
            exit 78
        }
    }
}

function Measure-Once {
    param([string]$Exe, [string[]]$ArgumentList)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Push-Location $RepoRoot
    try { $null = & $Exe @ArgumentList 2>&1; $status = $LASTEXITCODE } finally { Pop-Location }
    $sw.Stop()
    if ($status -ne 0) { return $null }
    return $sw.Elapsed.TotalMilliseconds
}

function Get-Median {
    param([double[]]$Values)
    if ($Values.Count -eq 0) { return $null }
    $s = $Values | Sort-Object
    return $s[[int][math]::Floor($s.Count / 2)]
}

$report = [ordered]@{}
foreach ($rounds in ($RoundCounts | Sort-Object)) {
    Write-Host "xlang-run-to-run: $Sweeps sweeps of $rounds rounds"
    # medians[$key] = one median per sweep
    $medians = @{}
    foreach ($bench in $benchmarks) {
        foreach ($column in $columns) { $medians["$($bench.Name)/$column"] = @() }
    }

    for ($sweep = 0; $sweep -lt $Sweeps; $sweep++) {
        # Per-sweep samples, collected round-by-round across all pairs.
        $samples = @{}
        foreach ($bench in $benchmarks) {
            foreach ($column in $columns) { $samples["$($bench.Name)/$column"] = @() }
        }
        for ($round = 0; $round -lt $rounds; $round++) {
            foreach ($bench in $benchmarks) {
                foreach ($column in $columns) {
                    $ms = Measure-Once -Exe (Join-Path $outRoot "$column/$($bench.Name)$exeSuffix") -ArgumentList $bench.Args
                    if ($null -ne $ms) { $samples["$($bench.Name)/$column"] += $ms }
                }
            }
        }
        foreach ($key in $samples.Keys) {
            $m = Get-Median $samples[$key]
            if ($null -ne $m) { $medians[$key] += $m }
        }
    }

    # Spread of the median across sweeps. That is the number a tolerance absorbs.
    $spreads = @()
    $worstPair = ''
    $worst = 0
    foreach ($key in $medians.Keys) {
        $values = $medians[$key]
        if ($values.Count -lt 2) { continue }
        $sorted = $values | Sort-Object
        $min = $sorted[0]
        $max = $sorted[$sorted.Count - 1]
        if ($min -le 0) { continue }
        $spread = ($max - $min) / $min * 100
        $spreads += $spread
        if ($spread -gt $worst) { $worst = $spread; $worstPair = $key }
    }
    if ($spreads.Count -eq 0) { continue }
    $s = $spreads | Sort-Object
    $medianSpread = $s[[int][math]::Floor(0.5 * ($s.Count - 1))]
    $p90Spread = $s[[int][math]::Floor(0.9 * ($s.Count - 1))]

    Write-Host ("  {0,3} rounds: median-across-sweeps spread {1,5:N1}%   p90 {2,5:N1}%   worst {3,5:N1}%  ({4})" -f `
            $rounds, $medianSpread, $p90Spread, $worst, $worstPair)
    $report["$rounds"] = [ordered]@{
        rounds = $rounds; sweeps = $Sweeps
        medianSpread = [math]::Round($medianSpread, 1)
        p90Spread = [math]::Round($p90Spread, 1)
        worstSpread = [math]::Round($worst, 1)
        worstPair = $worstPair
    }
}

Write-Host ''
Write-Host 'xlang-run-to-run: spread = (max - min) / min of the reported median across sweeps'
if ($Json) {
    $path = Join-Path $outRoot 'run-to-run.json'
    [ordered]@{
        platform = if ($env:OS -eq 'Windows_NT') { 'windows-x64' } else { 'posix' }
        recordedAt = (Get-Date).ToString('o')
        counts = $report
    } | ConvertTo-Json -Depth 6 | Set-Content -Path $path -Encoding utf8
    Write-Host "xlang-run-to-run: wrote $path"
}
exit 0
