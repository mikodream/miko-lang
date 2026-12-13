# release-self-bootstrap-red-test.ps1 - prove the package gate can go red, for the right reason.
#
# Why both halves are required
# ---------------------------
# Discipline 256: a new guard must have TWO first executions - one with a good input that
# passes, one with a bad input that is refused. Without both, "the guard went red" and "the
# guard is permanently red" are indistinguishable from the exit code alone.
#
# Discipline 259: the refusal's message must be semantically related to the defect being
# guarded. A guard whose refusal says something unrelated is a guard that is not guarding that
# thing - and it is more dangerous than a guard that does not exist, because it gets cited as
# diligence.
#
# So this script does more than check exit codes: it checks that the message NAMES the thing
# that was broken.
#
# The two-tier structure, and why it is not laziness
# -------------------------------------------------
# Some mutations are caught before any compilation (the isolation checks, milliseconds). Others
# require running an actual --self (~130 s each). This script runs the cheap tier by default so
# it is usable in a test suite, and -Full to include the expensive ones. The cheap tier is not
# a weaker test: NC-1/NC-4 (the two that matter most) are expensive, so they are in -Full, and
# CI runs -Full.
#
#   pwsh -NoProfile -File tools/release-self-bootstrap-red-test.ps1 -RepoRoot .           # cheap
#   pwsh -NoProfile -File tools/release-self-bootstrap-red-test.ps1 -RepoRoot . -Full     # all
#
# Exit codes: 0 every case behaved as required, 1 a case did not, 1 also when the good input
# could not be produced. No 78: see tools/ctest-run.ps1.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Compiler = '',
    [switch]$Full,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/miko-package.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')

if ($Help) {
    Write-Host 'release-self-bootstrap-red-test.ps1 - require the package gate to refuse broken packages.'
    Write-Host ''
    Write-Host '  -Full    also run the cases that need a full --self (~130 s each)'
    Write-Host ''
    Write-Host 'Exit codes: 0 all cases behaved, 1 one did not.'
    exit 0
}

$gate = Join-Path $PSScriptRoot 'release-self-bootstrap.ps1'
if (-not (Test-Path -LiteralPath $gate)) {
    Write-Host "release-self-bootstrap-red-test: EX_CONFIG: no gate at $gate"
    exit 1
}

$exeSuffix = Get-MikoExeSuffix
if (-not $Compiler) { $Compiler = Join-Path $RepoRoot "dist/miko$exeSuffix" }

# The scratch directory is resolved the same way the gate resolves its package root, and for the
# same reason: GetTempPath() reads TMP, and tools/lib/miko-env.ps1 redirects TMP into the
# checkout. A first version of this file used GetTempPath() for its scratch directory and its
# final assertion then failed with
#
#   the assembled package is not isolated: I3: an ancestor of the package is a checkout: <repo>
#
# - the test harness committing the exact defect the gate had just been fixed for. Measured
# 2026-12-14 with TMP at <repo>\out\tmp-env. The resolver exists so neither file has to think
# about this again.
$scratchLocation = Find-MikoPackageRoot -RepoRoot $RepoRoot -ExeSuffix $exeSuffix
if (-not $scratchLocation.Ok) {
    Write-Host 'release-self-bootstrap-red-test: EX_CONFIG: no directory can hold the scratch tree'
    foreach ($candidate in $scratchLocation.Candidates) {
        Write-Host ("  {0,-7} {1}  [{2}] {3}" -f $candidate.Verdict, $candidate.Path, $candidate.Source, $candidate.Detail)
    }
    Write-Host '  fix: set MIKO_PACKAGE_ROOT to a writable directory outside the checkout'
    exit 1
}
Write-Host ("release-self-bootstrap-red-test: scratch root {0}  [{1}]" -f $scratchLocation.Path, $scratchLocation.Source)
$scratch = Join-Path $scratchLocation.Path ('miko-rsb-red-' + [guid]::NewGuid().ToString('N'))
$failures = New-Object System.Collections.Generic.List[string]

function Invoke-Gate([string]$archive) {
    $arguments = @('-NoProfile', '-File', $gate, '-RepoRoot', $RepoRoot, '-Generations', '3')
    if ($archive) { $arguments += @('-Source', $archive) } else { $arguments += @('-SourceRepo', $RepoRoot) }
    $output = & pwsh @arguments 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function New-Archive([string]$packageDir, [string]$name) {
    $zip = Join-Path $scratch "$name.zip"
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    Compress-Archive -Path $packageDir -DestinationPath $zip -Force
    return $zip
}

function New-BrokenPackage([string]$name, [scriptblock]$mutate) {
    $dir = Join-Path $scratch $name
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    Copy-Item -Recurse $good $dir
    & $mutate $dir
    return $dir
}

try {
    New-Item -ItemType Directory -Force -Path $scratch | Out-Null

    # ---------------------------------------------------------------- the good input
    #
    # Discipline 256's first half. Without this, every case below "fails" for the wrong reason
    # and this script would report success having measured nothing about the mutations.
    Write-Host 'release-self-bootstrap-red-test: assembling the good input'
    $good = Join-Path $scratch 'good'
    $packageRoot = New-MikoReleasePackage -Destination $good -SourceRepo $RepoRoot -CompilerPath $Compiler -ExeSuffix $exeSuffix -Quiet
    $goodArchive = New-Archive $packageRoot 'good'

    Write-Host '  running the gate on an unbroken package (this takes ~7 minutes)'
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-Gate $goodArchive
    $watch.Stop()
    if ($result.ExitCode -ne 0) {
        Write-Host ("release-self-bootstrap-red-test: the unbroken package did not pass (exit {0}), so the cases" -f $result.ExitCode)
        Write-Host '  below cannot mean anything.'
        ($result.Output -split "`n" | Select-Object -Last 25) | ForEach-Object { Write-Host "    $_" }
        exit 1
    }
    Write-Host ("  ok: the good package passes ({0:N0}s), so a failure below is caused by the mutation" -f $watch.Elapsed.TotalSeconds)

    # ---------------------------------------------------------------- the cheap cases
    #
    # Each: what is mutated, what exit code, and what the message must NAME. The NamePattern is
    # the discipline-259 assertion. It is a regex over the gate's output rather than a check
    # that the output is non-empty, because "something failed" is not evidence that the gate
    # noticed *that* thing.
    $cases = @(
        @{
            Name        = 'NC-5: miko.toolchain names a script the package does not contain'
            Mutate      = {
                param($dir)
                [System.IO.File]::WriteAllText((Join-Path $dir 'miko.toolchain'), "miko-link.sh`n",
                    (New-Object System.Text.UTF8Encoding($false)))
            }
            ExpectExit  = 78
            NamePattern = 'miko-link\.sh'
            Why         = 'the descriptor names one file, the package holds another'
        },
        @{
            Name        = 'NC-6: miko.toolchain deleted'
            Mutate      = { param($dir) Remove-Item (Join-Path $dir 'miko.toolchain') -Force }
            ExpectExit  = 78
            NamePattern = 'miko\.toolchain'
            Why         = 'without it the compiler takes its fallback path, whose failures name something else'
        },
        @{
            Name        = 'NC-7: src/ shipped inside the package'
            Mutate      = {
                param($dir)
                Copy-Item -Recurse (Join-Path $RepoRoot 'src') (Join-Path $dir 'src')
            }
            ExpectExit  = 78
            NamePattern = 'src'
            Why         = 'a release archive never ships src/, so its presence means a checkout leaked in'
        },
        @{
            Name        = 'NC-7b: CMakeLists.txt shipped inside the package'
            Mutate      = {
                param($dir)
                Copy-Item (Join-Path $RepoRoot 'CMakeLists.txt') (Join-Path $dir 'CMakeLists.txt')
            }
            ExpectExit  = 78
            NamePattern = 'CMakeLists\.txt'
            Why         = 'same class as NC-7; a second marker so the check is not tuned to one name'
        }
    )

    foreach ($case in $cases) {
        $broken = New-BrokenPackage ('case-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) $case.Mutate
        $archive = New-Archive $broken $([System.IO.Path]::GetFileName($broken))
        $result = Invoke-Gate $archive
        Remove-Item -Recurse -Force $broken -ErrorAction SilentlyContinue

        $ok = $true
        if ($result.ExitCode -ne $case.ExpectExit) {
            $failures.Add("$($case.Name): exited $($result.ExitCode), expected $($case.ExpectExit)")
            $ok = $false
        }
        if ($result.Output -notmatch $case.NamePattern) {
            $failures.Add("$($case.Name): the message does not name '$($case.NamePattern)' (discipline 259)")
            $ok = $false
        }
        if ($ok) { Write-Host "  ok: refused - $($case.Name)" }
    }

    # ---------------------------------------------------------------- I1: the isolation check itself
    #
    # NC-8 originally pointed the gate's -SourceRepo at the repository root and expected a
    # refusal. It did not refuse - and that is correct behaviour, not a defect: -SourceRepo
    # names a checkout to *assemble from*, and the gate always assembles outside the checkout,
    # so the resulting package is isolated no matter which tree supplied the files.
    # Measured: exit 0 after a full green run.
    #
    # So "the package IS the repository root" is not reachable through this script's command
    # line at all. I1 remains in Test-MikoPackageIsolation as defence in depth for any future
    # caller that passes a package *path* rather than a source, and it is tested here where it
    # lives: as a unit, not through a CLI path that cannot produce the condition.
    #
    # Getting this wrong is worth recording rather than quietly deleting: a negative control
    # aimed at an unreachable state proves nothing, and had it passed by refusing for an
    # unrelated reason it would have been cited as evidence.
    $isolationAtRepo = Test-MikoPackageIsolation -Package $RepoRoot -RepoRoot $RepoRoot
    if ($isolationAtRepo.Ok) {
        $failures.Add('I1: Test-MikoPackageIsolation accepted the repository root as a package')
    } elseif ($isolationAtRepo.Detail -match 'repository root') {
        Write-Host '  ok: refused - I1: the repository root is not a package (unit check)'
    } else {
        $failures.Add("I1: refused the repository root but not by naming it: $($isolationAtRepo.Detail)")
    }

    # ---------------------------------------------------------------- the resolver, under a hostile TMP
    #
    # This is the case that failed in practice, so it belongs in the suite rather than in a
    # commit message. tools/lib/miko-env.ps1 redirects TMP into the checkout, GetTempPath()
    # follows TMP, and a gate that used GetTempPath() therefore put its package inside the
    # repository and had I3 refuse it - exit 78, reading as "the environment is not ready".
    #
    # Two assertions, because either alone is satisfiable for the wrong reason:
    #
    #   the resolver must not pick the TMP directory  (a usable path that is a checkout is the
    #                                                  defect, not the fix)
    #   the resolver must pick something usable       (refusing everything would also "not pick
    #                                                  the TMP directory")
    $tmpInsideCheckout = Join-Path $RepoRoot 'out/tmp-env'
    New-Item -ItemType Directory -Force -Path $tmpInsideCheckout | Out-Null
    $savedTmp = $env:TMP
    $savedTemp = $env:TEMP
    try {
        $env:TMP = $tmpInsideCheckout
        $env:TEMP = $tmpInsideCheckout
        $resolved = Find-MikoPackageRoot -RepoRoot $RepoRoot -ExeSuffix $exeSuffix
        if (-not $resolved.Ok) {
            $failures.Add("TMP-in-checkout: the resolver found no usable package root at all when TMP is $tmpInsideCheckout")
        } elseif ($resolved.Path.TrimEnd('\','/') -eq $tmpInsideCheckout.TrimEnd('\','/')) {
            $failures.Add("TMP-in-checkout: the resolver chose the TMP directory itself ($tmpInsideCheckout), which is inside the checkout")
        } elseif (-not (Test-Path -LiteralPath $resolved.Path)) {
            $failures.Add("TMP-in-checkout: the resolver chose $($resolved.Path), which does not exist")
        } else {
            # And the package it would build there must actually pass isolation - the resolver
            # and the check must agree, or the gate exits 78 for a disagreement between two
            # functions rather than for anything about the package.
            $probeDir = Join-Path $resolved.Path ('miko-red-probe-' + [guid]::NewGuid().ToString('N'))
            $probePackage = New-MikoReleasePackage -Destination $probeDir `
                -SourceRepo $RepoRoot -CompilerPath $Compiler -ExeSuffix $exeSuffix -Quiet
            $probeIsolation = Test-MikoPackageIsolation -Package $probePackage -RepoRoot $RepoRoot
            # Remove the directory this call created - NOT its parent.
            #
            # The first version wrote (Split-Path -Parent $probePackage), which is the resolved
            # package root itself (C:\Temp), and deleted the entire shared directory including
            # this run's own scratch tree. Measured 2026-12-14: the next case then failed with
            # "找不到路径 C:\Temp\...\good" because the good package had been deleted along with
            # everything else in C:\Temp.
            #
            # A cleanup path must be a directory the caller created. This is the same rule
            # tools/lib/miko-workdir.ps1 states for harness scratch directories, and I violated
            # it while writing the test for a gate whose whole subject is "is this really the
            # thing you think it is".
            if ($probeDir -and (Test-Path -LiteralPath $probeDir) -and
                ([System.IO.Path]::GetFileName($probeDir)).StartsWith('miko-red-probe-')) {
                Remove-Item -LiteralPath $probeDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (-not $probeIsolation.Ok) {
                $failures.Add("TMP-in-checkout: the resolver chose $($resolved.Path) but a package there fails isolation: $($probeIsolation.Detail)")
            } else {
                Write-Host ("  ok: with TMP inside the checkout, the package root resolves to {0} [{1}] and is isolated" -f $resolved.Path, $resolved.Source)
            }
        }
        # The rejected candidate must be named. A resolver that silently skipped TMP would be
        # an improvement nobody could see; this asserts the reason is recorded.
        $tmpCandidate = @($resolved.Candidates | Where-Object {
            $_.Path.TrimEnd('\','/') -eq $tmpInsideCheckout.TrimEnd('\','/')
        })
        if ($tmpCandidate.Count -gt 0 -and $tmpCandidate[0].Verdict -eq 'usable') {
            $failures.Add('TMP-in-checkout: the resolver marked the checkout TMP directory as usable')
        }
    } finally {
        $env:TMP = $savedTmp
        $env:TEMP = $savedTemp
    }

    # And the assembled package must be outside the repository, which is what makes the CLI
    # path safe. This asserts the property that replaced NC-8.
    $isolationOfGood = Test-MikoPackageIsolation -Package $packageRoot -RepoRoot $RepoRoot
    if (-not $isolationOfGood.Ok) {
        $failures.Add("the assembled package is not isolated: $($isolationOfGood.Detail)")
    } else {
        Write-Host '  ok: the assembled package is outside the checkout and passes I1-I5'
    }

    # ---------------------------------------------------------------- the expensive cases
    if ($Full) {
        $expensive = @(
            @{
                Name        = 'NC-1: compiler/token.miko removed'
                Mutate      = { param($dir) Remove-Item (Join-Path $dir 'compiler/token.miko') -Force }
                NamePattern = 'token'
                Why         = 'the compiler names the module it could not find'
            },
            @{
                Name        = 'NC-3: runtime/miko_runtime.c removed'
                Mutate      = { param($dir) Remove-Item (Join-Path $dir 'runtime/miko_runtime.c') -Force }
                NamePattern = 'miko_runtime\.c'
                Why         = 'the link script names the runtime source it could not find'
            }
        )
        foreach ($case in $expensive) {
            Write-Host "  running $($case.Name) (this takes ~2.5 minutes)"
            $broken = New-BrokenPackage ('case-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) $case.Mutate
            $archive = New-Archive $broken $([System.IO.Path]::GetFileName($broken))
            $result = Invoke-Gate $archive
            Remove-Item -Recurse -Force $broken -ErrorAction SilentlyContinue

            $ok = $true
            if ($result.ExitCode -eq 0) {
                $failures.Add("$($case.Name): the gate PASSED a package with that file removed")
                $ok = $false
            }
            if ($result.Output -notmatch $case.NamePattern) {
                $failures.Add("$($case.Name): the message does not name '$($case.NamePattern)' - $($case.Why)")
                $ok = $false
            }
            if ($ok) { Write-Host "  ok: refused - $($case.Name)" }
        }

        # ------------------------------------------------------------ NC-4: the isolation proof
        #
        # The most important case in this file, and the only one whose criterion is the
        # red/green result *itself* rather than the message.
        #
        #   mutate: remove compiler/token.miko from the PACKAGE only
        #   the repository still has compiler/token.miko
        #
        # If the gate's working directory leaked to the repository, it would compile using the
        # repository's token.miko and go GREEN. So RED is the statement "isolation held".
        #
        # Both assertions are required (see the plan, §4.2): the result AND the message. The
        # result alone cannot distinguish "isolation held" from "the compiler is broken"; the
        # message alone cannot distinguish "isolation held" from "the mutation broke something
        # else".
        Write-Host '  running NC-4 (the isolation proof, ~3 s)'
        $repoHasToken = Test-Path (Join-Path $RepoRoot 'compiler/token.miko')
        $broken = New-BrokenPackage 'nc4' { param($dir) Remove-Item (Join-Path $dir 'compiler/token.miko') -Force }
        if (-not $repoHasToken) {
            $failures.Add('NC-4: the repository has no compiler/token.miko, so the leak would not be detectable - this case cannot prove isolation here')
        } else {
            $archive = New-Archive $broken 'nc4'
            $result = Invoke-Gate $archive
            if ($result.ExitCode -eq 0) {
                $failures.Add('NC-4: the gate PASSED a package missing compiler/token.miko while the repository has it - the working directory leaked, so the gate is testing the checkout')
            } elseif ($result.Output -notmatch 'token') {
                $failures.Add('NC-4: refused, but the message does not name token - the failure came from something other than the missing module')
            } else {
                Write-Host '  ok: refused AND named token - isolation held (a leaked cwd would have gone green)'
            }
        }
        Remove-Item -Recurse -Force $broken -ErrorAction SilentlyContinue
    } else {
        Write-Host ''
        Write-Host 'release-self-bootstrap-red-test: NC-1, NC-3 and NC-4 were not run (they need a full'
        Write-Host '  --self each). Run with -Full before shipping a change to the gate: NC-4 is the'
        Write-Host '  isolation proof, and without it a green gate on the cheap cases proves much less.'
    }

} finally {
    Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "release-self-bootstrap-red-test: FAILED: $failure" }
    Write-Host ("release-self-bootstrap-red-test: {0} case(s) did not behave" -f $failures.Count)
    exit 1
}

Write-Host ''
if ($Full) {
    Write-Host 'release-self-bootstrap-red-test: every case refused for the reason it guards'
} else {
    Write-Host 'release-self-bootstrap-red-test: the cheap cases refused for the reason they guard'
    Write-Host 'release-self-bootstrap-red-test: run with -Full for NC-1/NC-3/NC-4 (the isolation proof)'
}
exit 0
