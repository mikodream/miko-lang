# bootstrap.ps1 - does the self-hosted compiler converge, and does it work?
#
# Two independent questions, both required
# ----------------------------------------
# 1. Does it *work*?  Every generation is used to compile the test corpus and the
#    program output is compared against the case's .expected file. An IR fixed point
#    says nothing about this: this repo has already had a fixed point while the
#    compiler it produced crashed on every input and emitted IR with the opcode
#    missing (`%t4 =  i64 %t3, 1`).
#
# 2. Does it *converge*?  Generation N and generation N+1 must emit byte-identical IR.
#
# Why the assertion is between adjacent generations, and not across all of them
# ---------------------------------------------------------------------------
# The old script required every generation to share one hash and reported "IR is not a
# fixed point" otherwise. On 2026-11-29 that fired with:
#
#     gen1 = ACFAD290B45D1665   (3812034 bytes)   stage0 built 10:49
#     gen2 = C296908356F4C15A   (3810989 bytes)
#     gen3 = C296908356F4C15A   (3810989 bytes)
#
# The compiler was fine. The *starting point* was old: dist/miko.exe had been built
# from earlier sources, so the first generation faithfully reproduced the old compiler
# and only the second settled onto the current one. A ladder's first rung is a
# statement about the ladder's footing, not about the compiler. Requiring gen1 == gen2
# therefore makes every stale artifact look like a language defect - which is the exact
# failure this project keeps finding: an environment fact wearing the costume of a code
# verdict.
#
# So: adjacent pairs. With -Generations 3 there are two of them, and convergence does
# not depend on where the ladder started. The first generation is still reported,
# labelled as the bootstrap transient when it differs from the second, so a reader can
# see whether the ladder started from an artifact built by other sources.
#
# Freshness is checked rather than remembered (tools/lib/miko-stage0.ps1): if the
# starting compiler predates the sources or has no recorded provenance, it is rebuilt
# first, so the transient is usually a single generation wide.
#
# Exit codes (shared contract, tools/lib/miko-outcome.ps1):
#   0    converged, and every generation compiled every case correctly
#   N    N things went wrong (a list of them is printed)
#   78   a prerequisite was missing (no stage0, no clang, no developer environment)

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$StartCompiler = '',
    [int]$Generations = 3,
    [string]$WorkDir = '',
    [string]$LedgerPath = '',
    [int]$TimeoutMs = 600000,
    [ValidateSet('auto', 'require', 'off')][string]$EnvMode = 'auto',
    [string]$Vcvars = '',
    [switch]$NoRebuild,
    [switch]$SkipCases,
    [switch]$NoLedger,
    # Diagnostics only. With fewer than three generations, convergence cannot be
    # distinguished from a stale starting point; this switch exists so that limitation
    # can be investigated on purpose, and it prints a warning in the summary.
    [switch]$AllowUnconvergedProbe,
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/miko-outcome.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-compiler-find.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-stage0.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-workdir.ps1')

if ($Help) {
    Write-Host 'bootstrap.ps1 - prove the self-hosted compiler converges and compiles correctly.'
    Write-Host ''
    Write-Host '  -Generations <n>   ladder length (default 3). Must be >= 3: convergence is asserted'
    Write-Host '                     between adjacent generations, and two pairs are needed to tell a'
    Write-Host '                     diverging compiler from a stale starting artifact'
    Write-Host '  -AllowUnconvergedProbe'
    Write-Host '                     allow n < 3 for diagnosis (the verdict proves nothing)'
    Write-Host '  -NoRebuild         do not rebuild a stale starting compiler; report it and go on'
    Write-Host '  -SkipCases         skip the behavioural check (convergence only)'
    Write-Host '  -StartCompiler     starting compiler (default: dist/miko[.exe])'
    Write-Host '  -EnvMode auto|require|off'
    Write-Host '                     auto    enter vcvars64 / create a writable TMP (default)'
    Write-Host '                     require diagnose only, never bootstrap (CI)'
    Write-Host '                     off     strip INCLUDE/LIB/TMP'
    Write-Host '  -LedgerPath        fixed-point ledger (default: tools/fixedpoint-ledger.json)'
    Write-Host '  -NoLedger          verify without touching the ledger (read-only checkouts, CI)'
    Write-MikoExitContract
    exit 0
}

$RepoRoot = (Resolve-Path $RepoRoot).Path
$exeSuffix = Get-MikoExeSuffix
if (-not $LedgerPath) { $LedgerPath = Join-Path $RepoRoot 'tools/fixedpoint-ledger.json' }
# Private scratch directory per invocation (tools/lib/miko-workdir.ps1): two concurrent
# ladders would otherwise overwrite each other's gen*.ll and report the mixture as a
# divergence. Generation artifacts are kept, because a converged hash with no IR to
# inspect is not evidence.
$workDirInfo = New-HarnessWorkDir -RepoRoot $RepoRoot -Name 'bootstrap' -Explicit $WorkDir -Keep
$WorkDir = $workDirInfo.Path

$onWindows = ($env:OS -eq 'Windows_NT')
$linkScript = if ($onWindows) { Join-Path $RepoRoot 'dist/miko-link.bat' } else { Join-Path $RepoRoot 'dist/miko-link.sh' }

if ($Generations -lt 3 -and -not $AllowUnconvergedProbe) {
    # Two generations give exactly one adjacent pair, and one pair cannot tell these two
    # situations apart:
    #   the compiler does not converge        (gen1 != gen2 because the backend drifts)
    #   the ladder started on a stale artifact (gen1 reproduces the OLD compiler)
    # Both look identical: a single disagreeing pair. Measured 2026-11-29 with a stale
    # dist/miko.exe, -Generations 2 reported
    #   IR does not converge: no adjacent generations agree (acfad290..., c2969083...)
    # and exited 1, while -Generations 3 on the same input converged cleanly at gen2==gen3.
    # So n<3 is not a cheaper check, it is a check that cannot answer the question. Lower
    # it only to reproduce something, never as a gate.
    Write-Host ("bootstrap: -Generations {0} cannot assert convergence: two adjacent pairs are needed to" -f $Generations)
    Write-Host 'bootstrap:   distinguish "the compiler does not converge" from "the ladder started on a stale'
    Write-Host 'bootstrap:   artifact". One pair disagrees in both cases.'
    Write-Host 'bootstrap:   use -Generations 3 (default), or -AllowUnconvergedProbe to diagnose deliberately.'
    exit 1
}
if (-not (Test-Path $linkScript)) {
    Write-Host "bootstrap: ENV_UNREADY(NO_LINKER): missing $linkScript"
    Write-Host 'bootstrap:   fix: git checkout -- dist/   (the link script is tracked)'
    exit $script:MikoExitEnvUnready
}

# ---------------------------------------------------------------- starting point
# Resolved before the environment probe: the probe runs a real compile through the
# compiler under test, so it needs to know where that compiler is. Asking for the
# environment first made a missing artifact look like a missing toolchain.
if (-not $StartCompiler) { $StartCompiler = Join-Path $RepoRoot "dist/miko$exeSuffix" }
# The host compiler must be the C++ front end: bootstrap compiles compiler/*.miko
# with it, and the self-hosted compiler cannot build itself from a cold start. The
# old list omitted build/Release, so a VS-only tree resolved nothing here.
$hostInfo = Resolve-MikoCompiler -RepoRoot $RepoRoot -Kind cpp `
    -ExeSuffix $exeSuffix -Caller 'bootstrap:host' -MissingIsEnvGap
if (-not $hostInfo) {
    Write-Host 'bootstrap: ENV_UNREADY(NO_COMPILER): no C++ compiler found'
    Write-Host '  fix: cmake --build build --config Release --target miko'
    exit 78
}
$hostCompiler = $hostInfo.Path

$failures = New-Object System.Collections.Generic.List[string]
$transientNote = ''

$stage0 = Get-MikoStage0Info -RepoRoot $RepoRoot -Stage0Path $StartCompiler -LedgerPath $LedgerPath
Write-Host ("bootstrap: sources fingerprint {0} ({1} files)" -f `
    $(if ($stage0.Fingerprint.Hash) { $stage0.Fingerprint.Hash.Substring(0, 16) } else { '<none>' }),
    $stage0.Fingerprint.FileCount)

if (-not $stage0.Exists) {
    Write-Host ("bootstrap: starting compiler absent: {0}" -f $StartCompiler)
} elseif ($stage0.Stale) {
    Write-Host ("bootstrap: starting compiler is STALE ({0})" -f ($stage0.Reasons -join ', '))
} else {
    Write-Host 'bootstrap: starting compiler provenance verified (fingerprint matches the ledger)'
}

# ---------------------------------------------------------------- environment
# When the compiler is about to be created, the control probe cannot run yet: it needs
# a working compiler to compile with. Everything else in the probe still runs, so a
# missing SDK or clang is still caught before any work starts.
$needRebuild = (-not $stage0.Exists) -or $stage0.Stale
$skipControl = (-not (Test-Path $StartCompiler))
if ($skipControl) {
    $envState = Get-MikoEnv -RepoRoot $RepoRoot -Mode $EnvMode -Vcvars $Vcvars -SkipControl
} else {
    $envState = Get-MikoEnv -RepoRoot $RepoRoot -Mode $EnvMode -Vcvars $Vcvars -SelfCompiler $StartCompiler
}
if ($envState.Mode -ne 'Ready') {
    Write-MikoEnvReport -Env $envState -Prefix 'bootstrap'
    if ($Json) {
        [pscustomobject]@{ converged = $false; generations = 0; problems = @($envState.Problems | ForEach-Object { $_.Code }) } |
            ConvertTo-Json -Depth 3 -Compress
    }
    exit $script:MikoExitEnvUnready
}

if ($needRebuild -and -not $NoRebuild) {
    # A stale starting point does not invalidate the fixed point (it only widens the
    # transient), but rebuilding makes the ladder reflect the sources under test, which
    # is what a gate is asking about.
    Write-Host 'bootstrap: rebuilding the starting compiler from the current sources'
    if (-not $hostCompiler) {
        Write-Host 'bootstrap: ENV_UNREADY(NO_COMPILER): no host compiler to rebuild the self-hosted one with'
        Write-Host 'bootstrap:   fix: cmake -S . -B build-vs-llvm -DMIKO_ENABLE_LLVM=ON && cmake --build build-vs-llvm --config Release --target miko'
        Write-Host 'bootstrap:   or pass -NoRebuild to bootstrap from the existing artifact'
        exit $script:MikoExitEnvUnready
    }
    $rebuild = Update-MikoStage0 -RepoRoot $RepoRoot -HostCompiler $hostCompiler -Stage0Path $StartCompiler `
        -EnvInjection $envState.Env -EnvUnset $envState.EnvUnset -TimeoutMs $TimeoutMs
    if (-not $rebuild.Ok) {
        Write-Host ("bootstrap: rebuild FAILED ({0}): {1}" -f $rebuild.Kind, $rebuild.Detail)
        if ($rebuild.Kind -in @('NO_CLANG', 'NO_TMP', 'NO_SDK', 'NO_LINKER', 'NO_COMPILER')) {
            exit $script:MikoExitEnvUnready
        }
        exit 1
    }
    Write-Host ("bootstrap: rebuilt starting compiler ({0} bytes)" -f (Get-Item $StartCompiler).Length)

    # The probe that was skipped above can run now, against the binary just produced.
    # This is the point of rebuilding first: the ladder must not start on a compiler
    # nobody has ever seen link anything.
    $verify = Get-MikoEnv -RepoRoot $RepoRoot -Mode $EnvMode -Vcvars $Vcvars -SelfCompiler $StartCompiler
    if ($verify.Mode -ne 'Ready') {
        Write-MikoEnvReport -Env $verify -Prefix 'bootstrap'
        Write-Host 'bootstrap: FAILED the freshly built compiler cannot link its own output'
        exit 1
    }
    $envState = $verify
} elseif ($needRebuild) {
    $transientNote = 'starting compiler was stale and -NoRebuild was given, so the first generation reflects older sources'
    Write-Host ("bootstrap: {0}" -f $transientNote) -ForegroundColor Yellow
}

if (-not (Test-Path $StartCompiler)) {
    Write-Host "bootstrap: ENV_UNREADY(NO_COMPILER): no starting compiler at $StartCompiler"
    Write-Host 'bootstrap:   fix: pwsh -NoProfile -File tools/rebuild-stage0.ps1'
    exit $script:MikoExitEnvUnready
}

function Invoke-Tool([string]$Exe, [string[]]$Arguments) {
    return Invoke-MikoCaptured -Exe $Exe -Arguments $Arguments -WorkingDirectory $RepoRoot `
        -TimeoutMs $TimeoutMs -EnvInjection $envState.Env -EnvUnset $envState.EnvUnset
}

function Invoke-Link([string]$Ir, [string]$Prefix) {
    $out = "$Prefix$exeSuffix"
    if ($onWindows) { return Invoke-Tool 'cmd.exe' @('/c', $linkScript, $Ir, $out) }
    return Invoke-Tool 'bash' @($linkScript, $Ir, $out)
}

function Get-Normalized([string]$text) {
    if ($null -eq $text) { return '' }
    return (($text -replace "`r`n", "`n").TrimEnd("`n"))
}

# Cases: a program whose output must match. `.reject` cases are compile-time negatives and
# are not part of this check (they produce no binary to run); `.error` cases are, because
# the binary must exist and must die with a diagnostic.
#
# A case may open its .expected with metadata lines shaped `[key=value]`, the same
# vocabulary tools/difftest.ps1 reads. Two things follow from that, and both used to be
# missing here:
#
#   * the metadata lines are not program output, so they are stripped before comparing;
#   * `backends=` names the engines a case makes a claim about, so a case that does not
#     list the engine this loop exercises is skipped rather than run and failed. Without
#     this, a case declaring [backends=interp] was compiled and run by the stage compiler,
#     passed there, and was then reported as "expected failure, got exit 0" - a harness
#     gap wearing the clothes of a defect.
#
# Every case that is not checked is now accounted for out loud. A skip that nobody reports
# is the same defect as a check that reports green without running: the score stays 28/28
# while coverage quietly shrinks, and the first person to notice is whoever discovers the
# defect that case was supposed to catch. So the scan produces three lists - checked,
# skipped-by-declaration, and excluded-as-a-compile-time-negative - and a case that fits
# none of them stops the run instead of disappearing.
#
# The engine this loop exercises is the stage compiler's native output, i.e. `self`.
$cases = @()
$skippedCases = @()
$rejectCases = @()
$caseBackend = 'self'
$caseBackendAliases = @{ 'self' = 'self'; 'self-llvm' = 'self'; 'cpp' = 'cpp'; 'cpp-llvm' = 'cpp'; 'interp' = 'interp' }
try {
if (-not $SkipCases) {
    foreach ($file in (Get-ChildItem (Join-Path $RepoRoot 'tests/diff') -Filter *.miko | Sort-Object Name)) {
        $expected = [System.IO.Path]::ChangeExtension($file.FullName, '.expected')

        # A .reject marker decides what a case IS, so it is tested before any question
        # about which files accompany it. Tested the other way round - .expected first,
        # .reject only when there is no expectation - the classification depends on which
        # file happens to exist, and the rule "a compile-time negative never enters this
        # ladder" holds only by coincidence.
        #
        # The coincidence was real and is now gone. Nothing used to give a .reject case an
        # .expected as well, so every .reject took the no-expectation branch below and was
        # excluded. A case that needs to declare `backends=` for an engine boundary needs
        # both files, and under the old order it fell through to the marker parser, landed
        # in $cases because the declaration names a real engine, and was handed to the
        # gen-N compiler as a positive case. A compile-time negative run as a positive one
        # cannot pass: the compiler is supposed to refuse it.
        #
        # This loop only ever runs positive cases, so excluding the negative one costs no
        # coverage. "self accepted a program it should have refused" is already a failure
        # in difftest, whose .reject criterion is exactly that - compile success fails the
        # case - so the assertion is made in one place rather than two.
        #
        # Consequence for markers, stated because it is not obvious: a .reject case's
        # `backends=` is validated by difftest and NOT parsed here, since the loop below
        # never sees these files. An unknown key inside such a .expected therefore does not
        # throw here; difftest refuses it. That is a division of labour, not a gap - but it
        # is the kind of thing a reader would assume works in both places.
        if (Test-Path ([System.IO.Path]::ChangeExtension($file.FullName, '.reject'))) {
            $rejectCases += $file.BaseName
            continue
        }

        if (-not (Test-Path $expected)) {
            # No expectation and no .reject marker: a case whose expectation was never
            # written. It must not be silently dropped, because "no expectation" and "not
            # checked" look identical from the outside.
            throw "bootstrap: configuration error: $($file.BaseName).miko has no .expected and no .reject, so nothing declares what it should do. Add an expectation, or a .reject marker if it is a compile-time negative."
        }

        $declared = @()
        $declaredText = ''
        $bodyLines = New-Object System.Collections.Generic.List[string]
        foreach ($line in (Get-Content $expected)) {
            if ($line -match '^\s*\[([A-Za-z][A-Za-z0-9_-]*)\s*=\s*(.*)\]\s*$') {
                $metaKey = $Matches[1]
                if ($metaKey -eq 'backends') {
                    $declaredText = $Matches[2].Trim()
                    foreach ($token in ($declaredText.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
                        $key = $token.ToLowerInvariant()
                        if ($caseBackendAliases.ContainsKey($key)) { $declared += $caseBackendAliases[$key] }
                        else { throw "bootstrap: configuration error: $($file.BaseName) declares backends=$declaredText; '$token' is not an engine. Known engines: interp, cpp-llvm, self-llvm." }
                    }
                } else {
                    # Same rule as difftest: a bracketed line is an expectation key, and a
                    # key this script does not know is a mistake, not text. Stripping it
                    # silently is how `[backend=interp]` - one missing letter - becomes
                    # "the case declared nothing", so it runs against self and the
                    # declaration never takes effect. That is the silent-declaration-loss
                    # this whole scan was rewritten to remove; absorbing unknown keys
                    # reintroduced it on one line.
                    #
                    # difftest already refuses the same input, so the two harnesses now
                    # agree on what a bracketed line means - which the header of this file
                    # claims they do.
                    throw "bootstrap: configuration error: $($file.BaseName) has an unknown expectation key '$metaKey' in $expected. difftest refuses the same key; only 'backends' is interpreted."
                }
                continue
            }
            $bodyLines.Add($line)
        }
        if ($declared.Count -gt 0 -and -not ($declared -contains $caseBackend)) {
            $skippedCases += [pscustomobject]@{ Name = $file.BaseName; Declared = $declaredText }
            continue
        }

        $cases += [pscustomobject]@{
            Name     = $file.BaseName
            Source   = $file.FullName
            Expected = $expected
            IsError  = (Test-Path ([System.IO.Path]::ChangeExtension($file.FullName, '.error')))
            Body     = ($bodyLines -join "`n")
        }
    }

    # The accounting has to close: every .miko in the directory is either checked, skipped
    # by declaration, or a declared compile-time negative. If the three lists do not add up,
    # the scan lost something and the run's score no longer describes the directory.
    $scanned = (Get-ChildItem (Join-Path $RepoRoot 'tests/diff') -Filter *.miko).Count
    $accounted = $cases.Count + $skippedCases.Count + $rejectCases.Count
    if ($accounted -ne $scanned) {
        throw "bootstrap: configuration error: scan accounted for $accounted of $scanned cases in tests/diff; $($scanned - $accounted) went missing."
    }
}
} catch {
    # A bad declaration is a defect in the test corpus, not a verdict on the compiler, and it
    # is caught here before any generation runs. Print it as one line rather than a
    # PowerShell exception dump: a gate whose output is a stack trace teaches its readers to
    # skim past it, which is how real verdicts get missed.
    Write-Host ''
    Write-Host $_.Exception.Message
    Write-Host 'bootstrap: nothing was compiled; fix the case declaration and re-run.'
    exit 1
}

# ---------------------------------------------------------------- the ladder
$ladder = @()
$compiler = $StartCompiler

for ($g = 1; $g -le $Generations; $g++) {
    $prefix = Join-Path $WorkDir "gen$g"
    foreach ($ext in @('.ll', '.ast', '.sema', $exeSuffix)) { Remove-Item ($prefix + $ext) -ErrorAction SilentlyContinue }

    $self = Invoke-Tool $compiler @('--self', $prefix)
    if ($self.ExitCode -ne 0 -or -not (Test-Path "$prefix.ll")) {
        $failures.Add("gen${g}: emitting own IR failed (exit $($self.ExitCode)) $($self.Stderr.Trim())")
        Write-Host "bootstrap: gen$g emit FAILED (exit $($self.ExitCode))"
        if ($self.Stderr) { Write-Host ("  " + $self.Stderr.Trim()) }
        break
    }

    $hash = (Get-FileHash "$prefix.ll" -Algorithm SHA256).Hash.ToLowerInvariant()
    $bytes = (Get-Item "$prefix.ll").Length

    $exe = "$prefix$exeSuffix"
    $link = Invoke-Link "$prefix.ll" $prefix
    if ($link.ExitCode -ne 0 -or -not (Test-Path $exe)) {
        $failures.Add("gen${g}: linking own IR failed (exit $($link.ExitCode)) $($link.Stderr.Trim())")
        Write-Host "bootstrap: gen$g link FAILED (exit $($link.ExitCode))"
        if ($link.Stderr) { Write-Host ("  " + $link.Stderr.Trim()) }
        break
    }

    $passed = 0
    $bad = @()
    foreach ($case in $cases) {
        $stem = Join-Path $WorkDir ("gen{0}_{1}" -f $g, $case.Name)
        $res = Invoke-Tool $exe @($case.Source, $stem)
        if ($res.ExitCode -ne 0 -or -not (Test-Path "$stem$exeSuffix")) {
            $bad += "$($case.Name): compile exit $($res.ExitCode)"
            continue
        }
        $run = Invoke-Tool "$stem$exeSuffix" @()
        $want = Get-Normalized $case.Body
        $got = Get-Normalized $run.Stdout
        if ($case.IsError) {
            if ($run.ExitCode -ne 0 -and $got -eq $want -and $run.Stderr -ne '') { $passed++ }
            else { $bad += "$($case.Name): expected failure, got exit $($run.ExitCode) out [$got]" }
            continue
        }
        if ($run.ExitCode -eq 0 -and $got -eq $want) { $passed++ }
        else { $bad += "$($case.Name): want [$want] got [$got]" }
    }

    # The score alone cannot tell "we checked everything" from "we checked what was left
    # after quietly dropping some", so the three counts are reported together and every
    # skip is named with the declaration that caused it. A reader can then see that a case
    # was not checked, and why, without diffing the directory by hand.
    $accounting = if ($SkipCases) {
        'case check skipped by -SkipCases'
    } else {
        '{0} skipped by backends=, {1} compile-time negatives excluded' -f $skippedCases.Count, $rejectCases.Count
    }
    Write-Host ("bootstrap: gen{0}  {1} bytes  {2}/{3} cases ({4})  {5}" -f `
            $g, $bytes, $passed, $cases.Count, $accounting, $hash.Substring(0, 16))
    foreach ($skipped in $skippedCases) {
        Write-Host ("bootstrap: gen{0} skipped {1} (declares backends={2}; this loop exercises {3})" -f `
                $g, $skipped.Name, $skipped.Declared, $caseBackend)
    }
    foreach ($b in $bad) { Write-Host "  $b" }
    if ($bad.Count -gt 0) { $failures.Add("gen${g}: $($bad.Count) case(s) wrong") }

    $ladder += [pscustomobject]@{ Gen = $g; Hash = $hash; Bytes = $bytes; Passed = $passed; Failed = $bad.Count }
    $compiler = $exe
}

# ---------------------------------------------------------------- convergence
# Adjacent pairs only. Gen1 is the ladder's footing, not a claim about the compiler.
$convergedPair = $null
for ($i = 0; $i -lt $ladder.Count - 1; $i++) {
    if ($ladder[$i].Hash -eq $ladder[$i + 1].Hash) {
        $convergedPair = [pscustomobject]@{
            First = $ladder[$i].Gen
            Second = $ladder[$i + 1].Gen
            Hash = $ladder[$i].Hash
        }
        break
    }
}

$converged = ($null -ne $convergedPair)
if ($AllowUnconvergedProbe -and $Generations -lt 3) {
    Write-Host ("bootstrap: WARNING: -AllowUnconvergedProbe with -Generations {0}. The verdict below cannot" -f $Generations) -ForegroundColor Yellow
    Write-Host 'bootstrap: WARNING:   distinguish a diverging compiler from a stale starting artifact. Do not gate on it.' -ForegroundColor Yellow
}
if ($ladder.Count -ge 2) {
    if ($converged) {
        Write-Host ("bootstrap: IR fixed point holds: gen{0} == gen{1} == {2}" -f `
                $convergedPair.First, $convergedPair.Second, $convergedPair.Hash.Substring(0, 16))
        # A transient generation is one that reached a *different* hash. Selecting by
        # generation number instead would accuse gen1 of being a transient even when it
        # already matches, which is the common case after a freshness rebuild.
        $transient = @($ladder | Where-Object { $_.Hash -ne $convergedPair.Hash })
        if ($transient.Count -gt 0) {
            $transientHashes = ($transient | ForEach-Object { "gen$($_.Gen)=$($_.Hash.Substring(0, 16))" }) -join ', '
            Write-Host ("bootstrap: bootstrap transient before convergence: {0} (expected when the starting compiler came from other sources)" -f $transientHashes) -ForegroundColor Yellow
        }
    } else {
        $seen = ($ladder | ForEach-Object { "gen$($_.Gen)=$($_.Hash.Substring(0, 16))" }) -join ', '
        Write-Host ("bootstrap: IR does not converge: no two adjacent generations agree ({0})" -f $seen)
        $failures.Add('IR is not a fixed point between adjacent generations')
    }
}

# ---------------------------------------------------------------- ledger
# Only the convergence section is written here. The binary's identity belongs to whoever
# built it (tools/rebuild-stage0.ps1), and bootstrap deliberately does not touch it: when
# the ladder starts from a stale artifact, bootstrap's view of that artifact is a
# statement about the ladder's footing, not about the artifact's provenance. Writing it
# here is what produced a torn ledger record on 2026-11-29 (a hash from one run next to a
# size from another), after which the freshness check called a good binary stale.
$convergedHash = if ($converged) { $convergedPair.Hash } else { '' }
if ($NoLedger) {
    Write-Host 'bootstrap: ledger update skipped (-NoLedger)'
} elseif ($stage0.Fingerprint.Hash) {
    $written = Write-MikoLedgerSection -Path $LedgerPath -SourceFingerprint $stage0.Fingerprint.Hash -Section 'convergence' -Fields @{
        converged            = $converged
        convergedHash        = $convergedHash
        convergedPair        = $(if ($converged) { "gen$($convergedPair.First)==gen$($convergedPair.Second)" } else { '' })
        generations          = $ladder.Count
        generationHashes     = (@($ladder | ForEach-Object { "gen$($_.Gen):$($_.Hash)" }) -join ' ')
        # Observations about the starting compiler, namespaced so they can never be
        # mistaken for identity. Freshness does not read these.
        observedStage0       = (ConvertTo-MikoRepoRelative -Path $StartCompiler -RepoRoot $RepoRoot)
        observedStage0Sha256 = (Get-MikoFileSha256 -Path $StartCompiler)
        observedStage0Stale  = [bool]$stage0.Stale
        observedStage0Reasons = (@($stage0.Reasons) -join ',')
        clang                = $envState.LinkScriptClang.ClangVersion
        sourceFileCount      = $stage0.Fingerprint.FileCount
        recordedAt           = (Get-Date).ToString('o')
    }
    if ($written.Ok) {
        Write-Host ("bootstrap: ledger entry {0}" -f $written.Key)
    } else {
        Write-Host ("bootstrap: warning: could not record the ledger ({0})" -f $written.Detail) -ForegroundColor Yellow
        Write-Host ("bootstrap:   the verification stands; only the receipt is missing: {0}" -f $LedgerPath)
    }
}

if ($Json) {
    [pscustomobject]@{
        converged     = $converged
        convergedHash = $convergedHash
        generations   = @($ladder | ForEach-Object { [pscustomobject]@{ gen = $_.Gen; hash = $_.Hash; bytes = $_.Bytes; passed = $_.Passed } })
        failures      = @($failures)
    } | ConvertTo-Json -Depth 5 -Compress
}

if ($failures.Count -gt 0) {
    Write-Host ("bootstrap: FAILED ({0})" -f ($failures -join '; '))
    exit $failures.Count
}

if (-not $converged) {
    Write-Host 'bootstrap: FAILED (fewer than two generations completed, so convergence could not be asserted)'
    exit 1
}

if ($SkipCases) {
    Write-Host 'bootstrap: converged (behavioural check skipped by -SkipCases)'
} else {
    Write-Host 'bootstrap: converged, and every generation compiled every case correctly'
}
exit 0

