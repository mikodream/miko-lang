# release-self-bootstrap.ps1 - from a release package, can Miko compile Miko?
#
# The claim this gate exists for
# -----------------------------
# The project's headline goal is "from a release artifact, Miko can compile Miko". Nothing in
# the repository checked it. tools/bootstrap.ps1 runs its ladder on dist/miko.exe inside a
# full checkout: src/ is present, a C++ compiler is present, the working directory is the
# repository. A change that made the shipped compiler depend on any of those would pass every
# existing gate and break the one thing the project exists for.
#
# This script unpacks a release package, proves it is a package and not a checkout, and then
# runs three generations of self-compilation *inside it*.
#
# What it asserts, and why in this order
# --------------------------------------
#   P6   isolation pre-check. Fails in milliseconds and makes every later assertion mean
#        something; run last, a leak would cost six minutes and would be discovered as "the
#        numbers look right but they are the checkout's".
#   P1   gen1 --self.                    ~150 s. Needs no C toolchain at all.
#   P2   gen1 links.                     ~3 s.   Needs a C toolchain that can find its headers.
#   P3a  gen1 --version.                 ms.     Separates "the binary cannot start" from
#   P3b  hello world: compile, link, run, compare.  "the binary starts but cannot compile".
#                                        ~3 s.
#   P4   gen2, gen3 --self.              2 x ~135 s.
#   P5   adjacent generations identical. 0 s.
#
# The cheapest-first order is a *reporting* decision, not a correctness one: it makes the log
# say which stage broke rather than only that something did.
#
# The fixed point is asserted between ADJACENT generations, never across the ladder
# ------------------------------------------------------------------------------
# This is inherited verbatim from tools/lib/miko-stage0.ps1, and it is load-bearing.
# Measured 2026-11-29: a stale dist/miko.exe produced
#
#     gen1 = ACFAD290B45D1665   <- reproduces the OLD compiler
#     gen2 = C296908356F4C15A
#     gen3 = C296908356F4C15A
#
# The compiler was fine; the ladder's footing was old. An all-generations-equal assertion
# reported "IR is not a fixed point" - a true statement about the pair (gen1,gen2) and a false
# one about the compiler. So gen1 is reported separately as a transient, and does not fail.
#
# Consequence for whoever reads a green run: three equal hashes is what you get when the
# ladder starts from a current artifact. It is not a property of the compiler.
#
# Exit codes (shared contract, tools/lib/miko-outcome.ps1):
#   0    the package compiled itself and adjacent generations agree
#   N    N assertions failed, each printed with the stage that produced it
#   78   a prerequisite is missing: the isolation check failed, no clang, no package

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # An existing release archive. Authoritative: this is the byte sequence users receive.
    [string]$Source = '',
    # A checkout to assemble a release-shaped package from. Local development only - CI uses
    # -Source, because a package assembled from the tree could accidentally include the tree.
    [string]$SourceRepo = '',
    [string]$Compiler = '',
    [string]$WorkDir = '',
    [int]$Generations = 3,
    [int]$TimeoutMs = 600000,
    [ValidateSet('auto', 'require', 'off')][string]$EnvMode = 'auto',
    [string]$Vcvars = '',
    [switch]$KeepPackage,
    # Keep the IR on success too. On failure it is always kept - that is the case a reader
    # needs it for. On success, copying three 4.6 MB IR files per run accumulated one
    # out/release-self-bootstrap-<stamp>/ directory per invocation, which is how a place for
    # failure evidence becomes a place nobody looks.
    [switch]$KeepEvidence,
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/miko-outcome.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-workdir.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-package.ps1')

if ($Help) {
    Write-Host 'release-self-bootstrap.ps1 - prove a release package can compile itself.'
    Write-Host ''
    Write-Host '  -Source <archive>    a release .tar.gz / .zip (authoritative; use this in CI)'
    Write-Host '  -SourceRepo <path>   assemble a release-shaped package from a checkout (local only)'
    Write-Host '  -Compiler <path>     the compiler to package when assembling (-SourceRepo)'
    Write-Host '  -Generations <n>     ladder length (default 3; fewer than 3 cannot assert convergence)'
    Write-Host '  -KeepPackage         do not delete the unpacked package (it lives in the temp dir)'
    Write-Host ''
    Write-Host 'Asserts, in order: package isolation, gen1 compiles, gen1 links, gen1 runs AND compiles'
    Write-Host 'a hello world, gen2/gen3 compile, adjacent generations are byte-identical.'
    Write-MikoExitContract
    exit 0
}

if ($Generations -lt 3) {
    Write-Host ("release-self-bootstrap: -Generations {0} cannot assert convergence. Two adjacent pairs are" -f $Generations)
    Write-Host 'release-self-bootstrap:   needed to tell a diverging compiler from a stale starting artifact;'
    Write-Host 'release-self-bootstrap:   one disagreeing pair is what both of those look like.'
    exit 1
}

$RepoRoot = (Resolve-Path $RepoRoot).Path
$exeSuffix = Get-MikoExeSuffix
if (-not $Compiler) { $Compiler = Join-Path $RepoRoot "dist/miko$exeSuffix" }

$failures = New-Object System.Collections.Generic.List[string]
$envUnready = 0

# A private scratch directory per invocation (tools/lib/miko-workdir.ps1): two concurrent runs
# must not overwrite each other's IR and then report the mixture as a divergence.
#
# -Keep only when the caller asked. Passing it unconditionally meant every run left its scratch
# directory behind: measured 2026-12-14, twenty-two out/release-self-bootstrap/<stamp>/
# directories accumulated over one afternoon of gate runs, and out/ is where the failure
# artefacts are supposed to be findable. A directory per run that nobody deletes is not
# evidence, it is litter.
$workDirInfo = New-HarnessWorkDir -RepoRoot $RepoRoot -Name 'release-self-bootstrap' -Explicit $WorkDir -Keep:([bool]$KeepEvidence)
$WorkDir = $workDirInfo.Path

Write-Host 'release-self-bootstrap: a release package, compiled by itself'
Write-Host ("release-self-bootstrap: scratch {0}" -f $WorkDir)

# ---------------------------------------------------------------- assemble, outside the checkout
#
# NOT GetTempPath(). tools/lib/miko-env.ps1:714-717 injects TMP=<repo>/out/tmp-env into every
# child, deliberately (its header: "TMP is redirected into the checkout, never inherited"), and
# GetTempPath() reads TMP. So under this project's own harness conventions GetTempPath()
# returns a directory inside the checkout, I3 correctly refuses the package placed there, and
# the gate exits 78 having done nothing. Measured 2026-12-14: exit 78 in 0.6 s with that TMP,
# exit 0 in 412 s with the real system temp. Find-MikoPackageRoot documents the full history;
# it is the second appearance of this trap (see tools/lib/miko-stage0.ps1:491-495).
$packageLocation = Find-MikoPackageRoot -RepoRoot $RepoRoot -ExeSuffix $exeSuffix
if (-not $packageLocation.Ok) {
    Write-Host 'release-self-bootstrap: ENV_UNREADY(NO_PACKAGE_ROOT): no directory can hold the package'
    Write-Host 'release-self-bootstrap:   a package must be writable AND outside any checkout, because a'
    Write-Host 'release-self-bootstrap:   package inside the repository can reach it by walking up.'
    foreach ($candidate in $packageLocation.Candidates) {
        Write-Host ("release-self-bootstrap:   {0,-7} {1}  [{2}] {3}" -f `
                $candidate.Verdict, $candidate.Path, $candidate.Source, $candidate.Detail)
    }
    Write-Host 'release-self-bootstrap:   fix: set MIKO_PACKAGE_ROOT to a writable directory outside the checkout'
    exit $script:MikoExitEnvUnready
}
# Printed, always, and before any work: the next reader needs to know where the evidence went.
Write-Host ("release-self-bootstrap: package root {0}  [{1}]" -f $packageLocation.Path, $packageLocation.Source)
foreach ($rejected in @($packageLocation.Candidates | Where-Object { $_.Verdict -eq 'rejected' })) {
    Write-Host ("release-self-bootstrap:   not used: {0} - {1}" -f $rejected.Path, $rejected.Detail) -ForegroundColor DarkGray
}
$packageRoot = Join-Path $packageLocation.Path ("miko-rsb-pkg-" + [guid]::NewGuid().ToString('N'))
$packageOut = Join-Path $packageRoot 'out'
$package = ''

try {
    try {
        $package = New-MikoReleasePackage -Destination $packageRoot -Source $Source -SourceRepo $SourceRepo `
            -CompilerPath $Compiler -ExeSuffix $exeSuffix
    } catch {
        Write-Host "release-self-bootstrap: ENV_UNREADY(NO_PACKAGE): $($_.Exception.Message)"
        exit $script:MikoExitEnvUnready
    }
    New-Item -ItemType Directory -Force -Path $packageOut | Out-Null

    # ---------------------------------------------------------------- P6: is this a package?
    Write-Host ''
    Write-Host '--- P6: the working directory is a package, not a checkout'
    $isolation = Test-MikoPackageIsolation -Package $package -RepoRoot $RepoRoot
    foreach ($line in $isolation.Ancestors) {
        Write-Host ("release-self-bootstrap:   ancestor {0}" -f $line) -ForegroundColor DarkGray
    }
    if (-not $isolation.Ok) {
        # Exit 78, not 1: the gate could not put itself in a position to answer the question.
        # That is different from "the package is wrong", and conflating them is how an
        # environment fact gets read as a code verdict.
        Write-Host ("release-self-bootstrap: ENV_UNREADY({0}): the gate cannot prove it is testing a package" -f ($isolation.Failures -join '+'))
        foreach ($line in ($isolation.Detail -split "`n")) {
            if ($line.Trim()) { Write-Host ("release-self-bootstrap:   {0}" -f $line) }
        }
        exit $script:MikoExitEnvUnready
    }
    Write-Host 'release-self-bootstrap: P6 ok: the package is not a checkout and no ancestor is one'
    $linkScript = $isolation.LinkScript

    # ---------------------------------------------------------------- environment
    #
    # Get-MikoEnv is the one implementation of "can this machine link anything", and it is a
    # positive control: it compiles a program through the real lineage (pwsh -> miko ->
    # system() -> link script -> clang) and runs it. Asking clang directly proves nothing
    # about that lineage - measured: with the SDK in place, clang called from a shell links
    # fine while the same clang called through the compiler's system() still fails on its
    # temporary file.
    #
    # The control compiler is the package's own binary, so the control exercises the same
    # thing the gate is about.
    $packageCompiler = Join-Path $package "miko$exeSuffix"
    $envState = Get-MikoEnv -RepoRoot $RepoRoot -Mode $EnvMode -Vcvars $Vcvars -SelfCompiler $packageCompiler
    if ($envState.Mode -ne 'Ready') {
        Write-MikoEnvReport -Env $envState -Prefix 'release-self-bootstrap'
        $envUnready = 1
    } else {
        Write-Host ("release-self-bootstrap: env ready ({0})" -f $envState.TmpDir)
    }

    function Invoke-Package {
        param([string]$Exe, [string[]]$Arguments, [int]$Timeout = 0)
        if ($Timeout -eq 0) { $Timeout = $TimeoutMs }
        # cwd INSIDE the package, always. --self resolves compiler/ from it, the toolchain
        # search resolves miko.toolchain from it, and --version reads miko.buildinfo from it;
        # every one of those would silently read the checkout instead.
        return Invoke-MikoCaptured -Exe $Exe -Arguments $Arguments -WorkingDirectory $package `
            -TimeoutMs $Timeout -EnvInjection $envState.Env -EnvUnset $envState.EnvUnset
    }

    function Invoke-PackageLink {
        param([string]$Ir, [string]$Output)
        if ($env:OS -eq 'Windows_NT') {
            return Invoke-Package -Exe 'cmd.exe' -Arguments @('/c', $linkScript.Path, $Ir, $Output)
        }
        return Invoke-Package -Exe 'bash' -Arguments @($linkScript.Path, $Ir, $Output)
    }

    $ladder = @()
    $ircSize = 1000000

    if ($envUnready -eq 0) {
        # ---------------------------------------------------------------- P1: gen1 compiles
        Write-Host ''
        Write-Host '--- P1: the package compiler compiles itself'
        $gen1 = Join-Path $packageOut 'gen1'
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $emit = Invoke-Package $packageCompiler @('--self', $gen1)
        $watch.Stop()
        if ($emit.ExitCode -ne 0 -or -not (Test-Path "$gen1.ll")) {
            # The compiler names the module it could not find, so the failure names the file
            # rather than appearing later as a link error. That is the whole reason the gate
            # does not carry a manifest: the compiler's error message IS the manifest.
            $text = (($emit.Stderr + ' ' + $emit.Stdout).Trim())
            $failures.Add("P1: the package compiler could not compile itself (exit $($emit.ExitCode)): $text")
            Write-Host "release-self-bootstrap: P1 FAILED"
            Write-Host "  $text"
        } else {
            $bytes = (Get-Item "$gen1.ll").Length
            $hash = (Get-FileHash "$gen1.ll" -Algorithm SHA256).Hash.ToLowerInvariant()
            Write-Host ("release-self-bootstrap: P1 ok: {0} bytes, {1}, {2:N1}s" -f $bytes, $hash.Substring(0,16), $watch.Elapsed.TotalSeconds)
            if ($bytes -lt $ircSize) {
                $failures.Add("P1: the IR is $bytes bytes, below the $ircSize floor - too small to be the whole compiler")
            }
            $ladder += [pscustomobject]@{ Gen = 1; Hash = $hash; Bytes = $bytes; Emit = 'package' }
        }

        # ---------------------------------------------------------------- P2: gen1 links
        if ($ladder.Count -eq 1) {
            Write-Host ''
            Write-Host '--- P2: generation 1 links'
            $gen1Exe = "$gen1$exeSuffix"
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $link = Invoke-PackageLink "$gen1.ll" $gen1Exe
            $watch.Stop()
            if ($link.ExitCode -ne 0 -or -not (Test-Path $gen1Exe)) {
                $text = (($link.Stderr + ' ' + $link.Stdout).Trim())
                $failures.Add("P2: linking generation 1 failed (exit $($link.ExitCode)): $text")
                Write-Host 'release-self-bootstrap: P2 FAILED'
                Write-Host "  $text"
            } else {
                Write-Host ("release-self-bootstrap: P2 ok: {0} bytes, {1:N1}s" -f (Get-Item $gen1Exe).Length, $watch.Elapsed.TotalSeconds)
            }
        }

        # ---------------------------------------------------------------- P3a: gen1 runs
        $gen1Exe = "$gen1$exeSuffix"
        if ($ladder.Count -eq 1 -and (Test-Path $gen1Exe)) {
            Write-Host ''
            Write-Host '--- P3a: generation 1 runs'
            $version = Invoke-Package $gen1Exe @('--version')
            $versionText = ($version.Stdout + $version.Stderr).Trim()
            if ($version.ExitCode -ne 0) {
                $failures.Add("P3a: generation 1 --version exited $($version.ExitCode): $versionText")
                Write-Host "release-self-bootstrap: P3a FAILED (exit $($version.ExitCode))"
            } elseif ($versionText -notmatch '\(miko-implemented') {
                # The parenthesised phrase is what tools/lib/miko-compiler-find.ps1 uses to tell
                # the self-hosted compiler from the C++ one. Requiring it here catches a
                # package whose binary is the wrong kind, which is otherwise a silent
                # substitution. The version NUMBER is not asserted: it comes from
                # miko.buildinfo in the working directory, which a release archive does not
                # ship, so a package legitimately reports `miko unknown`.
                $failures.Add("P3a: generation 1 does not identify as the self-hosted compiler: $versionText")
                Write-Host 'release-self-bootstrap: P3a FAILED (wrong compiler kind)'
                Write-Host "  $versionText"
            } else {
                $firstLine = ($versionText -split "`n")[0].Trim()
                Write-Host ("release-self-bootstrap: P3a ok: {0}" -f $firstLine)
            }
        }

        # ---------------------------------------------------------------- P3b: gen1 compiles
        #
        # P3a only proves the binary starts. A binary that prints a version and compiles
        # nothing would pass it. So compile, link and run a program, and compare the output -
        # the same action release.yml's "Smoke test the package" already performs, here with a
        # criterion instead of being an unasserted step.
        if ($ladder.Count -eq 1 -and (Test-Path $gen1Exe)) {
            Write-Host ''
            Write-Host '--- P3b: generation 1 compiles a program'
            $smokeSrc = Join-Path $package 'smoke.miko'
            [System.IO.File]::WriteAllText($smokeSrc, "fn main()`n{`n    print(`"package ok`");`n}`n",
                (New-Object System.Text.UTF8Encoding($false)))
            $smokePrefix = Join-Path $packageOut 'smoke'
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $compile = Invoke-Package $gen1Exe @($smokeSrc, $smokePrefix)
            $smokeExe = "$smokePrefix$exeSuffix"
            if ($compile.ExitCode -ne 0 -or -not (Test-Path $smokeExe)) {
                $text = (($compile.Stderr + ' ' + $compile.Stdout).Trim())
                $failures.Add("P3b: generation 1 could not compile a hello world (exit $($compile.ExitCode)): $text")
                Write-Host 'release-self-bootstrap: P3b FAILED'
                Write-Host "  $text"
            } else {
                $run = Invoke-Package $smokeExe @()
                $watch.Stop()
                $want = 'package ok'
                $got = (($run.Stdout -replace "`r`n", "`n") -replace "`r", "`n").Trim()
                if ($run.ExitCode -ne 0) {
                    $failures.Add("P3b: the program generation 1 compiled exited $($run.ExitCode)")
                    Write-Host ("release-self-bootstrap: P3b FAILED (exit {0})" -f $run.ExitCode)
                } elseif ($got -ne $want) {
                    $failures.Add("P3b: the program generation 1 compiled printed [$got], expected [$want]")
                    Write-Host "release-self-bootstrap: P3b FAILED"
                    Write-Host "  want [$want] got [$got]"
                } else {
                    Write-Host ("release-self-bootstrap: P3b ok: compiled, linked and ran a program ({0:N1}s)" -f $watch.Elapsed.TotalSeconds)
                }
            }
        }

        # ---------------------------------------------------------------- P4: gen2, gen3
        if ($ladder.Count -eq 1 -and (Test-Path $gen1Exe)) {
            Write-Host ''
            $compilerForNext = $gen1Exe
            for ($g = 2; $g -le $Generations; $g++) {
                Write-Host ("--- P4: generation {0} compiles itself" -f $g)
                $prefix = Join-Path $packageOut "gen$g"
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                $result = Invoke-Package $compilerForNext @('--self', $prefix)
                $watch.Stop()
                if ($result.ExitCode -ne 0 -or -not (Test-Path "$prefix.ll")) {
                    $text = (($result.Stderr + ' ' + $result.Stdout).Trim())
                    $failures.Add("P4: generation $g could not compile itself (exit $($result.ExitCode)): $text")
                    Write-Host ("release-self-bootstrap: P4 gen{0} FAILED" -f $g)
                    Write-Host "  $text"
                    break
                }
                $bytes = (Get-Item "$prefix.ll").Length
                $hash = (Get-FileHash "$prefix.ll" -Algorithm SHA256).Hash.ToLowerInvariant()
                Write-Host ("release-self-bootstrap: gen{0} {1} bytes {2} {3:N1}s" -f $g, $bytes, $hash.Substring(0,16), $watch.Elapsed.TotalSeconds)
                $ladder += [pscustomobject]@{ Gen = $g; Hash = $hash; Bytes = $bytes; Emit = "gen$($g-1)" }

                # Link it, so the next generation is produced by a *running compiler* rather
                # than by an IR file. An IR that clang accepts but that does not execute is a
                # real failure mode here (measured precedent: a fixed point held while the
                # compiler it produced crashed on every input).
                if ($g -lt $Generations) {
                    $nextExe = "$prefix$exeSuffix"
                    $link = Invoke-PackageLink "$prefix.ll" $nextExe
                    if ($link.ExitCode -ne 0 -or -not (Test-Path $nextExe)) {
                        $text = (($link.Stderr + ' ' + $link.Stdout).Trim())
                        $failures.Add("P4: linking generation $g failed (exit $($link.ExitCode)): $text")
                        Write-Host ("release-self-bootstrap: link gen{0} FAILED" -f $g)
                        Write-Host "  $text"
                        break
                    }
                    $compilerForNext = $nextExe
                }
            }
        }

        # ---------------------------------------------------------------- P5: adjacent pairs
        #
        # Only asserted when the ladder actually ran. If P1/P2/P4 already failed, the ladder is
        # short for a reason that has its own, better message - and adding "P5: fewer than two
        # generations" on top of it reports two failures for one mutation, which sends a reader
        # looking at convergence when the package is missing a file. Measured 2026-12-14: a
        # package with runtime/miko_runtime.c removed produced P2 (correct, naming the file)
        # and P5 (a cascade) and exited 2. One defect, one failure is the rule.
        Write-Host ''
        Write-Host '--- P5: adjacent generations are byte-identical'
        $ladderIntact = ($failures.Count -eq 0)
        if (-not $ladderIntact -and $ladder.Count -ge 2) {
            Write-Host 'release-self-bootstrap: P5 skipped: an earlier stage failed, so a short ladder is'
            Write-Host 'release-self-bootstrap:   explained by that failure rather than by convergence.'
        } elseif ($ladder.Count -ge 2) {
            # Adjacent only. See the header: an all-generations-equal assertion turns a stale
            # starting artifact into a language defect, which is the failure mode
            # miko-stage0.ps1 was written to end.
            $convergedPair = $null
            for ($i = 0; $i -lt $ladder.Count - 1; $i++) {
                $same = ($ladder[$i].Hash -eq $ladder[$i + 1].Hash)
                Write-Host ("release-self-bootstrap:   gen{0}==gen{1}: {2}" -f $ladder[$i].Gen, $ladder[$i + 1].Gen, $same)
                if ($same -and $null -eq $convergedPair) {
                    $convergedPair = [pscustomobject]@{ First = $ladder[$i].Gen; Second = $ladder[$i + 1].Gen; Hash = $ladder[$i].Hash }
                }
            }
            if ($null -eq $convergedPair) {
                $seen = ($ladder | ForEach-Object { "gen$($_.Gen)=$($_.Hash.Substring(0,16))" }) -join ', '
                $failures.Add("P5: no two adjacent generations agree ($seen)")
                Write-Host 'release-self-bootstrap: P5 FAILED: no adjacent pair agrees'
            } else {
                Write-Host ("release-self-bootstrap: P5 ok: gen{0} == gen{1} == {2}" -f `
                        $convergedPair.First, $convergedPair.Second, $convergedPair.Hash.Substring(0,16))
                # gen1 is reported, not required to match. It is the ladder's footing.
                $transient = @($ladder | Where-Object { $_.Hash -ne $convergedPair.Hash })
                if ($transient.Count -gt 0) {
                    $transientText = ($transient | ForEach-Object { "gen$($_.Gen)=$($_.Hash.Substring(0,16))" }) -join ', '
                    Write-Host ("release-self-bootstrap: transient before convergence: {0} (expected when the packaged compiler came from other sources)" -f $transientText) -ForegroundColor Yellow
                } else {
                    Write-Host 'release-self-bootstrap: transient: none (gen1 already equals the converged hash)'
                }
            }
        } elseif ($ladder.Count -ge 1 -and $ladderIntact) {
            # Only reached when every earlier stage passed but the ladder is still short - which
            # would mean an earlier stage silently did nothing. That is worth its own failure,
            # because it is a defect in this harness rather than in the package.
            $failures.Add("P5: only $($ladder.Count) generation(s) completed although every earlier stage reported ok")
            Write-Host 'release-self-bootstrap: P5 FAILED: fewer than two generations, but no earlier stage failed'
        } elseif ($ladder.Count -ge 1) {
            # An earlier stage failed: its message is the finding. Say so without adding a second.
            Write-Host 'release-self-bootstrap: P5 not asserted: the ladder is short because of the failure above'
        }
    }

    # ---------------------------------------------------------------- summary
    Write-Host ''
    if ($ladder.Count -gt 0) {
        Write-Host 'generations:'
        $ladder | Format-Table -AutoSize | Out-String | Write-Host
    }

} finally {
    # Evidence before cleanup: the package lives in the temp directory, but the IR is the only
    # record of why a generation did not converge, and the gate workflow collects
    # out/**/*.ll from the checkout.
    #
    # Copied on failure (always) or when -KeepEvidence was asked for. Not on success: measured
    # 2026-12-14, an afternoon of gate runs left twenty-two out/release-self-bootstrap-<stamp>/
    # directories holding 4.6 MB of IR each, which is how a directory for failure evidence
    # becomes a directory nobody reads. A copy failure must not become a verdict - the same
    # rule as Complete-HarnessWorkDir.
    $keepThisRun = ($failures.Count -gt 0) -or [bool]$KeepEvidence
    if ($keepThisRun -and (Test-Path -LiteralPath $packageOut)) {
        $evidence = Copy-MikoPackageEvidence -PackageOutDir $packageOut -RepoRoot $RepoRoot -Label 'release-self-bootstrap'
        if ($evidence.Copied) {
            Write-Host ("release-self-bootstrap: artefacts copied to {0} ({1})" -f $evidence.Path, $evidence.Detail)
        } else {
            Write-Host ("release-self-bootstrap: warning: could not keep artefacts: {0}" -f $evidence.Detail) -ForegroundColor Yellow
        }
    }
    if (-not $KeepPackage -and (Test-Path -LiteralPath $packageRoot)) {
        Remove-Item -LiteralPath $packageRoot -Recurse -Force -ErrorAction SilentlyContinue
    } elseif ($KeepPackage) {
        Write-Host ("release-self-bootstrap: package kept at {0}" -f $packageRoot)
    }
    Complete-HarnessWorkDir -WorkDir $workDirInfo
}

if ($Json) {
    [pscustomobject]@{
        package      = $Source
        generations  = $ladder.Count
        converged    = ($failures.Count -eq 0)
        hashes       = @($ladder | ForEach-Object { "gen$($_.Gen):$($_.Hash)" })
        failures     = @($failures)
        envUnready   = $envUnready
    } | ConvertTo-Json -Depth 5 -Compress
}

if ($envUnready -gt 0 -and $failures.Count -eq 0) {
    exit $script:MikoExitEnvUnready
}
if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "release-self-bootstrap: FAILED: $failure" }
    Write-Host ("release-self-bootstrap: {0} assertion(s) failed" -f $failures.Count)
    exit $failures.Count
}
Write-Host 'release-self-bootstrap: the release package compiles itself, and adjacent generations agree'
exit 0
