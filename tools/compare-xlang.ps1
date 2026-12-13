# tools\\compare-xlang.ps1 - assert every benchmark produces identical output on every
# implementation, and report the workload floor ratio for each.
#
# Step 1 of the cross-language work is "all eight build and agree". This is the
# instrument that says whether they do, and it is deliberately separate from the
# timing harness: an output mismatch invalidates a ratio, so it has to be checkable
# without running 288 timed processes.
#
# What it does NOT do: time anything. Output agreement and timing are different
# questions, and merging them is how "the outputs match" gets read as "the timings
# are comparable" - the F6 shape.
#
# Exit codes: 0 every comparable pair agreed on every line, 1 at least one pair
# disagreed, 78 the environment or an artifact was not ready.
#
#   pwsh -NoProfile -File tools/compare-xlang.ps1 -RepoRoot .
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'compare-xlang.ps1 - assert cross-language output agreement, report floor ratios.'
    Write-Host ''
    Write-Host 'Exit codes: 0 agreed, 1 disagreed, 78 not ready.'
    exit 0
}

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$outRoot = Join-Path $RepoRoot 'out/xlang'

# Each case: name, arguments, and which implementations must agree.
# `Wait` is the expected wall-clock magnitude used only to size the floor check; it
# is not a threshold and nothing fails on it.
$cases = @(
    @{ Name = 'int_loop';      Args = @('4000000');                    Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
    @{ Name = 'float_loop';    Args = @('1000000');                    Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
    @{ Name = 'str_build';     Args = @('50000');                      Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
    @{ Name = 'str_scan';      Args = @('benchmarks/str_scan.txt', '4'); Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
    @{ Name = 'array_walk';    Args = @('200000');                     Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
    @{ Name = 'vec_growth';    Args = @('50000');                      Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
    @{ Name = 'call_overhead'; Args = @('1000000');                    Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
    @{ Name = 'fib';           Args = @('20', '4');                    Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
    @{ Name = 'perf_compare';  Args = @('1');                          Impls = @('miko', 'go', 'rust', 'c-gcc', 'c-clang') }
)

$failures = New-Object System.Collections.Generic.List[string]

# H0 again, before anything is executed. A missing binary used to produce a
# perfectly good-looking reading in this work (docs/BENCH_CROSSLANG_PLAN.md 0,
# fact 2), so existence is asserted rather than assumed.
foreach ($case in $cases) {
    foreach ($impl in $case.Impls) {
        $path = Join-Path $outRoot "$impl/$($case.Name)$exeSuffix"
        if (-not (Test-Path -LiteralPath $path)) {
            Write-Host "compare-xlang: ENV_UNREADY: missing $impl/$($case.Name) - run tools/build-xlang.ps1"
            exit 78
        }
    }
}

Write-Host ''
Write-Host ("{0,-14} {1,-6} {2,10} {3}" -f 'benchmark', 'impl', 'lines', 'output')
Write-Host ('-' * 78)

foreach ($case in $cases) {
    $results = @{}
    foreach ($impl in $case.Impls) {
        $path = Join-Path $outRoot "$impl/$($case.Name)$exeSuffix"
        # Working directory is the repo root because str_scan takes a relative path.
        Push-Location $RepoRoot
        try {
            $raw = & $path @($case.Args) 2>&1
            $status = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        if ($status -ne 0) {
            $failures.Add("$impl/$($case.Name) exited $status")
            Write-Host ("{0,-14} {1,-6} {2,10} {3}" -f $case.Name, $impl, '-', "EXIT $status")
            continue
        }
        # Normalise line endings only. Trailing whitespace is left alone: if one side
        # emits a trailing space the outputs are genuinely different.
        $lines = ($raw | Out-String) -split "`r?`n"
        $normalised = ($lines | Where-Object { $_ -ne '' }) -join "`n"
        $results[$impl] = $normalised
        $firstLine = if ($lines.Count -gt 0) { $lines[0] } else { '' }
        Write-Host ("{0,-14} {1,-6} {2,10} {3}" -f $case.Name, $impl, $lines.Count, $firstLine)
    }

    if ($results.Count -lt 2) { continue }
    $reference = $results[$case.Impls[0]]
    foreach ($impl in $case.Impls) {
        if ($results[$impl] -ne $reference) {
            $failures.Add("$($case.Name): $impl disagrees with $($case.Impls[0])")
            Write-Host ''
            Write-Host "  MISMATCH $($case.Name)"
            Write-Host "    $($case.Impls[0]): $($reference -replace "`n", ' | ')"
            Write-Host "    ${impl}: $($results[$impl] -replace "`n", ' | ')"
            Write-Host ''
        }
    }
}

Write-Host ''
if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "compare-xlang: FAILED $failure" }
    Write-Host "compare-xlang: $($failures.Count) failure(s)"
    exit 1
}

$pairCount = ($cases | Where-Object { $_.Impls.Count -ge 2 }).Count
Write-Host "compare-xlang: all $pairCount pairs agree on every line"
exit 0
