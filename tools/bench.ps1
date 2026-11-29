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

$buildOutput = & $Compiler $workloadPath --compile -o $exe 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Host ($buildOutput | Out-String)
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
if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "bench: FAILED $failure" }
    Write-Host "bench: $($failures.Count) failure(s)"
    exit 1
}
Write-Host 'bench: pass'
exit 0
