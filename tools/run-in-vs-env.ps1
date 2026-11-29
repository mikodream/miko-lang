# run-in-vs-env.ps1 - run a harness with a C toolchain that can actually find its headers.
#
# This is a thin runner, not an environment implementation. Discovery and preparation live in
# tools/lib/miko-env.ps1 (Find-Vcvars64, Read-VcvarsEnvironment, Initialize-MikoTempDir,
# Get-MikoEnv) and this file only asks it for the environment and then runs the target under it.
#
# Two environment preparations = two environments = incomparable readings. That is the root of
# every measurement disagreement this round, so there is exactly one implementation and everything
# else calls it. An earlier version of this file reimplemented vcvars discovery next to the shared
# one; it was deleted rather than reconciled, because a second copy that agrees today drifts
# tomorrow.
#
# Why a tracked wrapper at all
# ----------------------------
# The setup used to exist only as out/run-in-vs-env.cmd - untracked, and matched by .gitignore's
# out/ rule. An environment preparation that lives on one disk makes every reading taken under it
# irreproducible.
#
# What Get-MikoEnv fixes, measured in a bare shell on this host:
#
#   clang -c probe.c                    -> exit 1, "fatal error: 'stdio.h' file not found"
#   this wrapper, same command          -> exit 0, object written
#
#   vcvars64   puts the Windows SDK's INCLUDE/LIB on the environment; dist/miko-link.bat documents
#              that LLVM's official installer relies on it while llvm-mingw carries its own headers.
#   TMP/TEMP   give the clang that miko.exe spawns a temp directory it can create files in.
#
# POSIX degenerates rather than being special-cased: the C library headers are already in the
# compiler's search path there, so Get-MikoEnv has nothing to prepare and this wrapper just runs the
# target. Said as a degeneration, because "unsupported" invites a skip and is false.
#
# Failing loudly
# --------------
# If the environment is Unready this exits 78 and prints the problems with their fixes. It never
# runs the target without the environment: that turns "the wrapper did not take effect" into "the
# measurement proceeded under the wrong environment", which looks like a measurement.
#
#   pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/bench.ps1 ``
#        -RepoRoot . -Compiler build/Release/miko.exe -SkipRatio -SkipTiming
#
# Exit codes: the target's own; 78 when the environment is not ready.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Target,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # auto    bootstrap what can be bootstrapped, then prove it with a positive control
    # require diagnose only - CI uses this so a failure is a property of the image
    # off     strip the SDK variables, reproducing "no environment" on a machine that has one
    [ValidateSet('auto', 'require', 'off')][string]$Mode = 'auto',
    [string]$Vcvars = '',
    [switch]$Help,
    # Everything else goes to the target unchanged: this wrapper has no opinion about the target's
    # parameters, and hand-building a command string silently drops values that contain spaces.
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'run-in-vs-env.ps1 - prepare the C toolchain environment via miko-env.ps1, then run a harness.'
    Write-Host ''
    Write-Host '  -Target <script>   the PowerShell script to run'
    Write-Host '  -RepoRoot <path>   repository root (default: parent of this script)'
    Write-Host '  -Mode <mode>       auto (default) | require | off - passed to Get-MikoEnv'
    Write-Host '  -Vcvars <path>     override the detected vcvars64.bat'
    Write-Host ''
    Write-Host 'Windows: enters vcvars64 and redirects TMP/TEMP into the checkout.'
    Write-Host 'POSIX:   degenerates to running the target - the headers are already in the search path.'
    Write-Host 'Exit codes: the target''s own; 78 when the environment is not ready.'
    exit 0
}

if (-not (Test-Path -LiteralPath $Target)) {
    Write-Host "run-in-vs-env: EX_CONFIG: no such target script: $Target"
    exit 1
}
$targetPath = (Resolve-Path -LiteralPath $Target).Path
$rootPath = (Resolve-Path -LiteralPath $RepoRoot).Path

$envLib = Join-Path $PSScriptRoot 'lib/miko-env.ps1'
if (-not (Test-Path -LiteralPath $envLib)) {
    Write-Host "run-in-vs-env: EX_CONFIG: the shared environment helper is missing: $envLib"
    Write-Host '  this is a checkout problem, not an environment fact'
    exit 1
}
. $envLib

$envState = Get-MikoEnv -RepoRoot $rootPath -Mode $Mode -Vcvars $Vcvars -SkipControl

if ($envState.Mode -ne 'Ready') {
    Write-Host 'run-in-vs-env: ENV_UNREADY: the C toolchain environment could not be prepared.'
    Write-Host '  The native build needs clang to find its headers (stdio.h) and a writable temp'
    Write-Host '  directory. This is an environment fact, not a problem with the harness.'
    if (Get-Command Write-MikoEnvReport -ErrorAction SilentlyContinue) {
        Write-MikoEnvReport -Env $envState -Prefix '  '
    }
    foreach ($problem in $envState.Problems) {
        if ($problem.Detail) { Write-Host ("  problem        {0}" -f $problem.Detail) }
        if ($problem.Fix) { Write-Host ("  fix            {0}" -f $problem.Fix) }
    }
    exit 78
}

$targetArgs = @('-NoProfile', '-File', $targetPath) + $Rest

# The environment is applied to this process so the child inherits it. Applying it here rather than
# building a `cmd /c` command string keeps argument boundaries intact: an argument with a space in
# it stays one argument.
$touched = @{}
foreach ($key in $envState.Env.Keys) {
    $touched[$key] = [System.Environment]::GetEnvironmentVariable($key)
    [System.Environment]::SetEnvironmentVariable($key, [string]$envState.Env[$key])
}
foreach ($key in $envState.EnvUnset) {
    $touched[$key] = [System.Environment]::GetEnvironmentVariable($key)
    [System.Environment]::SetEnvironmentVariable($key, $null)
}

try {
    & pwsh @targetArgs
    $status = $LASTEXITCODE
} finally {
    # Restore, so that a caller running several targets in one process does not see one target's
    # environment bleed into the next.
    foreach ($key in $touched.Keys) {
        [System.Environment]::SetEnvironmentVariable($key, $touched[$key])
    }
}
exit $status
