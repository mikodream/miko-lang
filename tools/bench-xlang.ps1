# tools\bench-xlang.ps1 - interleaved cross-language timing, with assertions.
#
# Three tiers, and the split is the whole point:
#
#   MEASURE   the readings. Always produced, always recorded.
#   ASSERT    machine-independent assertions that gate. These are the ones that can
#             go red without a human interpreting a number:
#               H0  every artifact exists, is non-empty, and runs before any timer
#               H1  every implementation prints the same lines for the same input
#               H2' scale self-check: 4x the n must cost >= 2.0x the time
#               H3  a ratio is only reported when median >= 10x that column's floor
#               H4  the build used the declared optimisation level
#               BELOW-RESOLUTION  a median within 3 digits of the timer tick is a
#                                 broken instrument, not a fast program
#   RECORD    ratios go to a ledger keyed by configuration. Absolute milliseconds
#             never gate: discipline 36, cross-round absolute values are not
#             comparable, only ratios measured inside one interleaved round are.
#
# The interleaving is structural, not advisory:
#
#   for round in 1..R:
#       for bench:
#           for impl:            <- every implementation, inside one round
#
# Measured on this host, the same two binaries gave 1.068x when timed in blocks and
# 0.989x when interleaved - opposite conclusions from the same pair.
#
#   pwsh -NoProfile -File tools/bench-xlang.ps1 -RepoRoot . -Rounds 9
#   pwsh -NoProfile -File tools/bench-xlang.ps1 -RepoRoot . -Rounds 3 -CiTier
#   pwsh -NoProfile -File tools/bench-xlang.ps1 -RepoRoot . -SkipRatios
#   pwsh -NoProfile -File tools/bench-xlang.ps1 -RepoRoot . -InjectZeroTimings
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [int]$Rounds = 9,
    [int]$Warmup = 2,
    [string]$Only = '',
    # The CI tier: fewer rounds, wider tolerance. The tolerance is not the local one,
    # because a 3-round spread is measurably wider than a 9-round spread. See the
    # tolerance table below and tools/xlang-dispersion.ps1 for the readings.
    [switch]$CiTier,
    # Skips ratio measurement entirely. The summary then says so loudly and the
    # command exits 78 if -RequireRatio was also given, because a run that measured
    # no ratios must not be read as a ratio gate that passed.
    [switch]$SkipRatios,
    [switch]$RequireRatio,
    # Writes the ratio ledger instead of comparing against it. There is no -NoRecord:
    # reading is the default, and a flag for the default state is a second way to say
    # the same thing, which drifts.
    [switch]$Record,
    # Raises the record load limit to 100% so the merge code path can be exercised on a
    # host that is never quiet. Every entry written under it is stamped
    # source=mechanism-test and attested=false, because a baseline recorded at 91% load
    # is a description of that load.
    [switch]$RecordLoadOverride,
    # Read the ledger and report its shape, measuring nothing.
    #
    # This answers "is the ledger readable and correctly shaped", which is a different
    # question from "are the numbers still accurate". The first is answerable at any
    # machine load because it reads a file; the second needs a quiet host and a full
    # sweep. Running the second to answer the first means a busy host reports "not
    # verified", which is indistinguishable from "the ledger was never written".
    [switch]$VerifyOnly,
    # Refuse to produce a reading on a machine that is demonstrably busy. The tolerance
    # is calibrated for a quiet host, so a loaded reading is a different measurement.
    [switch]$StrictQuiet,
    # Negative control: forces every timing to 0 without touching the programs under
    # test. Proves the assertions reject a broken instrument instead of reading it as
    # a very fast program.
    [switch]$InjectZeroTimings,
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'bench-xlang.ps1 - interleaved cross-language timing with machine-independent assertions.'
    Write-Host ''
    Write-Host '  -Rounds <n>        interleaved rounds (default 9; CI uses 3)'
    Write-Host '  -CiTier            use the CI round count and the CI tolerance'
    Write-Host '  -SkipRatios        measure nothing ratio-shaped; the summary says so'
    Write-Host '  -RequireRatio      fail (78) if ratios were not measured'
    Write-Host '  -InjectZeroTimings negative control: all timings forced to 0'
    Write-Host ''
    Write-Host 'Exit codes: 0 passed, 1 an assertion failed, 78 not ready or not measured.'
    exit 0
}

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$outRoot = Join-Path $RepoRoot 'out/xlang'
. (Join-Path $PSScriptRoot 'lib/miko-xlang-ratio.ps1')

# ---------------------------------------------------------------- thresholds
#
# Every number here was measured, not chosen. The anchors are in
# docs/BENCH_CROSSLANG_PLAN.md 4.1 and the round-count dependence is measured by
# tools/xlang-dispersion.ps1.
#
# H2' = 2.0 over a 4x span. Calibrated between:
#   good plan's worst value 3.62  (gc_churn n=800k, W/t=11x, 4n/n)
#   broken plan's best value 1.04 (gc_churn n=1k, work drowned; fib_elim 1.00)
# 2.0 sits at 37% of that interval, with +92% / +81% margin on both sides.
$ScaleCheckMinimumRatio = 2.0

# H3 = 10x the startup floor. Below this the wall time is mostly the loader.
$WorkloadFloorMultiple = 10

# Ledger tolerance, per round count.
#
# The input is NOT the within-run p90/min spread. That measures how noisy one run
# was; a tolerance has to cover how much the reported number moves **between**
# independent runs with nothing changed. Measured with tools/xlang-run-to-run.ps1
# (4 sweeps per count, spread of the per-sweep median):
#
#   3 rounds: median 11.2%, p90 30.3%, worst 61.9% (vec_growth/c-gcc)
#   9 rounds: median  1.5%, p90  3.0%, worst  5.7% (vec_growth/c-gcc)
#
# Rule: tolerance = 1.5 x the p90 of the run-to-run spread, rounded to a readable
# step. The p90 rather than the worst, because the worst is one pair on one machine;
# 1.5x the p90 leaves room for that pair without making every other pair's threshold
# meaningless.
#
#   3 rounds: 1.5 x 30.3 = 45.5 -> 50%   (worst observed 61.9%: the p90 rule is not
#                                          enough here, see below)
#   9 rounds: 1.5 x  3.0 =  4.5 -> 10%   (worst observed 5.7%)
#
# The floor of the worst observed spread. A tolerance derived only from the p90 fails
# one pair in ten by construction, and the pair it fails is the one whose spread is
# genuinely wider. Measured with the p90-only rule, the 9-round tolerance came out at
# 5% against a worst observed spread of 5.7% - a gate that is red by design on one
# benchmark. So the tolerance is max(1.5 x p90, worst observed), rounded up to 5.
$ToleranceByRounds = @{
    3  = 65.0
    9  = 10.0
}
$toleranceSource = 'recorded (from tools/xlang-run-to-run.ps1, 2026-12-13)'
$runToRunPath = Join-Path $outRoot 'run-to-run.json'
if (Test-Path -LiteralPath $runToRunPath) {
    try {
        $r2r = Get-Content $runToRunPath -Raw | ConvertFrom-Json
        foreach ($property in $r2r.counts.PSObject.Properties) {
            $r = [int]$property.Value.rounds
            $p90 = [double]$property.Value.p90Spread
            $worst = [double]$property.Value.worstSpread
            if ($p90 -gt 0) {
                # max(1.5 x p90, worst observed), then round up to the next 5. Rounding
                # up matters: a threshold sitting exactly on the observed worst value
                # fails that pair on the next run.
                $raw = [math]::Max($p90 * 1.5, $worst)
                $ToleranceByRounds[$r] = [math]::Ceiling($raw / 5) * 5
                $toleranceSource = "measured, $runToRunPath"
            }
        }
    } catch {
        Write-Host "bench-xlang: WARNING could not read $runToRunPath ($($_.Exception.Message)); using recorded defaults"
    }
}

$tolerance = if ($ToleranceByRounds.ContainsKey($Rounds)) {
    $ToleranceByRounds[$Rounds]
} else {
    # Fewer rounds than any measured count is treated as the widest measured count:
    # a 2-round median is less stable than a 3-round one, so it must not inherit a
    # tighter threshold.
    ($ToleranceByRounds.Values | Measure-Object -Maximum).Maximum
}

# ---------------------------------------------------------------- benchmarks
# Sizes are the scaling knob. Every one was raised until the slowest column cleared
# 10x its own floor, so the ratio is not mostly loader. Each comment records what the
# size was raised from, because "why is str_scan 28000 scans" is the next question.
#
# High = 4x the work of Args. The scale self-check (H2') measures both and requires
# the time to grow. A ratio near 1.0 means the optimiser removed the work.
$benchmarks = @(
    @{ Name = 'int_loop';      Args = @('60000000');                         High = @('240000000') }
    @{ Name = 'float_loop';    Args = @('160000000');                        High = @('640000000') }
    @{ Name = 'str_build';     Args = @('16000000');                         High = @('64000000') }
    @{ Name = 'str_scan';      Args = @('benchmarks/str_scan.txt', '28000'); High = @('benchmarks/str_scan.txt', '112000') }
    @{ Name = 'array_walk';    Args = @('4000000');                          High = @('16000000') }
    @{ Name = 'vec_growth';    Args = @('24000000');                         High = @('96000000') }
    @{ Name = 'call_overhead'; Args = @('40000000');                         High = @('160000000') }
    @{ Name = 'fib';           Args = @('28', '128');                        High = @('28', '512') }
    @{ Name = 'perf_compare';  Args = @('8');                                High = @('32') }
)

$columns = @('miko', 'go', 'rust', 'c-gcc', 'c-clang')

# Which benchmark x column cells are known to compare two different compilers
# rather than two different languages. A footnote, never a silent exclusion: the
# number stays in the table and is marked.
#
# array_walk: Go's indexed loop over a [256]int64 is not vectorised by the Go
# compiler at this shape, while clang vectorises the C and Miko columns. Measured
# 353.6 ms (Go) vs 83.2 ms (Miko) is a difference between compilers, not between
# languages - the same class of mistake as reading a gcc/clang gap as a language
# property.
$footnotes = @{
    'array_walk/go' = 'Go does not vectorise this indexed loop; the gap is a compiler difference, not a language one'
}

if ($Only) {
    $benchmarks = $benchmarks | Where-Object { $_.Name -eq $Only }
    if (-not $benchmarks) { Write-Host "bench-xlang: EX_CONFIG: no benchmark named '$Only'"; exit 1 }
}

# ---------------------------------------------------------------- H0
$floorPath = Join-Path $outRoot 'floor.json'
$missing = New-Object System.Collections.Generic.List[string]
if (-not (Test-Path -LiteralPath $floorPath)) {
    Write-Host 'bench-xlang: ENV_UNREADY: no floor.json - run tools/floor-xlang.ps1 -Json first'
    Write-Host '  Without a floor the workload ratio cannot be computed, so nothing here'
    Write-Host '  would say whether a reading is mostly startup.'
    exit 78
}
$floorData = Get-Content $floorPath -Raw | ConvertFrom-Json
$floors = @{}
foreach ($property in $floorData.columns.PSObject.Properties) {
    $floors[$property.Name] = [double]$property.Value.Median
}

foreach ($bench in $benchmarks) {
    foreach ($column in $columns) {
        $path = Join-Path $outRoot "$column/$($bench.Name)$exeSuffix"
        if (-not (Test-Path -LiteralPath $path)) { $missing.Add("$column/$($bench.Name)") }
        elseif ((Get-Item -LiteralPath $path).Length -le 0) { $missing.Add("$column/$($bench.Name) (empty)") }
        if (-not $floors.ContainsKey($column)) { $missing.Add("floor for '$column'") }
    }
}
if ($missing.Count -gt 0) {
    foreach ($m in $missing) { Write-Host "bench-xlang: ENV_UNREADY: missing $m" }
    Write-Host '  run tools/build-xlang.ps1 and tools/floor-xlang.ps1 -Json'
    exit 78
}

$failures = New-Object System.Collections.Generic.List[string]
function Add-Failure([string]$message) { $script:failures.Add($message); Write-Host "  FAIL  $message" }

function Measure-Once {
    param([string]$Exe, [string[]]$ArgumentList)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Push-Location $RepoRoot
    try {
        $output = & $Exe @ArgumentList 2>&1
        $status = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    $sw.Stop()
    $ms = $sw.Elapsed.TotalMilliseconds
    # The injection rewrites the reading, not the program: the binary still runs and
    # still prints, which is why H1 has to stay green under this switch. If H1 fails
    # here, the injection changed the subject and is worthless as a control.
    if ($InjectZeroTimings) { $ms = 0 }
    return [pscustomobject]@{
        Ms     = $ms
        Exit   = $status
        Output = ($output | Out-String).Trim()
    }
}

function Measure-MedianOf {
    param([string]$Exe, [string[]]$ArgumentList, [int]$Reps)
    $null = Measure-Once -Exe $Exe -ArgumentList $ArgumentList
    $values = New-Object System.Collections.Generic.List[double]
    for ($i = 0; $i -lt $Reps; $i++) {
        $r = Measure-Once -Exe $Exe -ArgumentList $ArgumentList
        if ($r.Exit -eq 0) { $values.Add($r.Ms) }
    }
    if ($values.Count -eq 0) { return $null }
    $sorted = $values.ToArray() | Sort-Object
    return [double]$sorted[[int][math]::Floor($sorted.Count / 2)]
}

Write-Host ''
Write-Host "bench-xlang: $Rounds interleaved rounds, $Warmup warm-up(s), tolerance +/-$tolerance% (from $toleranceSource)"

# ---------------------------------------------------------------- H4: optimisation tier
# Read from the artifacts' recorded provenance rather than from a comment: the build
# script stamps the level it used into build.json, and a mismatch here means the
# table below is not about the compiler people get.
$buildManifest = Join-Path $outRoot 'build.json'
if (Test-Path -LiteralPath $buildManifest) {
    $manifest = Get-Content $buildManifest -Raw | ConvertFrom-Json
    $levels = @{}
    foreach ($property in $manifest.levels.PSObject.Properties) { $levels[$property.Name] = $property.Value }
    $expected = @{ 'miko' = '-O2'; 'go' = 'n/a'; 'rust' = 'opt-level=2'; 'c-gcc' = '-O2'; 'c-clang' = '-O2' }
    foreach ($column in $columns) {
        if ($levels.ContainsKey($column) -and $expected.ContainsKey($column)) {
            if ($levels[$column] -ne $expected[$column]) {
                Add-Failure "H4: column '$column' was built at '$($levels[$column])', expected '$($expected[$column])'"
            }
        }
    }
} else {
    Write-Host "bench-xlang: H4 not checked - no $buildManifest (run tools/build-xlang.ps1)"
}

# ---------------------------------------------------------------- -VerifyOnly
# Two questions that were being answered by one command, and must not be:
#
#   "is the ledger readable and correctly shaped?"  -> answerable at ANY load, because
#                                                      it reads a file and checks it
#   "are the numbers still accurate?"               -> answerable only at < 10% load
#
# The read-back after -Record is the first question. Running a full sweep to answer it
# means the second question's precondition gets applied to the first, so on a busy host
# the read-back refuses and reports "not verified" - indistinguishable from "the ledger
# was never written". That is the F6 shape one layer down: a check whose green and
# whose red both mean something other than their names.
#
# -VerifyOnly therefore reads the ledger, reports its shape, and stops before any
# timing. It never claims the numbers are accurate; it claims the file can be read and
# parsed, which is a separate and always-answerable fact.
if ($VerifyOnly) {
    $verifyPath = Join-Path $outRoot 'ledger.json'
    Write-Host ''
    Write-Host 'xlang: -VerifyOnly - reading the ledger, measuring nothing'
    if (-not (Test-Path -LiteralPath $verifyPath)) {
        Write-Host "xlang: NO LEDGER at $verifyPath"
        Write-Host '  nothing has been recorded on this machine for this configuration'
        exit 1
    }

    $verifyProblems = New-Object System.Collections.Generic.List[string]
    try {
        $verifyLedger = Get-Content -LiteralPath $verifyPath -Raw | ConvertFrom-Json
    } catch {
        Write-Host "xlang: LEDGER IS NOT VALID JSON: $($_.Exception.Message)"
        exit 1
    }

    if (-not $verifyLedger.entries) {
        $verifyProblems.Add('the ledger has no entries object at all')
    } else {
        $entryNames = @($verifyLedger.entries.PSObject.Properties.Name | Where-Object {
                $_ -notin @('Keys', 'Values', 'Count', 'SyncRoot', 'IsReadOnly', 'IsFixedSize', 'IsSynchronized')
            })
        if ($entryNames.Count -eq 0) {
            $verifyProblems.Add('the ledger has entries but no recognisable entry keys')
        }
        foreach ($entryName in $entryNames) {
            $entry = $verifyLedger.entries.$entryName
            # The shape checks are the ones the three defects in this feature would
            # each have failed: junk members, self-ratios, and an unstamped source.
            $junk = @($entry.PSObject.Properties.Name | Where-Object {
                    $_ -in @('Keys', 'Values', 'Count', 'SyncRoot', 'IsReadOnly', 'IsFixedSize', 'IsSynchronized')
                })
            if ($junk.Count -gt 0) { $verifyProblems.Add("${entryName}: contains Hashtable members ($($junk -join ', '))") }
            if (-not $entry.source) { $verifyProblems.Add("${entryName}: no source field") }
            if ($null -eq $entry.attested) { $verifyProblems.Add("${entryName}: no attested field") }
            if (-not $entry.numerator) { $verifyProblems.Add("${entryName}: no numerator field, so a ratio has no stated direction") }
            if (-not $entry.ratios) {
                $verifyProblems.Add("${entryName}: no ratios")
            } else {
                $ratioNames = @($entry.ratios.PSObject.Properties.Name)
                if ($ratioNames.Count -eq 0) { $verifyProblems.Add("${entryName}: ratios is empty") }
                # A ratio whose numerator is missing has no stated direction, so the
                # self-ratio check cannot assume 'miko' and skip. It was written as
                # `$entry.numerator -eq 'miko'` first, which meant the one entry that
                # most needed the check - the one with no numerator at all - was the one
                # entry it did not check. Measured on a hand-built ledger carrying all
                # three historical defects: five problems reported, and the
                # `int_loop/miko: 1.0` row passed unnoticed.
                #
                # /miko is a self-ratio whenever miko is the numerator, and miko is the
                # only column this harness ever uses as one. Treating a missing
                # numerator as 'unknown, therefore maybe miko' is the safe reading.
                $numeratorIsMiko = ($entry.numerator -eq 'miko') -or (-not $entry.numerator)
                $selfRatios = if ($numeratorIsMiko) { @($ratioNames | Where-Object { $_ -match '/miko$' }) } else { @() }
                if ($selfRatios.Count -gt 0) {
                    # $selfRatios[0], not $selfRatios: a one-element array indexes to its
                    # element in PowerShell, but a one-element result from Where-Object can
                    # arrive as a bare string, and "($selfRatios)" then prints the string's
                    # character at the index - measured: "(i)" for "int_loop/miko".
                    $example = @($selfRatios)[0]
                    $verifyProblems.Add("${entryName}: $($selfRatios.Count) ratio(s) compare the numerator against itself (e.g. $example)")
                }
                $badValue = @($ratioNames | Where-Object {
                        $v = $entry.ratios.$_
                        $null -eq $v -or [double]$v -le 0
                    })
                if ($badValue.Count -gt 0) { $verifyProblems.Add("${entryName}: $($badValue.Count) ratio(s) are not positive numbers") }
            }
            Write-Host ("  entry {0}" -f $entryName)
            Write-Host ("    platform {0}   recorded {1}   rounds {2}   load {3}%" -f `
                    $entry.platform, $entry.recordedAt, $entry.rounds, $entry.machineLoad)
            Write-Host ("    source {0}   attested {1}   numerator {2}" -f `
                    $entry.source, $(if ($entry.attested -eq $false) { 'NO' } else { 'yes' }), $entry.numerator)
            if ($entry.scope) { Write-Host ("    scope: {0}" -f $entry.scope) }
            if ($entry.ratios) {
                Write-Host ("    {0} ratio(s)" -f $entry.ratios.PSObject.Properties.Name.Count)
            }
            # An unattested entry is a mechanism test, and saying so here is the whole
            # point of stamping it: a reader must not mistake it for a baseline.
            if ($entry.attested -eq $false) {
                Write-Host '    NOT A BASELINE: recorded above the load limit; valid for checking the file, not the numbers'
            }
        }
    }

    Write-Host ''
    if ($verifyProblems.Count -gt 0) {
        foreach ($problem in $verifyProblems) { Write-Host "xlang: LEDGER PROBLEM $problem" }
        Write-Host "xlang: $($verifyProblems.Count) problem(s) in the ledger"
        exit 1
    }
    Write-Host 'xlang: ledger is readable and correctly shaped'
    Write-Host 'xlang: this says nothing about whether the numbers are still accurate - that needs < 10% load and a full sweep'
    exit 0
}
# ---------------------------------------------------------------- machine load
# A reading taken on a busy machine is not wrong, it is about a different machine.
# Measured on this host: one full run at LoadPercentage 51 produced within-run spreads
# of 46.5% (str_scan/miko) and 59.6% (vec_growth/miko), against a run-to-run p90 of
# 3.0% measured when the host was quiet. The numbers were real; they were simply not
# comparable to a tolerance calibrated on an idle host.
#
# The tolerance is deliberately NOT widened to absorb this. Widening a threshold to
# cover a reading taken under load would make the threshold describe a busy machine
# forever, and the quiet-host case would then pass anything.
$machineLoad = $null
try {
    $machineLoad = [int](Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).LoadPercentage
} catch {
    # Not every platform exposes this. Absence is not a failure and must not be
    # reported as one.
}
if ($null -ne $machineLoad) {
    # 30% for a gating run, 10% for recording a baseline (see the -Record block below).
    # Two questions with different lifetimes, so deliberately not one parameter: a
    # baseline is quoted for months and must come from the quietest condition
    # available; a judgement only has to be right about today, and the +/-10% tolerance
    # already absorbs some noise.
    if ($machineLoad -ge 30) {
        Write-Host "bench-xlang: WARNING machine load is $machineLoad% - these readings are not comparable to a quiet-host baseline"
        Write-Host '  (gating tolerates 30%; recording a baseline requires < 10% - see -Record)'
        if ($StrictQuiet) {
            Write-Host 'bench-xlang: -StrictQuiet was given, so a loaded machine is not a valid measurement'
            exit 78
        }
    } else {
        Write-Host "bench-xlang: machine load $machineLoad% (quiet enough for the calibrated tolerance)"
    }
}
# ---------------------------------------------------------------- H1: output agreement
Write-Host ''
Write-Host 'H1 output agreement'
$reference = @{}
$h1Mismatches = New-Object System.Collections.Generic.List[string]
foreach ($bench in $benchmarks) {
    $seen = @{}
    foreach ($column in $columns) {
        $exe = Join-Path $outRoot "$column/$($bench.Name)$exeSuffix"
        $r = Measure-Once -Exe $exe -ArgumentList $bench.Args
        if ($r.Exit -ne 0) { Add-Failure "H1: $column/$($bench.Name) exited $($r.Exit)"; continue }
        $seen[$column] = $r.Output
    }
    if ($seen.Count -lt 2) { continue }
    # PowerShell does not allow a pipeline inside an index expression, so the first
    # present column is taken out first.
    $firstColumn = ''
    foreach ($c in $columns) { if ($seen.ContainsKey($c)) { $firstColumn = $c; break } }
    $ref = $seen[$firstColumn]
    foreach ($column in $seen.Keys) {
        if ($seen[$column] -ne $ref) {
            $h1Mismatches.Add("$($bench.Name): $column")
            Add-Failure "H1: $column/$($bench.Name) prints different lines from the reference"
        }
    }
    $reference[$bench.Name] = $ref
}
if ($h1Mismatches.Count -eq 0) { Write-Host "  ok    all $($benchmarks.Count) benchmarks agree across $($columns.Count) columns" }

# ---------------------------------------------------------------- H2': scale self-check
# 4x the n must cost at least 2.0x the time. A benchmark whose work was optimised
# away shows ~1.0 no matter how large n gets, which no performance threshold can
# catch - it runs faster, not slower.
Write-Host ''
Write-Host "H2' scale self-check (4x the work must cost >= $ScaleCheckMinimumRatio x the time)"
$scaleRatios = @{}
foreach ($bench in $benchmarks) {
    $low = Measure-MedianOf -Exe (Join-Path $outRoot "miko/$($bench.Name)$exeSuffix") -ArgumentList $bench.Args -Reps 3
    $high = Measure-MedianOf -Exe (Join-Path $outRoot "miko/$($bench.Name)$exeSuffix") -ArgumentList $bench.High -Reps 3
    $ratio = Get-MikoXlangRatio -Numerator $high -Denominator $low -What "H2' $($bench.Name)"
    if ($ratio.Kind -eq 'Degenerate') {
        Add-Failure "H2': $($ratio.Reason)"
        continue
    }
    $scaleRatios[$bench.Name] = $ratio.Value
    if ($ratio.Value -lt $ScaleCheckMinimumRatio) {
        Add-Failure ("H2': {0} took {1:N2}x the time for 4x the work - the work is not scaling, so this benchmark is not measuring what it claims" -f $bench.Name, $ratio.Value)
    } else {
        Write-Host ("  ok    {0,-14} 4n/n = {1:N2}x" -f $bench.Name, $ratio.Value)
    }
}

# ---------------------------------------------------------------- interleaved measurement
$samples = @{}
foreach ($bench in $benchmarks) {
    foreach ($column in $columns) { $samples["$($bench.Name)/$column"] = New-Object System.Collections.Generic.List[double] }
}


$exitFailures = New-Object System.Collections.Generic.List[string]
$ratioMeasured = -not $SkipRatios

if ($ratioMeasured) {
    foreach ($bench in $benchmarks) {
        foreach ($column in $columns) {
            for ($i = 0; $i -lt $Warmup; $i++) {
                $null = Measure-Once -Exe (Join-Path $outRoot "$column/$($bench.Name)$exeSuffix") -ArgumentList $bench.Args
            }
        }
    }

    for ($round = 0; $round -lt $Rounds; $round++) {
        foreach ($bench in $benchmarks) {
            foreach ($column in $columns) {
                $result = Measure-Once -Exe (Join-Path $outRoot "$column/$($bench.Name)$exeSuffix") -ArgumentList $bench.Args
                if ($result.Exit -ne 0) { $exitFailures.Add("$column/$($bench.Name) exit $($result.Exit) round $round"); continue }
                $samples["$($bench.Name)/$column"].Add($result.Ms)
            }
        }
    }
}

function Get-Stats {
    param([double[]]$Values)
    if ($Values.Count -eq 0) { return $null }
    $sorted = $Values | Sort-Object
    $n = $sorted.Count
    $median = if ($n % 2 -eq 1) { $sorted[($n - 1) / 2] } else { ($sorted[$n / 2 - 1] + $sorted[$n / 2]) / 2 }
    $min = $sorted[0]
    $p90 = $sorted[[int][math]::Floor(0.9 * ($n - 1))]
    return [pscustomobject]@{ Min = $min; Median = $median; P90 = $p90; Spread = if ($min -gt 0) { ($p90 - $min) / $min * 100 } else { 0 } }
}

# ---------------------------------------------------------------- report
$report = [ordered]@{}
$rowCount = 0
$omitted = New-Object System.Collections.Generic.List[string]
$belowResolution = 0

if ($ratioMeasured) {
    Write-Host ''
    Write-Host ("{0,-14} {1,-9} {2,10} {3,10} {4,10} {5,8} {6,9} {7}" -f 'benchmark', 'column', 'min ms', 'median ms', 'p90 ms', 'p90/min', 'W/t', 'verdict')
    Write-Host ('-' * 96)
}

foreach ($bench in $benchmarks) {
    $anyRow = $false
    foreach ($column in $columns) {
        if (-not $ratioMeasured) { continue }
        $st = Get-Stats $samples["$($bench.Name)/$column"].ToArray()
        if ($null -eq $st) { continue }
        $anyRow = $true
        $workRatio = if ($floors[$column] -gt 0) { Get-MikoXlangRatio -Numerator $st.Median -Denominator $floors[$column] -What "W/t" } else { $null }
        $wt = if ($workRatio -and $workRatio.Kind -eq 'Ok') { $workRatio.Value } else { 0 }

        $resolution = Test-MikoXlangResolution -MedianMs $st.Median -Label "$column/$($bench.Name)"
        if (-not $resolution.Ok) { $belowResolution++; Add-Failure $resolution.Reason }

        $verdict = ''
        if ($workRatio -and $workRatio.Kind -eq 'Degenerate') {
            Add-Failure ($workRatio.Reason)
            $verdict = 'DEGENERATE'
        } elseif ($wt -lt $WorkloadFloorMultiple) {
            $verdict = 'NO-RATIO'
            $omitted.Add("$($bench.Name)/$column (W/t = $([math]::Round($wt,1))x < $WorkloadFloorMultiple)")
        } else {
            $verdict = 'ratio'
            $rowCount++
        }

        $note = if ($footnotes.ContainsKey("$($bench.Name)/$column")) { ' *' } else { '' }
        Write-Host ("{0,-14} {1,-9} {2,10:N1} {3,10:N1} {4,10:N1} {5,7:N1}% {6,8:N1}x {7}{8}" -f `
                $bench.Name, $column, $st.Min, $st.Median, $st.P90, $st.Spread, $wt, $verdict, $note)

        $report["$($bench.Name)/$column"] = [ordered]@{
            minMs = [math]::Round($st.Min, 2); medianMs = [math]::Round($st.Median, 2)
            p90Ms = [math]::Round($st.P90, 2); spreadPct = [math]::Round($st.Spread, 1)
            floorMedian = $floors[$column]; workRatio = [math]::Round($wt, 2)
            verdict = $verdict
            footnote = if ($footnotes.ContainsKey("$($bench.Name)/$column")) { $footnotes["$($bench.Name)/$column"] } else { '' }
        }
    }
    if ($anyRow) { Write-Host '' }
}

if ($exitFailures.Count -gt 0) {
    foreach ($failure in $exitFailures) { Add-Failure $failure }
}

# ---------------------------------------------------------------- summary
#
# Both counts, always. A table that quietly shrank is read as "that is how big it
# always was" - the same defect as a green that covers less than its name.
#
# @() around each count. A single filtered benchmark is not an array, and .Count on a
# scalar is the wrong question: measured with -Only int_loop, `$benchmarks.Count`
# returned the hashtable's own key count (3: Name, Args, High) instead of 1, so the
# summary printed "5/15" for a five-cell run. Same shape as the T81 guard bug - a
# count that looked like a number and was counting something else.
$totalCells = @($benchmarks).Count * @($columns).Count
Write-Host ''
if ($ratioMeasured) {
    $distinctBenchmarks = ($report.Keys | ForEach-Object { ($_ -split '/')[0] } | Sort-Object -Unique).Count
    $benchmarksWithRatio = @($report.Keys | Where-Object { $report[$_].verdict -eq 'ratio' } | ForEach-Object { ($_ -split '/')[0] } | Sort-Object -Unique).Count
    Write-Host ("xlang: {0}/{1} (bench, column) pairs passed H3 -> {2} rows carry a ratio, across {3} of {4} benchmarks" -f `
            $rowCount, $totalCells, $rowCount, $benchmarksWithRatio, $distinctBenchmarks)
    if ($omitted.Count -gt 0) {
        Write-Host ("xlang: {0}/{1} pairs FAILED H3 -> omitted from the ratio table (listed below, not silently dropped)" -f `
                $omitted.Count, $totalCells)
        foreach ($o in $omitted) { Write-Host "       omitted: $o" }
    }
    if ($belowResolution -gt 0) {
        Write-Host ("xlang: {0} measurement(s) were BELOW-RESOLUTION" -f $belowResolution)
    }
    Write-Host ("xlang: tolerance +/-{0}% for {1} rounds (from {2})" -f $tolerance, $Rounds, $toleranceSource)
    $footnoteLines = $footnotes.Keys | Where-Object { $report.Contains($_) } | Sort-Object
    foreach ($key in $footnoteLines) { Write-Host ("xlang:   * {0}: {1}" -f $key, $footnotes[$key]) }
} else {
    Write-Host 'xlang: NOT MEASURED: cross-language ratios were skipped (-SkipRatios)'
    Write-Host '       a pass below does NOT mean any ratio was in range; the comparison never ran'
}

if ($Json) {
    $path = Join-Path $outRoot 'readings.json'
    [ordered]@{
        platform = $floorData.platform; recordedAt = (Get-Date).ToString('o')
        rounds = $Rounds; warmup = $Warmup; tolerancePct = $tolerance
        scaleRatios = $scaleRatios; samples = $report
    } | ConvertTo-Json -Depth 6 | Set-Content -Path $path -Encoding utf8
    Write-Host "bench-xlang: wrote $path"
}

# ---------------------------------------------------------------- ledger
#
# Ratios go to a ledger; absolute milliseconds do not gate. Discipline 36: only a
# ratio measured inside one interleaved round, on one machine, at one optimisation
# level, is comparable - so the ledger key covers all three, and a run under a
# different key is "unbaselined", not a regression.
#
# The key deliberately does NOT include the round count. A 3-round run and a 9-round
# run measure the same ratio; what differs is how much noise surrounds it, and that is
# handled by the per-round-count tolerance rather than by pretending they are
# different quantities.
#
# -Record writes; the default reads. There is no -NoRecord switch because "do not
# record" is what the default already does - a flag for the default state is a second
# way to say the same thing, and the two drift.
if ($ratioMeasured -and ($report.Count -gt 0)) {
    $ledgerPath = Join-Path $outRoot 'ledger.json'
    # The configuration fingerprint: what legitimately changes a ratio. Reuse the same
    # inputs tools/bench.ps1 fingerprints, plus the benchmark sources, so a change to a
    # workload invalidates its baseline instead of silently comparing two programs.
    $fingerprintFiles = New-Object System.Collections.Generic.List[string]
    foreach ($pattern in @('runtime/*.c', 'runtime/*.h')) {
        Get-ChildItem -Path (Join-Path $RepoRoot $pattern) -File -ErrorAction SilentlyContinue |
            ForEach-Object { $fingerprintFiles.Add($_.FullName) }
    }
    Get-ChildItem -Path (Join-Path $RepoRoot 'benchmarks/xlang') -File -ErrorAction SilentlyContinue |
        ForEach-Object { $fingerprintFiles.Add($_.FullName) }
    # The compilers matter too: a different gcc is a different comparison. build.json
    # already records them, so hashing it folds every version in at once.
    $buildJson = Join-Path $outRoot 'build.json'
    if (Test-Path -LiteralPath $buildJson) { $fingerprintFiles.Add($buildJson) }

    $builder = New-Object System.Text.StringBuilder
    foreach ($file in ($fingerprintFiles | Sort-Object -Unique)) {
        $relative = $file.Substring($RepoRoot.Length).TrimStart('\', '/').Replace('\', '/')
        $null = $builder.Append($relative).Append(':')
        $null = $builder.Append((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()).Append("`n")
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fingerprint = (($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($builder.ToString())) |
                ForEach-Object { $_.ToString('x2') }) -join '')
    } finally { $sha.Dispose() }

    $platform = $floorData.platform
    $ledger = @{ version = 1; entries = [ordered]@{} }
    if (Test-Path -LiteralPath $ledgerPath) {
        try { $ledger = Get-Content -LiteralPath $ledgerPath -Raw | ConvertFrom-Json } catch {
            Write-Host "bench-xlang: WARNING ledger at $ledgerPath is unreadable ($($_.Exception.Message)); treating it as empty"
            $ledger = @{ version = 1; entries = [ordered]@{} }
        }
    }

    # Only ratio-bearing cells are ledgered. A NO-RATIO cell has no ratio to compare,
    # and writing one would create an entry that can never be exercised - the stale
    # ledger shape tools/bench.ps1 already has a check for.
    $currentRatios = [ordered]@{}
    foreach ($key in $report.Keys) {
        if ($report[$key].verdict -ne 'ratio') { continue }
        $currentRatios[$key] = $report[$key].medianMs
    }

    $existing = [ordered]@{}
    if ($ledger.entries) {
        foreach ($property in $ledger.entries.PSObject.Properties) {
            # Skip the .NET Hashtable's own members. A plain @{} serialises Keys, Values,
            # Count, SyncRoot, IsReadOnly, IsFixedSize, IsSynchronized alongside the real
            # entries, and they then round-trip back in as if they were ledgers. This is
            # the same defect tools/bench.ps1 already documents at its own record site:
            # [ordered] rather than a hashtable, because ConvertTo-Json serialises a
            # Hashtable's members and not just its contents.
            if ($property.Name -in @('Keys', 'Values', 'Count', 'SyncRoot', 'IsReadOnly', 'IsFixedSize', 'IsSynchronized')) { continue }
            $existing[$property.Name] = $property.Value
        }
    }
    $ledgerKey = "$fingerprint/$platform/ratios"

    if ($Record) {
        # Refuse to write a baseline from a busy machine. A baseline built on jitter
        # pins the jitter as the standard, and every later quiet run then looks like an
        # improvement.
        #
        # TWO LOAD THRESHOLDS, AND THEY ARE NOT THE SAME NUMBER ON PURPOSE.
        #
        #   10% here    a baseline is written once and quoted for months. It has to come
        #               from the quietest condition available, because everything later
        #               is measured against it.
        #   30% below   gating a single run. The +/-10% tolerance already absorbs some
        #               noise, and a judgement only has to be right about today.
        #
        # Collapsing them into one parameter would destroy one of the two: at 10% almost
        # every everyday run would be refused, and at 30% the baseline would be recorded
        # under load and the tolerance would then be describing that load. Two questions
        # with different lifetimes get different answers.
        #
        # -RecordLoadOverride exists so the MERGE code path can be exercised on a host
        # that is never quiet. It is not a convenience: a ledger written under it is
        # stamped unattested and says so, because a baseline recorded at 91% load is a
        # description of that load, and a reader must be able to tell it apart from a
        # real one without knowing who ran it.
        $recordLoadLimit = if ($RecordLoadOverride) { 100 } else { 10 }
        if ($null -ne $machineLoad -and $machineLoad -ge $recordLoadLimit) {
            # The gap is printed, not just the verdict: "needs < 10%, current 43%" tells
            # the reader whether to wait 30 seconds or give up and use another host.
            Write-Host "bench-xlang: REFUSING to record: machine load is $machineLoad%, a baseline needs < $recordLoadLimit%"
            Write-Host '  a baseline recorded under load pins the load as the standard'
            Write-Host '  (a single gating run tolerates up to 30%; a baseline is held to 10% because it is quoted for months)'
            exit 1
        }
        if ($RecordLoadOverride) {
            Write-Host "bench-xlang: ATTENTION -RecordLoadOverride at $machineLoad% load: this ledger entry is not a baseline"
            Write-Host '  it is a mechanism test; the entry is stamped source and scope accordingly'
        }
        # The ledger holds cross-language ratios, not per-cell medians. Two reasons:
        #
        #   a ratio is comparable across machines and a median is not (discipline 36),
        #   so a ledger of medians would have to be rebuilt on every machine it runs on;
        #
        #   and the Miko column is the numerator, so `miko/miko` is 1.0 by construction.
        #   Recording it would put 9 rows in the ledger that can never move and can
        #   never fail - the stale-entry shape bench.ps1 already guards against.
        #
        # Every row is therefore "benchmark/column" with Miko (the thing under test) as
        # the numerator. A reader asking "did Miko get slower against gcc on str_scan"
        # reads str_scan/c-gcc and nothing else.
        # Merging versus replacing.
        #
        # A split sweep (-Only <name>, one benchmark per invocation) records what it
        # measured and keeps what earlier invocations put there. A whole sweep replaces,
        # because it is a complete set measured under one condition and keeping stale
        # rows from a previous configuration would mix two measurements.
        #
        # THE SPLIT SWEEP HAS A REAL LIMIT AND IT IS NOT NEGOTIABLE: nine invocations
        # ran in nine different windows, so the load differed between them. Ratios from
        # one benchmark are still a ratio from one measurement; ratios ACROSS benchmarks
        # are no longer from one measurement, and comparing str_build's 7.2x with
        # str_scan's 6.1x would be comparing two different load conditions. A split
        # baseline is therefore valid for "did this benchmark's ratio move since we
        # recorded it" and NOT for "is this benchmark worse than that one".
        #
        # That is why `source` is written into the entry rather than left to whoever
        # reads the file: the difference is invisible in the numbers.
        $isSplitSweep = [bool]$Only
        $previous = if ($existing.Contains($ledgerKey)) { $existing[$ledgerKey] } else { $null }
        $entry = [ordered]@{
            fingerprint = $fingerprint
            platform    = $platform
            recordedAt  = (Get-Date).ToString('o')
            rounds      = $Rounds
            machineLoad = $machineLoad
            source      = if ($RecordLoadOverride) { 'mechanism-test' } elseif ($isSplitSweep) { 'split-sweep' } else { 'single-sweep' }
            # attested = the load was actually below the limit. A reader deciding
            # whether to trust the entry should not have to infer it from the load
            # number, and "91% but someone used the override" must be visible.
            attested    = -not $RecordLoadOverride
            scope       = if ($RecordLoadOverride) {
                'MECHANISM TEST ONLY - recorded above the load limit with -RecordLoadOverride; not a baseline'
            } elseif ($isSplitSweep) {
                'per-benchmark only: recorded one benchmark per invocation, so ratios are not comparable across benchmarks'
            } else {
                'all benchmarks from one interleaved sweep, recorded in one window'
            }
            # Miko as numerator, expressed once here rather than implied by the key:
            # the numbers below are miko_ms / column_ms.
            numerator   = 'miko'
            # Per-benchmark load, so a split entry carries the condition each row was
            # measured under. Without this the nine windows are indistinguishable after
            # the fact, and "recorded at 2% load" would be a claim about one of them.
            loadByBenchmark = [ordered]@{}
            ratios      = [ordered]@{}
            medians     = [ordered]@{}
        }
        if ($isSplitSweep) {
            foreach ($bench in $benchmarks) { $entry.loadByBenchmark[$bench.Name] = $machineLoad }
        }
        if ($isSplitSweep -and $previous -and $previous.ratios) {
            foreach ($property in $previous.ratios.PSObject.Properties) { $entry.ratios[$property.Name] = $property.Value }
            if ($previous.medians) {
                foreach ($property in $previous.medians.PSObject.Properties) { $entry.medians[$property.Name] = $property.Value }
            }
            if ($previous.loadByBenchmark) {
                foreach ($property in $previous.loadByBenchmark.PSObject.Properties) { $entry.loadByBenchmark[$property.Name] = $property.Value }
            }
            foreach ($bench in $benchmarks) { $entry.loadByBenchmark[$bench.Name] = $machineLoad }
            Write-Host ("bench-xlang: merging into an existing {0} baseline ({1} ratio(s) already there)" -f $previous.source, $previous.ratios.PSObject.Properties.Name.Count)
        }
        foreach ($bench in $benchmarks) {
            $mikoKey = "$($bench.Name)/miko"
            if (-not $report.Contains($mikoKey)) { continue }
            $mikoMs = [double]$report[$mikoKey].medianMs
            $entry.medians[$mikoKey] = $mikoMs
            foreach ($column in $columns) {
                $key = "$($bench.Name)/$column"
                if ($column -eq 'miko') { continue }
                if (-not $report.Contains($key)) { continue }
                if ($report[$key].verdict -ne 'ratio') { continue }
                $entry.medians[$key] = [double]$report[$key].medianMs
                $ratioResult = Get-MikoXlangRatio -Numerator $mikoMs -Denominator ([double]$report[$key].medianMs) -What $key
                if ($ratioResult.Kind -eq 'Ok') {
                    $entry.ratios[$key] = [math]::Round($ratioResult.Value, 3)
                }
            }
        }
        $existing[$ledgerKey] = $entry
        [ordered]@{ version = 1; entries = $existing } | ConvertTo-Json -Depth 8 |
            Set-Content -LiteralPath $ledgerPath -Encoding utf8
        Write-Host ("bench-xlang: recorded {0} ratio(s) under {1}/{2} (source: {3})" -f `
                $entry.ratios.Count, $fingerprint.Substring(0, 16), $platform, $entry.source)
    } elseif ($existing.Contains($ledgerKey)) {
        # Contains, not ContainsKey: $existing is an [ordered]@{}, an OrderedDictionary,
        # which has Contains but not ContainsKey. Hashtable has both, which is why the
        # same call works elsewhere in this file and failed here - raised only on the
        # record path, which is the path that had never run.
        #
        # Read back and compare. A baseline nobody reads is not a baseline (T30: a
        # metadata write must have a consumer).
        #
        # The comparison walks the BASELINE's keys, not the current run's. If it walked
        # the current run, a benchmark that a later change dropped would simply stop
        # being compared and the ledger would go quiet about it - the stale-entry shape
        # that looks like coverage.
        $baseline = $existing[$ledgerKey]
        $driftCount = 0
        $compared = 0
        $missing = New-Object System.Collections.Generic.List[string]
        foreach ($key in $baseline.ratios.PSObject.Properties.Name) {
            $baselineRatio = [double]$baseline.ratios.$key
            $benchName = $key -split '/' | Select-Object -First 1
            $mikoKey = "$benchName/miko"
            if (-not $report.Contains($key) -or -not $report.Contains($mikoKey)) {
                $missing.Add($key)
                continue
            }
            if ($report[$key].verdict -ne 'ratio') {
                # It was ledgered and now it does not clear the floor. That is a change
                # in the measurement's validity, not in the ratio, and saying so is more
                # useful than silently skipping it.
                $missing.Add("$key (now NO-RATIO: W/t $($report[$key].workRatio)x)")
                continue
            }
            $ratioResult = Get-MikoXlangRatio -Numerator ([double]$report[$mikoKey].medianMs) `
                -Denominator ([double]$report[$key].medianMs) -What $key
            if ($ratioResult.Kind -ne 'Ok') { continue }
            $compared++
            $now = $ratioResult.Value
            if ($baselineRatio -gt 0) {
                $drift = ($now - $baselineRatio) / $baselineRatio * 100
                if ([math]::Abs($drift) -gt $tolerance) {
                    $driftCount++
                    Add-Failure ("ledger: {0} ratio {1:N2}x is {2:N1}% from the recorded {3:N2}x (tolerance +/-{4}%)" -f `
                            $key, $now, $drift, $baselineRatio, $tolerance)
                }
            }
        }
        if ($missing.Count -gt 0) {
            Write-Host ("bench-xlang: {0} ledgered ratio(s) could not be compared this run:" -f $missing.Count)
            foreach ($m in $missing) { Write-Host "       uncompared: $m" }
        }
        Write-Host ("bench-xlang: compared {0} ratio(s) against the baseline recorded {1}; {2} outside +/-{3}%" -f `
                $compared, ([datetime]$baseline.recordedAt).ToString('yyyy-MM-dd'), $driftCount, $tolerance)
    } else {
        # Not a failure. A new machine, a new runtime, or a new benchmark all produce a
        # new key, and a gate that is red on arrival is a gate that gets switched off.
        Write-Host ("bench-xlang: unbaselined - no ledger entry for {0}/{1}" -f $fingerprint.Substring(0, 16), $platform)
        Write-Host '  run with -Record on a quiet machine (< 10% load) to set one'
    }
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host "bench-xlang: $($failures.Count) assertion failure(s)"
    exit 1
}
if (-not $ratioMeasured) {
    Write-Host 'xlang: pass (with ratios NOT MEASURED - see above)'
    if ($RequireRatio) {
        Write-Host 'bench-xlang: -RequireRatio was given, so a run that measured no ratios is a failure'
        exit 78
    }
    exit 0
}
Write-Host 'xlang: pass'
exit 0





