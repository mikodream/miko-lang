# tools/lib/miko-compiler-find.ps1 - one candidate list, one identity check.
#
# Why this file exists
# --------------------
# Six harnesses each carried their own private list of places to look for a compiler,
# and every one of those lists was missing `build/Release/miko[.exe]` - the layout a
# Visual Studio multi-config build produces. On a tree built only with VS (which is
# what this project's own instructions produce), every candidate missed and the
# search fell through to `dist/miko[.exe]`, the *self-hosted* compiler.
#
# That is worse than not finding anything, and T81 is the record of it:
#
#   tools/type-matrix.ps1 compares the C++ front end against the self-hosted front
#   end. With the C++ column silently supplied by the self-hosted compiler, the
#   question "do the two front ends agree" became "does this compiler agree with
#   itself". It reported 0/16 with `decision=True position=False` - every decision
#   matched, no position was emitted - and the attribution pointed at the code under
#   test rather than at the instrument.
#
# A missing compiler throws and someone fixes it. A *wrong* compiler returns a number
# that looks like a conclusion. That asymmetry is why the fix is not just "add the
# missing path" but "stop having six copies of the path list".
#
# Two things every caller now gets for free:
#   - the resolved compiler is printed, with what kind it claims to be
#   - asking for a specific kind and getting the other one is a refusal, not a
#     silent substitution

# The full list, in order of preference. C++ builds first: a C++ compiler is what
# most callers mean by "the compiler", and it is the one that carries the front end
# they are testing. The self-hosted artifact is last because it is the fallback that
# used to be reached by accident.
#
# build*/Release is the Visual Studio multi-config layout. build*/ (bare) is the
# single-config (Ninja) layout, where the binary sits beside CMakeCache.txt.
# build-vs-llvm/bin is what some generators produce. All are real; the old lists knew
# about three of the six.
function Get-MikoCompilerCandidates {
    <#
    .SYNOPSIS
    Every place a compiler may be, most-preferred first.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$ExeSuffix = '',
        [ValidateSet('cpp', 'self', 'any')][string]$Kind = 'any'
    )

    # Kind-specific ordering: the self-hosted compiler only ever lives at dist/, so
    # searching C++ build directories first for a 'self' request would spend a
    # subprocess on each just to reject them. Order the list the way the caller is
    # actually asking.
    if ($Kind -eq 'self') {
        return @( (Join-Path $RepoRoot "dist/miko$ExeSuffix") )
    }

    return @(
        (Join-Path $RepoRoot "build-vs-llvm/Release/miko$ExeSuffix"),
        (Join-Path $RepoRoot "build/Release/miko$ExeSuffix"),
        (Join-Path $RepoRoot "build-vs-llvm/bin/miko$ExeSuffix"),
        (Join-Path $RepoRoot "build-vs-llvm/miko$ExeSuffix"),
        (Join-Path $RepoRoot "build/miko$ExeSuffix"),
        (Join-Path $RepoRoot "dist/miko$ExeSuffix")
    )
}

# What kind of compiler is this? Asked, not guessed from the path: a path says where
# the file is, and the whole defect was that the file in the fallback location is not
# the kind the caller wanted.
#
# `miko --version` prints one of:
#   miko 0.5.0 (LLVM enabled)                      <- built from src/ (C++)
#   miko 0.5.0 (miko-implemented, LLVM IR backend) <- built from compiler/*.miko
# Matching on the parenthesised phrase rather than the path means a copy of either
# binary in an unexpected directory is still identified correctly.
function Get-MikoCompilerKind {
    param([Parameter(Mandatory)][string]$Compiler)

    $output = & $Compiler --version 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { return 'unknown' }
    if ($output -match '\(LLVM enabled\)') { return 'cpp' }
    if ($output -match '\(miko-implemented') { return 'self' }
    return 'unknown'
}

function Resolve-MikoCompiler {
    <#
    .SYNOPSIS
    Find a compiler, print which one, and refuse to substitute the wrong kind.
    .DESCRIPTION
    -Kind 'cpp'    the C++ front end (build*/…/miko, "LLVM enabled")
    -Kind 'self'   the self-hosted compiler (compiler/*.miko, "miko-implemented")
    -Kind 'any'    either; the caller does not care

    When -Explicit is given the candidate list is skipped, but the kind check still
    applies: an explicit path to the wrong kind is exactly the negative control this
    function exists to make possible.

    -MissingIsEnvGap switches a missing compiler from a throw to $null, for harnesses
    that report ENV_UNREADY (exit 78) rather than an exception. The kind refusal
    still throws in that mode: a *wrong* compiler is not an environment gap, it is a
    setup mistake that would otherwise be scored as a result.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [ValidateSet('cpp', 'self', 'any')][string]$Kind = 'any',
        [string]$Explicit = '',
        [string]$ExeSuffix = '',
        [string]$Caller = 'harness',
        # Requirements some callers cannot work without. Reported up front so the
        # failure names the capability instead of appearing later as a compile error.
        [string[]]$RequireFlags = @(),
        [switch]$MissingIsEnvGap
    )

    $resolved = ''
    $source = ''

    if ($Explicit) {
        if (-not (Test-Path -LiteralPath $Explicit -PathType Leaf)) {
            if ($MissingIsEnvGap) { return $null }
            throw "$Caller${([char]0x3A)} the compiler given on the command line does not exist: $Explicit"
        }
        $resolved = (Resolve-Path -LiteralPath $Explicit).Path
        $source = 'given on the command line'
    } else {
        # Kind-aware search. When the caller says which kind it needs, iterate the
        # candidates and take the first one that *is* that kind - a candidate can be
        # present and still be the wrong binary. When the caller does not care, the
        # first present candidate wins, which is the historical behaviour.
        #
        # Reversing this (first-present, then check kind) is what produced T81's
        # shape: the C++ column was searched for "any" and got whatever was there.
        foreach ($candidate in (Get-MikoCompilerCandidates -RepoRoot $RepoRoot -ExeSuffix $ExeSuffix -Kind $Kind)) {
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
            if (-not $resolved) {
                $resolved = (Resolve-Path -LiteralPath $candidate).Path
                $source = 'auto-detected'
            }
            if ($Kind -eq 'any') { break }
            if ((Get-MikoCompilerKind -Compiler $candidate) -eq $Kind) {
                $resolved = (Resolve-Path -LiteralPath $candidate).Path
                $source = "auto-detected (first candidate of kind '$Kind')"
                break
            }
        }
    }

    if (-not $resolved) {
        if ($MissingIsEnvGap) { return $null }
        $searched = (Get-MikoCompilerCandidates -RepoRoot $RepoRoot -ExeSuffix $ExeSuffix -Kind $Kind) -join ', '
        throw "$Caller${([char]0x3A)} no compiler found. Searched: $searched"
    }

    # NOT named $kind. PowerShell variable names are case-insensitive, so a local
    # called $kind would overwrite the $Kind parameter and the comparison below would
    # always agree with itself. Measured: the guard silently passed a self-hosted
    # compiler to a caller that asked for the C++ one, which is precisely the defect
    # this function exists to prevent - the guard had the same bug it was guarding.
    $actualKind = Get-MikoCompilerKind -Compiler $resolved

    # The refusal. This is the T81 guard: a caller that needs the C++ front end must
    # not quietly receive the self-hosted one, because the result of that substitution
    # is a number that looks like evidence.
    if ($Kind -ne 'any' -and $actualKind -ne 'unknown' -and $actualKind -ne $Kind) {
        $wanted = if ($Kind -eq 'cpp') { 'the C++ front end ("LLVM enabled")' } else { 'the self-hosted compiler ("miko-implemented")' }
        $got = if ($actualKind -eq 'cpp') { 'the C++ front end ("LLVM enabled")' } else { 'the self-hosted compiler ("miko-implemented")' }
        throw @"
$Caller${([char]0x3A)} REFUSING to run: this test needs $wanted but the compiler resolved to $got.

  resolved: $resolved
  source:   $source

  Running anyway would compare the self-hosted front end against itself and report
  agreement, which reads as a passing test. Build the kind this harness needs:
    cmake -S . -B build -G "Visual Studio 18 2026" -A x64 -DMIKO_ENABLE_LLVM=ON
    cmake --build build --config Release --target miko
  or pass the right one explicitly.
"@
    }

    if ($RequireFlags.Count -gt 0) {
        $help = & $resolved --help 2>&1 | Out-String
        foreach ($flag in $RequireFlags) {
            if ($help -notmatch [regex]::Escape($flag)) {
                throw "$Caller${([char]0x3A)} $resolved does not support $flag, which this harness needs"
            }
        }
    }

    Write-Host "$Caller`: compiler $resolved [$actualKind, $source]"

    return [pscustomobject]@{
        Path   = $resolved
        Kind   = $actualKind
        Source = $source
    }
}
