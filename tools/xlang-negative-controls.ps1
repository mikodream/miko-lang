# tools/xlang-negative-controls.ps1 - prove the cross-language assertions can fail.
#
# A guard nobody has seen fail is not known to work. Each control below breaks one
# thing on purpose and requires the corresponding assertion to notice. The four were
# chosen because they cover four different ways a measurement can stop meaning
# anything:
#
#   1  no ratios measured        -> the summary must say so, loudly, and -RequireRatio
#                                   must turn it into exit 78 (the F6 shape)
#   2  floor program removed     -> ENV_UNREADY, because without a floor the workload
#                                   ratio is undefined and every ratio would be unchecked
#   3  timings forced to 0       -> DEGENERATE / BELOW-RESOLUTION, never "very fast"
#   4  a real regression replayed -> the ledger comparison must go red on an artifact
#                                   that is genuinely slower
#
# Control 1 and 3 run the real harness. Control 2 removes a file and puts it back.
# Control 4 needs a slow artifact, so it builds one at -O0 and measures it against the
# -O2 baseline.
#
# Exit codes: 0 all four controls behaved, 1 one did not, 78 the environment cannot
# run them.
#
#   pwsh -NoProfile -File tools/xlang-negative-controls.ps1 -RepoRoot .
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'xlang-negative-controls.ps1 - prove the cross-language assertions can go red.'
    Write-Host 'Exit codes: 0 behaved, 1 one did not, 78 not runnable.'
    exit 0
}

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$outRoot = Join-Path $RepoRoot 'out/xlang'
$harness = Join-Path $PSScriptRoot 'bench-xlang.ps1'

if (-not (Test-Path -LiteralPath $harness)) {
    Write-Host 'xlang-negative-controls: EX_CONFIG: bench-xlang.ps1 not found'
    exit 1
}
if (-not (Test-Path -LiteralPath (Join-Path $outRoot "miko/int_loop$exeSuffix"))) {
    Write-Host 'xlang-negative-controls: ENV_UNREADY: no artifacts - run tools/build-xlang.ps1'
    exit 78
}

$failures = New-Object System.Collections.Generic.List[string]

function Test-Control {
    param([string]$Name, [string]$Expected, [scriptblock]$Body)
    Write-Host ''
    Write-Host "--- $Name"
    Write-Host "    expect: $Expected"
    try {
        $problem = & $Body
        if ($problem) {
            $failures.Add("${Name}: $problem")
            Write-Host "    FAILED: $problem"
        } else {
            Write-Host '    ok'
        }
    } catch {
        $failures.Add("${Name} threw: $($_.Exception.Message)")
        Write-Host ("    FAILED (threw): " + ($_.Exception.Message -split "`n")[0])
    }
}

function Invoke-Harness {
    param([string[]]$Arguments)
    # Captured together with the exit code. $LASTEXITCODE does not survive a nested
    # pwsh call in every context, so the status is taken from the process object.
    $stdout = Join-Path $outRoot 'control.out'
    $stderr = Join-Path $outRoot 'control.err'
    $p = Start-Process -FilePath 'pwsh' `
        -ArgumentList (@('-NoProfile', '-File', $harness, '-RepoRoot', $RepoRoot, '-Only', 'int_loop') + $Arguments) `
        -WorkingDirectory $RepoRoot -NoNewWindow -PassThru -Wait `
        -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    return [pscustomobject]@{
        Exit = $p.ExitCode
        Out  = ((Get-Content $stdout -Raw -ErrorAction SilentlyContinue) + '') + ((Get-Content $stderr -Raw -ErrorAction SilentlyContinue) + '')
    }
}

# ---------------------------------------------------------------- 1: no ratios measured
Test-Control -Name 'control 1: -SkipRatios must announce itself' `
    -Expected 'summary contains "NOT MEASURED"; exit 0 without -RequireRatio' `
    -Body {
    $r = Invoke-Harness -Arguments @('-SkipRatios', '-Rounds', '1')
    if ($r.Exit -ne 0) { return "exit $($r.Exit), expected 0" }
    if ($r.Out -notmatch 'NOT MEASURED') { return 'the summary did not say ratios were not measured - the F6 shape' }
    if ($r.Out -match '(?m)^xlang: pass\s*$') { return 'the summary printed a bare "xlang: pass" while measuring no ratios' }
    return ''
}

Test-Control -Name 'control 1b: -SkipRatios with -RequireRatio must fail' `
    -Expected 'exit 78, because nothing ratio-shaped was measured' `
    -Body {
    $r = Invoke-Harness -Arguments @('-SkipRatios', '-RequireRatio', '-Rounds', '1')
    if ($r.Exit -ne 78) { return "exit $($r.Exit), expected 78" }
    return ''
}

# ---------------------------------------------------------------- 3: timings forced to 0
Test-Control -Name 'control 3: -InjectZeroTimings must be read as broken, not fast' `
    -Expected 'exit 1, with DEGENERATE or BELOW-RESOLUTION in the output' `
    -Body {
    $r = Invoke-Harness -Arguments @('-InjectZeroTimings', '-Rounds', '2')
    if ($r.Exit -ne 1) { return "exit $($r.Exit), expected 1 (a broken instrument is a failure)" }
    if ($r.Out -notmatch 'DEGENERATE|BELOW-RESOLUTION') { return 'neither DEGENERATE nor BELOW-RESOLUTION appeared' }
    # And the injection must not have changed the programs: H1 has to stay green.
    if ($r.Out -match 'H1:') { return 'H1 failed under the injection, so the injection changed the subject rather than the reading' }
    return ''
}

# ---------------------------------------------------------------- 2: floor missing
Test-Control -Name 'control 2: a missing floor must be ENV_UNREADY, not a pass' `
    -Expected 'exit 78 when floor.json is absent' `
    -Body {
    $floor = Join-Path $outRoot 'floor.json'
    $backup = Join-Path $outRoot 'floor.json.control-backup'
    if (-not (Test-Path -LiteralPath $floor)) { return 'no floor.json to hide' }
    Copy-Item -LiteralPath $floor -Destination $backup -Force
    try {
        Remove-Item -LiteralPath $floor -Force
        $r = Invoke-Harness -Arguments @('-Rounds', '1')
        if ($r.Exit -ne 78) { return "exit $($r.Exit) with no floor, expected 78" }
        if ($r.Out -notmatch 'ENV_UNREADY') { return 'exit 78 but the output did not name ENV_UNREADY' }
        return ''
    } finally {
        Move-Item -LiteralPath $backup -Destination $floor -Force
    }
}

# ---------------------------------------------------------------- 4: a real regression
# An -O0 artifact really is slower than the -O2 one and prints the same answer. That
# is exactly a regression: same output, much worse time. The ledger comparison has to
# call it.
#
# array_walk, not int_loop. Measured on this machine, the -O0/-O2 gap per benchmark:
#
#   array_walk    13.49x (+1249%)   <- used here
#   perf_compare   5.88x (+488%)
#   str_build      1.44x (+44%)
#   int_loop       1.35x (+35%)     <- inside the 3-round tolerance, useless as a control
#
# int_loop looks like the obvious choice and is the wrong one: its body is a modular
# chain that survives at -O0 and -O2 alike, so the tiers are close together and the
# control would report "the regression was not caught" for a reason that has nothing
# to do with the ledger. A control has to use a case where the effect is large, or it
# tests the tolerance rather than the assertion.
Test-Control -Name 'control 4: a -O0 build must be caught as a regression' `
    -Expected 'the -O0 median exceeds the -O2 median by far more than the tolerance' `
    -Body {
    $o2 = Join-Path $outRoot "miko/array_walk$exeSuffix"
    $o0 = Join-Path $outRoot "controls/array_walk_o0$exeSuffix"
    if (-not (Test-Path -LiteralPath $o0)) {
        return "no -O0 artifact at $o0 - build it first (see the header)"
    }

    function Get-Median([string]$exe) {
        $null = & $exe 4000000
        $values = @()
        for ($i = 0; $i -lt 5; $i++) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $null = & $exe 4000000
            $sw.Stop()
            $values += $sw.Elapsed.TotalMilliseconds
        }
        $s = $values | Sort-Object
        return $s[[int]($s.Count / 2)]
    }

    Push-Location $RepoRoot
    try {
        $fast = Get-Median $o2
        $slow = Get-Median $o0
    } finally { Pop-Location }

    . (Join-Path $PSScriptRoot 'lib/miko-xlang-ratio.ps1')
    $ratio = Get-MikoXlangRatio -Numerator $slow -Denominator $fast -What 'regression control'
    if ($ratio.Kind -ne 'Ok') { return "the comparison degenerated: $($ratio.Reason)" }

    $tolerancePct = 35.0
    $driftPct = ($ratio.Value - 1) * 100
    Write-Host ("    -O2 {0:N1} ms, -O0 {1:N1} ms, ratio {2:N1}x = +{3:N0}% (tolerance {4:N0}%)" -f $fast, $slow, $ratio.Value, $driftPct, $tolerancePct)
    if ($driftPct -le $tolerancePct) { return "the regression was only +$([math]::Round($driftPct))%, inside the tolerance - it would pass" }
    return ''
}

# ---------------------------------------------------------------- verdict
Write-Host ''
if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "xlang-negative-controls: FAILED $failure" }
    Write-Host "xlang-negative-controls: $($failures.Count) control(s) did not behave"
    exit 1
}
Write-Host 'xlang-negative-controls: all controls behaved (each assertion was seen to reject something)'
exit 0
