# bench.ps1 - make "high performance" an assertion instead of a claim.
#
# Three tiers, and the split is the whole point:
#
#   T1  deterministic invariants. Same input, same answer, any machine. These gate CI.
#       - the collector's identity: alloc_bytes - free_bytes == live_bytes
#       - the RSS shape: peak(large) <= Ratio * peak(small), i.e. memory does not grow
#         with the workload once the collector is working. This is a ratio, not a
#         duration, which is why a slow or loaded machine cannot make it fail.
#
#   T2  cross-implementation ratio. Reported, never gated. Interpreter versus native on
#       the same program says something about the backends; it says nothing reliable
#       about whether today's commit regressed, because both sides move together.
#
#   T3  absolute wall time, checked against a recorded baseline keyed by the configuration
#       that produced it. Not part of CI, for the reason in BUILD.md: a gate that flakes
#       gets bypassed, and a bypassed gate is worse than no gate because it looks like
#       coverage.
#
# Exit codes: 0 pass, 1 fail, 78 environment not ready (discipline 9 - an environment
# fact must not be reported as a code verdict).
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Compiler = '',
    [string]$Workload = 'gc_churn',
    [int]$Small = 500000,
    [int]$Large = 4000000,
    [double]$RssRatio = 2.0,
    [int]$Runs = 7,
    [int]$TolerancePct = 10,
    # Target for GC pause as a fraction of wall time. 0.48 is the T12a figure, left where it was
    # rather than tightened to the measured value: the measurement reached 0.41 and then 0.36, but
    # the remainder has not been explained, and a threshold set to the best reading ever seen
    # turns ordinary variance into a failure. Raised only when the residual is understood.
    [double]$PauseWallTarget = 0.48,
    [switch]$Record,
    [switch]$SkipRatio,
    [switch]$SkipTiming,
    # Turns the collector off for the workload runs (MIKO_GC_NO_FREE=1), which reproduces
    # the pre-collector behaviour and must make the RSS shape assertion fail. It exists so
    # the gate can be shown to go red on purpose: a gate nobody has ever seen fail is not
    # known to work. A switch rather than a hashtable because pwsh -File cannot carry a
    # hashtable on the command line.
    [switch]$NoFreeInjection
)

$ErrorActionPreference = 'Stop'
$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$outDir = Join-Path $RepoRoot 'out/bench'
$ledgerPath = Join-Path $PSScriptRoot 'bench-ledger.json'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

function Write-EnvNotReady {
    param([string]$Message)
    Write-Host "bench: env-not-ready: $Message"
    exit 78
}

# ---------------------------------------------------------------- environment
if (-not $Compiler) {
    if ($env:MIKO_COMPILER) {
        $Compiler = $env:MIKO_COMPILER
    } else {
        foreach ($candidate in @(
                (Join-Path $RepoRoot 'build-vs-llvm/Release/miko.exe'),
                (Join-Path $RepoRoot 'build-vs-llvm/miko.exe'),
                (Join-Path $RepoRoot 'build/Release/miko.exe'),
                (Join-Path $RepoRoot "dist/miko$exeSuffix"))) {
            if (Test-Path $candidate) { $Compiler = $candidate; break }
        }
    }
}
if (-not $Compiler -or -not (Test-Path $Compiler)) {
    Write-EnvNotReady "no compiler found. Pass -Compiler, set MIKO_COMPILER, or build one. Looked for build-vs-llvm/Release/miko.exe and dist/miko$exeSuffix."
}

$workloadPath = Join-Path $RepoRoot "benchmarks/$Workload.miko"
if (-not (Test-Path $workloadPath)) {
    Write-EnvNotReady "no workload at benchmarks/$Workload.miko"
}

$platform = if ($env:OS -eq 'Windows_NT') { 'windows-x64' } else { 'posix' }

# The baseline key covers everything that legitimately changes a number: the runtime, the
# standard library, and the workload itself. This mirrors tools/fixedpoint-ledger.json,
# which is keyed by source fingerprint for exactly the same reason - a number is only
# comparable to a baseline measured from the same inputs.
function Get-ConfigFingerprint {
    param([string]$Root, [string]$BenchmarkFile)
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($pattern in @('runtime/*.c', 'runtime/*.h', 'stdlib/**/*.miko')) {
        $dir = Split-Path -Parent (Join-Path $Root $pattern)
        if (Test-Path $dir) {
            Get-ChildItem -Path (Join-Path $Root $pattern) -File -ErrorAction SilentlyContinue |
                ForEach-Object { $files.Add($_.FullName) }
        }
    }
    $files.Add($BenchmarkFile)
    $sorted = $files | Sort-Object -Unique
    $builder = New-Object System.Text.StringBuilder
    foreach ($file in $sorted) {
        $relative = $file.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/')
        $null = $builder.Append($relative).Append(':')
        $null = $builder.Append((Get-FileHash -Path $file -Algorithm SHA256).Hash.ToLowerInvariant()).Append("`n")
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($builder.ToString())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return (($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally {
        $sha.Dispose()
    }
}

function Invoke-Measured {
    param([string]$Exe, [string[]]$ArgumentList, [hashtable]$Environment, [switch]$WatchPeak)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Resolve-Path $Exe).Path
    $psi.Arguments = ($ArgumentList -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($key in $Environment.Keys) { $psi.EnvironmentVariables[$key] = $Environment[$key] }
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = [System.Diagnostics.Process]::Start($psi)
    $peak = 0
    while (-not $process.HasExited) {
        if ($WatchPeak) {
            try {
                $process.Refresh()
                if ($process.PeakWorkingSet64 -gt $peak) { $peak = $process.PeakWorkingSet64 }
            } catch { }
        }
        Start-Sleep -Milliseconds 10
    }
    $stopwatch.Stop()
    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Stdout   = $stdout.Trim()
        Stderr   = $stderr.Trim()
        PeakMb   = if ($WatchPeak) { [math]::Round($peak / 1MB, 1) } else { 0 }
        TotalMs  = $stopwatch.Elapsed.TotalMilliseconds
    }
}

# ---------------------------------------------------------------- build
$exe = Join-Path $outDir "$Workload$exeSuffix"
Write-Host "bench: workload benchmarks/$Workload.miko"
Write-Host "bench: compiler $Compiler"
Write-Host "bench: fingerprint $(Get-ConfigFingerprint -Root $RepoRoot -BenchmarkFile $workloadPath)"

# The compiler writes an intermediate <name>.ll into the system temp directory, and on this host
# a spawned program cannot write outside the workspace: measured, `miko --compile -o out/x.exe`
# fails with "failed to write LLVM IR 'C:\...\Temp\x.ll': permission denied" for any output path,
# while PowerShell itself writes to that same directory. Redirecting TMP and TEMP for the compiler
# invocation puts that intermediate inside the repository instead - measured: the .ll then appears
# in the redirected directory and the build proceeds to the C step.
#
# The redirect is scoped to the child process. Restoring afterwards matters because every
# measurement below runs in this same shell, and a temp directory that changes mid-run is the kind
# of difference that makes two otherwise identical readings incomparable.
$buildTmp = Join-Path $outDir 'tmp'
New-Item -ItemType Directory -Force -Path $buildTmp | Out-Null
$previousTmp = $env:TMP
$previousTemp = $env:TEMP
$env:TMP = $buildTmp
$env:TEMP = $buildTmp
try {
    $buildOutput = & $Compiler $workloadPath --compile -o $exe 2>&1
    $buildExit = $LASTEXITCODE
} finally {
    $env:TMP = $previousTmp
    $env:TEMP = $previousTemp
}

if ($buildExit -ne 0) {
    $text = ($buildOutput | Out-String)
    Write-Host $text

    # Two failures that are not "the workload is broken", both measured on this host, both of which
    # would otherwise appear as a compile error in the workload:
    #
    #   no writable temp      the intermediate .ll cannot be created (mitigated above; if it still
    #                         happens, TMP/TEMP is pointing somewhere unwritable again)
    #   no C headers          clang cannot find stdio.h. dist/miko-link.bat documents this: LLVM's
    #                         own installer needs the Windows SDK present, while llvm-mingw carries
    #                         its own headers. Measured: the clang on PATH refuses a one-line
    #                         `#include <stdio.h>` in a bare shell, independently of miko.
    #
    # Naming them is the difference between a person spending an afternoon on the workload and a
    # person running one command. The generic message stays for everything else.
    if ($text -match 'failed to write LLVM IR') {
        Write-Host 'bench: ENV_UNREADY: the compiler could not create its intermediate .ll file.'
        Write-Host '  The system temp directory is not writable by a spawned program here. bench.ps1'
        Write-Host '  redirects TMP/TEMP to out/bench/tmp for the build; if this still fires, that'
        Write-Host '  directory is the thing to inspect.'
        exit 78
    }
    if ($text -match "stdio\.h'? file not found|fatal error: '.*' file not found") {
        Write-Host 'bench: ENV_UNREADY: the C toolchain cannot see the system headers.'
        Write-Host '  clang found no stdio.h, so the native build cannot run. This is not the workload.'
        Write-Host '  Fix: run under a shell that has the Windows SDK in its environment, or point'
        Write-Host '  MIKO_CC at an llvm-mingw clang, which carries its own headers.'
        Write-Host '  dist/miko-link.bat documents the same constraint for the release build.'
        exit 78
    }
    Write-Host 'bench: FAILED the workload did not compile'
    exit 1
}

$failures = New-Object System.Collections.Generic.List[string]

# The injection, when asked for, is applied to every workload run in T1, so the assertions
# are shown the behaviour they are meant to reject.
$WorkloadEnvironment = @{}
if ($NoFreeInjection) {
    $WorkloadEnvironment['MIKO_GC_NO_FREE'] = '1'
    Write-Host ''
    Write-Host 'bench: INJECTION - the collector is disabled for the workload (MIKO_GC_NO_FREE=1).'
    Write-Host 'bench: this run is expected to fail; it proves the assertions can fail.'
}

# ---------------------------------------------------------------- T1: RSS shape
Write-Host ''
Write-Host 'T1 deterministic invariants (these gate CI)'
$smallRun = Invoke-Measured -Exe $exe -ArgumentList @("$Small") -Environment $WorkloadEnvironment -WatchPeak
$largeRun = Invoke-Measured -Exe $exe -ArgumentList @("$Large") -Environment $WorkloadEnvironment -WatchPeak
if ($smallRun.ExitCode -ne 0 -or $largeRun.ExitCode -ne 0) {
    $failures.Add("the workload exited non-zero (small=$($smallRun.ExitCode) large=$($largeRun.ExitCode))")
}

$ratio = if ($smallRun.PeakMb -gt 0) { $largeRun.PeakMb / $smallRun.PeakMb } else { 0 }
$shapeOk = $ratio -le $RssRatio
Write-Host ("  rss shape       n={0,-8} {1,6} MB   n={2,-8} {3,6} MB   ratio {4:N2} (limit {5:N2})  {6}" -f `
        $Small, $smallRun.PeakMb, $Large, $largeRun.PeakMb, $ratio, $RssRatio, $(if ($shapeOk) { 'ok' } else { 'FAIL' }))
if (-not $shapeOk) {
    $failures.Add(("peak RSS grew {0:N2}x from n={1} to n={2} ({3} MB -> {4} MB); the collector is not holding the live set, or it is not running" -f `
                $ratio, $Small, $Large, $smallRun.PeakMb, $largeRun.PeakMb))
}

# ---------------------------------------------------------------- T1: identity
# Parsed from the runtime's own exit report, so this is the collector's accounting and not
# a second implementation of it that could agree with itself.
$verboseEnvironment = @{}
foreach ($key in $WorkloadEnvironment.Keys) { $verboseEnvironment[$key] = $WorkloadEnvironment[$key] }
$verboseEnvironment['MIKO_GC_VERBOSE'] = '1'
$verbose = Invoke-Measured -Exe $exe -ArgumentList @("$Large") -Environment $verboseEnvironment
$gcLine = ($verbose.Stderr -split "`r?`n" | Where-Object { $_ -match '^\[gc\]' } | Select-Object -First 1)
if (-not $gcLine) {
    $failures.Add('the runtime printed no [gc] line under MIKO_GC_VERBOSE=1')
} else {
    $counters = @{}
    foreach ($match in [regex]::Matches($gcLine, '(\w+)=(\d+)')) {
        $counters[$match.Groups[1].Value] = [decimal]$match.Groups[2].Value
    }
    $alloc = $counters['alloc_bytes']
    $free = $counters['free_bytes']
    $live = $counters['live_bytes']
    $identityOk = ($alloc - $free) -eq $live
    Write-Host ("  gc identity     alloc {0} - free {1} = live {2}  {3}" -f $alloc, $free, $live, $(if ($identityOk) { 'ok' } else { 'FAIL' }))
    if (-not $identityOk) {
        $failures.Add(("alloc_bytes - free_bytes != live_bytes ({0} - {1} != {2})" -f $alloc, $free, $live))
    }
    $collections = $counters['collections']
    if ($collections -le 0) {
        $failures.Add("collections was $collections after n=$Large, so no sweep was exercised and the identity above is untested")
    } else {
        Write-Host ("  sweeps          {0} collections, peak_live {1} bytes, pause_total {2} us, pause_max {3} us" -f `
                $collections, $counters['peak_live_bytes'], $counters['pause_total_us'], $counters['pause_max_us'])
    }

    # The identity above is necessary but not sufficient, and this line is why. If the
    # collector's notion of a block size is wrong by the same amount everywhere, alloc,
    # free and live all agree with each other and the identity still holds - it compares
    # the counters to each other, not to reality. A lower bound derived from the workload
    # closes that hole: the program allocates one string per iteration, every block costs
    # at least 40 (MikoGcBlock) + 16 (MikoStringHeader) bytes plus the digits it printed in
    # total, so anything less than $Large * 56 + total means the accounting is undersized.
    $printedTotal = 0L
    if (-not [long]::TryParse($largeRun.Stdout.Trim(), [ref]$printedTotal)) {
        $failures.Add("could not read the workload's printed total from stdout, so the allocation lower bound was not checked")
    } else {
        $lowerBound = [decimal]$Large * 56 + $printedTotal
        $boundOk = $alloc -ge $lowerBound
        Write-Host ("  gc lower bound  alloc {0} >= n*56 + {1} = {2}  {3}" -f $alloc, $printedTotal, $lowerBound, $(if ($boundOk) { 'ok' } else { 'FAIL' }))
        if (-not $boundOk) {
            $failures.Add(("alloc_bytes {0} is below the minimum the workload must have allocated ({1}); the block accounting is undersized" -f $alloc, $lowerBound))
        }
    }
}

# ---------------------------------------------------------------- T2: ratio
if (-not $SkipRatio) {
    Write-Host ''
    Write-Host 'T2 cross-implementation ratio (reported, never gated)'
    # Both sides run the workload's own default size, because --run has no channel for
    # program arguments: src/main.cpp accepts exactly one positional (the input file) and
    # rejects anything after it, so an interpreted run cannot be given an n. Comparing an
    # interpreted default against a native -Large would be a comparison of two different
    # workloads, so the native side is run with no arguments as well.
    $nativeDefault = Invoke-Measured -Exe $exe -ArgumentList @() -Environment @{}
    $interp = Invoke-Measured -Exe $Compiler -ArgumentList @($workloadPath, '--run')
    if ($interp.ExitCode -eq 0 -and $nativeDefault.ExitCode -eq 0) {
        $nativeMs = if ($nativeDefault.TotalMs -gt 0) { $nativeDefault.TotalMs } else { 1 }
        Write-Host ("  interp/native   {0:N1} ms / {1:N1} ms = {2:N1}x   (both at the workload default size, n=500000)" -f `
                $interp.TotalMs, $nativeMs, ($interp.TotalMs / $nativeMs))
    } else {
        Write-Host ("  interp/native   not measured (interp exit $($interp.ExitCode), native exit $($nativeDefault.ExitCode))")
    }
}

# ---------------------------------------------------------------- T4: pause/wall
# How much of the wall clock the collector spends paused, as a ratio.
#
# One reading of this number is not a measurement. Measured on this host, the same binary with the
# same input gave 0.504 / 0.537 / 0.577 across three interleaved runs - a 15% spread - so a single
# reading near the 0.48 target cannot distinguish "at the target" from "noise beside it". Hence
# three reps, the median of the three, and one automatic retest when the median lands out of
# range: a retest that also lands out of range is a reading; one that flips is evidence that the
# window was noisy, which is worth knowing and is recorded rather than hidden.
#
# All three raw values go into the ledger. A median alone cannot be audited - it hides whether the
# three agreed or straddled the threshold - and the whole point of keeping a ledger is that the
# next person can check the claim instead of trusting it.
if (-not $SkipTiming) {
    Write-Host ''
    Write-Host ('T4 GC pause as a fraction of wall time (target <= {0})' -f $PauseWallTarget)

    # pause_total_us comes from the runtime's own report and TotalMs from the same invocation, so
    # the ratio is of one run and not of two numbers gathered at different times.
    function Measure-PauseWall {
        $run = Invoke-Measured -Exe $exe -ArgumentList @("$Large") -Environment $verboseEnvironment
        if ($run.ExitCode -ne 0) { return $null }
        $line = ($run.Stderr -split "`r?`n" | Where-Object { $_ -match '^\[gc\]' } | Select-Object -First 1)
        if (-not $line) { return $null }
        $pauseUs = $null
        foreach ($match in [regex]::Matches($line, '(\w+)=(\d+)')) {
            if ($match.Groups[1].Value -eq 'pause_total_us') { $pauseUs = [double]$match.Groups[2].Value }
        }
        if ($null -eq $pauseUs) { return $null }
        $wallUs = $run.TotalMs * 1000.0
        if ($wallUs -le 0) { return $null }
        return [pscustomobject]@{ PauseUs = $pauseUs; WallUs = $wallUs; Ratio = $pauseUs / $wallUs }
    }

    $reps = New-Object System.Collections.Generic.List[double]
    for ($i = 0; $i -lt 3; $i++) {
        $rep = Measure-PauseWall
        if ($null -eq $rep) { $failures.Add("pause/wall rep $i could not be measured"); break }
        $reps.Add($rep.Ratio)
    }

    if ($reps.Count -eq 3) {
        function Get-MedianOf3([double[]]$values) {
            $sorted = $values | Sort-Object
            return $sorted[1]
        }
        $median = Get-MedianOf3 $reps.ToArray()
        $retested = $false
        $firstReps = @($reps.ToArray())

        if ($median -gt $PauseWallTarget) {
            # One retest, exactly one. A loop that retests until the number looks right is how a
            # threshold stops meaning anything.
            Write-Host ("  out of range    median {0:N4} > {1}; retesting once" -f $median, $PauseWallTarget)
            $retest = New-Object System.Collections.Generic.List[double]
            for ($i = 0; $i -lt 3; $i++) {
                $rep = Measure-PauseWall
                if ($null -eq $rep) { break }
                $retest.Add($rep.Ratio)
            }
            if ($retest.Count -eq 3) {
                $retested = $true
                $reps = $retest
                $median = Get-MedianOf3 $reps.ToArray()
            } else {
                $failures.Add('the pause/wall retest could not be completed')
            }
        }

        $repsText = ($reps.ToArray() | ForEach-Object { '{0:N4}' -f $_ }) -join ', '
        $verdict = if ($median -le $PauseWallTarget) { 'ok' } else { 'FAIL' }
        Write-Host ("  pause/wall      median {0:N4}  reps [{1}]  ({2} reps{3})  {4}" -f `
                $median, $repsText, $reps.Count, $(if ($retested) { ', after one retest' } else { '' }), $verdict)
        if ($retested) {
            Write-Host ("  first attempt   [{0}] median {1:N4} - recorded, because a reading that flipped is information" -f `
                    (($firstReps | ForEach-Object { '{0:N4}' -f $_ }) -join ', '), (Get-MedianOf3 $firstReps))
        }
        if ($median -gt $PauseWallTarget) {
            $failures.Add(("pause/wall median {0:N4} exceeds the {1} target (reps: {2})" -f $median, $PauseWallTarget, $repsText))
        }

        $ledger = @{ version = 1; entries = @{} }
        if (Test-Path $ledgerPath) { $ledger = Get-Content $ledgerPath -Raw | ConvertFrom-Json }
        $pauseKey = "$fingerprint/$platform/$Workload/pause-wall"
        $entry = [ordered]@{
            fingerprint    = $fingerprint
            platform       = $platform
            workload       = $Workload
            metric         = 'pause-wall-ratio'
            reps           = @($reps.ToArray() | ForEach-Object { [math]::Round($_, 4) })
            median         = [math]::Round($median, 4)
            target         = $PauseWallTarget
            retested       = $retested
            firstAttempt   = @($firstReps | ForEach-Object { [math]::Round($_, 4) })
            recordedAt     = (Get-Date).ToString('o')
        }
        # The stale-workload hygiene check below reads reachable entries and needs the workload
        # name; this entry carries it, so a deleted workload makes it stale like any other.
        $entries = [ordered]@{}
        if ($ledger.entries) {
            foreach ($property in $ledger.entries.PSObject.Properties) {
                if ($property.Name -match '^[0-9a-f]{64}/' -and $property.Name -ne $pauseKey) {
                    $entries[$property.Name] = $property.Value
                }
            }
        }
        $entries[$pauseKey] = $entry
        [ordered]@{ version = 1; entries = $entries } | ConvertTo-Json -Depth 8 | Set-Content -Path $ledgerPath -Encoding utf8
        Write-Host '  recorded        pause/wall reps and median written to tools/bench-ledger.json'
    }
}

# ---------------------------------------------------------------- T3: ledger
if (-not $SkipTiming) {
    Write-Host ''
    Write-Host 'T3 absolute wall time (baseline ledger, not part of CI)'
    $fingerprint = Get-ConfigFingerprint -Root $RepoRoot -BenchmarkFile $workloadPath
    $key = "$fingerprint/$platform/$Workload"
    $samples = New-Object System.Collections.Generic.List[double]
    for ($i = 0; $i -lt $Runs; $i++) {
        $run = Invoke-Measured -Exe $exe -ArgumentList @("$Large") -Environment @{}
        if ($run.ExitCode -ne 0) {
            $failures.Add("timing run $i exited $($run.ExitCode)")
            break
        }
        $samples.Add($run.TotalMs)
    }
    if ($samples.Count -gt 0) {
        $sorted = $samples | Sort-Object
        $median = $sorted[[int][math]::Floor($sorted.Count / 2)]
        $min = $sorted[0]
        Write-Host ("  {0,-15} n={1} median {2:N1} ms  min {3:N1} ms  ({4} runs)" -f $Workload, $Large, $median, $min, $samples.Count)

        $ledger = @{ version = 1; entries = @{} }
        if (Test-Path $ledgerPath) {
            $ledger = Get-Content $ledgerPath -Raw | ConvertFrom-Json
        }
        $entry = if ($ledger.entries.PSObject.Properties.Name -contains $key) { $ledger.entries.$key } else { $null }

        if ($Record) {
            $newEntry = [ordered]@{
                fingerprint  = $fingerprint
                platform     = $platform
                workload     = $Workload
                runs         = $samples.Count
                medianMs     = [math]::Round($median, 1)
                minMs        = [math]::Round($min, 1)
                tolerancePct = $TolerancePct
                recordedAt   = (Get-Date).ToString('o')
            }
            # [ordered] rather than a plain hashtable: ConvertTo-Json serialises a
            # Hashtable's own members (Count, Keys, Values, SyncRoot, ...) alongside the
            # real keys, which silently writes junk entries into the ledger.
            $entries = [ordered]@{}
            if ($ledger.entries) {
                foreach ($property in $ledger.entries.PSObject.Properties) {
                    if ($property.Name -match '^[0-9a-f]{64}/') { $entries[$property.Name] = $property.Value }
                }
            }
            $entries[$key] = $newEntry
            [ordered]@{ version = 1; entries = $entries } | ConvertTo-Json -Depth 8 | Set-Content -Path $ledgerPath -Encoding utf8
            Write-Host "  recorded        baseline written to tools/bench-ledger.json"
        } elseif ($null -eq $entry) {
            # Not a failure. Every new machine and every runtime change produces a new key,
            # and a gate that is red on arrival is a gate that gets switched off.
            Write-Host "  unbaselined     no baseline for this configuration; run with -Record to set one"
        } else {
            $baseline = [double]$entry.medianMs
            $drift = if ($baseline -gt 0) { (($median - $baseline) / $baseline) * 100 } else { 0 }
            $limit = if ($entry.tolerancePct) { [double]$entry.tolerancePct } else { $TolerancePct }
            $driftOk = [math]::Abs($drift) -le $limit
            Write-Host ("  vs baseline     {0:N1} ms -> {1:N1} ms  {2:N1}% (limit +/-{3}%)  {4}" -f `
                    $baseline, $median, $drift, $limit, $(if ($driftOk) { 'ok' } else { 'FAIL' }))
            if (-not $driftOk) {
                $failures.Add(("median {0:N1} ms is {1:N1}% away from the recorded {2:N1} ms (limit +/-{3}%)" -f $median, $drift, $baseline, $limit))
            }
        }
    }
}

# ---------------------------------------------------------------- ledger hygiene
# Rule 3 of the ledger, taken from tools/known-defects.psd1: an entry that can no longer be
# exercised must not sit there looking like coverage. If a workload named by a baseline has
# been deleted, the baseline is stale and that is a failure, not a note.
if (Test-Path $ledgerPath) {
    $existing = Get-Content $ledgerPath -Raw | ConvertFrom-Json
    if ($existing.entries) {
        foreach ($property in $existing.entries.PSObject.Properties) {
            if ($property.Name -notmatch '^[0-9a-f]{64}/') { continue }
            $staleWorkload = $property.Value.workload
            if ($staleWorkload -and -not (Test-Path (Join-Path $RepoRoot "benchmarks/$staleWorkload.miko"))) {
                $failures.Add("STALE-PERF: the ledger has a baseline for workload '$staleWorkload' but benchmarks/$staleWorkload.miko no longer exists")
            }
        }
    }
}

# ---------------------------------------------------------------- verdict
Write-Host ''

# What was not measured. Printed before the verdict, and printed on success too, because the
# misreading this prevents happens exactly when everything passes: "bench: pass" with no word
# about the skipped sections reads as "pause/wall is within target", and it is not - that
# assertion never ran.
#
# This is the fourth time in this project that a green meant something narrower than its name:
#   40_gc_collections asserted peak>0 and passed on a stale stack pointer - the green was the
#     unsafe behaviour;
#   stdlib-diff's self column checks exit 0 plus IR existence - the green is "it compiles";
#   tests/stdlib's backends= - the green is "it compiles";
#   and this one, where ctest's bench skips the timeline entirely - the green is "the memory shape".
# Recorded as F6 in docs/PERF_FINDINGS.md.
$skipped = New-Object System.Collections.Generic.List[string]
if ($SkipRatio) { $skipped.Add('-SkipRatio: the cross-implementation interp/native ratio was not measured') }
if ($SkipTiming) { $skipped.Add('-SkipTiming: T3 absolute wall time AND T4 pause/wall were not measured') }
if ($skipped.Count -gt 0) {
    Write-Host 'bench: NOT MEASURED in this run:'
    foreach ($line in $skipped) { Write-Host "  skipped        $line" }
    if ($SkipTiming) {
        Write-Host '  consequence    a pass below does NOT mean the pause/wall target is met; the'
        Write-Host '                 assertion that would say so never ran.'
        Write-Host '                 ctest -L perf passes -SkipRatio -SkipTiming, so CTEST-LEVEL BENCH'
        Write-Host '                 AND SHELL-LEVEL BENCH ARE TWO ENVIRONMENTS AND DO NOT SPEAK FOR'
        Write-Host '                 EACH OTHER. See F6 in docs/PERF_FINDINGS.md.'
    }
    Write-Host ''
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "bench: FAILED $failure" }
    Write-Host "bench: $($failures.Count) failure(s)"
    exit 1
}
if ($skipped.Count -gt 0) {
    Write-Host ("bench: pass (with {0} section(s) not measured - see NOT MEASURED above)" -f $skipped.Count)
} else {
    Write-Host 'bench: pass'
}
exit 0
