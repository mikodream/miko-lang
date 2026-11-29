# env-doctor.ps1 - can this machine run the miko harnesses, and if not, why?
#
# Prints one line per prerequisite, then a positive control that runs the same
# process lineage the harnesses use (pwsh -> compiler -> system() -> cmd -> link
# script -> clang). The control is the point: on this machine clang called directly
# from a shell links a program fine while the same clang called through the
# compiler's system() fails on its temporary file, so "clang --version works" is not
# evidence that the harness can run.
#
#   pwsh -NoProfile -File tools/env-doctor.ps1
#   pwsh -NoProfile -File tools/env-doctor.ps1 -Json
#   pwsh -NoProfile -File tools/env-doctor.ps1 -EnvMode off    # prove the failure path
#
# Exit codes: 0 ready, 78 unready (EX_CONFIG). Never 1: this script answers a
# question about the machine, not about the language.
#
# This is the precursor to `miko doctor` (T8). It deliberately does not read
# miko.toolchain's own idea of the toolchain beyond reporting which clang that
# script would pick: validating that choice is T8, and pretending to validate it
# here would hide the risk rather than record it.

[CmdletBinding()]
param(
    [string]$RepoRoot = "",
    [ValidateSet('auto', 'require', 'off')][string]$EnvMode = 'auto',
    [string]$Vcvars = "",
    [string]$SelfCompiler = "",
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/miko-outcome.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')

if ($Help) {
    Write-Host 'env-doctor.ps1 - report whether the miko harnesses can run here.'
    Write-Host ''
    Write-Host '  -EnvMode auto      bootstrap what can be bootstrapped, then prove it (default)'
    Write-Host '  -EnvMode require   diagnose only, never bootstrap (CI uses this)'
    Write-Host '  -EnvMode off       strip INCLUDE/LIB/TMP so "no environment" is reproducible'
    Write-Host '  -Vcvars <path>     vcvars64.bat to use instead of auto-discovery'
    Write-Host '  -Json              machine-readable output'
    Write-MikoExitContract
    exit 0
}

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path $RepoRoot).Path

if (-not $SelfCompiler) {
    $exeSuffix = Get-MikoExeSuffix
    $SelfCompiler = Resolve-MikoExecutable -Candidates @(
        (Join-Path $RepoRoot "dist/miko$exeSuffix"),
        (Join-Path $RepoRoot "build/miko$exeSuffix")
    )
}

$envState = Get-MikoEnv -RepoRoot $RepoRoot -Mode $EnvMode -Vcvars $Vcvars -SelfCompiler $SelfCompiler

if ($Json) {
    $payload = [pscustomobject]@{
        mode          = $envState.Mode
        envMode       = $envState.EnvMode
        problems      = @($envState.Problems | ForEach-Object {
                [pscustomobject]@{ code = $_.Code; message = $_.Message; fix = $_.Fix }
            })
        vcvars        = $envState.VcvarsPath
        tmp           = $envState.TmpDir
        selfCompiler  = $SelfCompiler
        linkScript    = $envState.LinkScriptClang.LinkScript
        linkScriptClang = $envState.LinkScriptClang.Clang
        linkScriptClangVersion = $envState.LinkScriptClang.ClangVersion
        linkScriptClangVersionChecked = $envState.LinkScriptClang.VersionChecked
        controlRan    = $envState.LineageControl.Ran
        controlOk     = $envState.LineageControl.Ok
        controlDetail = $envState.LineageControl.Detail
        evidence      = @($envState.Evidence)
    }
    $payload | ConvertTo-Json -Depth 4
} else {
    Write-Host 'miko environment doctor'
    Write-Host ("  repo root:        " + $RepoRoot)
    Write-Host ("  self compiler:    " + $(if ($SelfCompiler) { $SelfCompiler } else { '<not found>' }))
    Write-Host ("  vcvars64:         " + $(if ($envState.VcvarsPath) { $envState.VcvarsPath } elseif ($EnvMode -ne 'off') { '<not entered>' } else { '<stripped>' }))
    Write-Host ("  TMP for children: " + $(if ($envState.TmpDir) { $envState.TmpDir } else { '<stripped>' }))
    $linkClang = $envState.LinkScriptClang
    Write-Host ("  link script:      " + $(if ($linkClang.ToolchainFile) { "$($linkClang.ToolchainFile) -> $($linkClang.LinkScript)" } else { '<no miko.toolchain; compiler falls back to a bare clang>' }))
    Write-Host ("  clang it picks:   " + $(if ($linkClang.Clang) { "$($linkClang.Clang) via $($linkClang.ClangVia)" } else { '<none>' }))
    Write-Host ("  clang version:    " + $(if ($linkClang.ClangVersion) { $linkClang.ClangVersion } else { '<unknown>' }) + "  [version NOT checked - see T8]")
    Write-Host ("  positive control: " + $(if ($envState.LineageControl.Ok) { 'ok' } elseif ($envState.LineageControl.Ran) { "failed (exit $($envState.LineageControl.ExitCode))" } else { 'not run' }))
    Write-Host ''
    Write-MikoEnvReport -Env $envState
    Write-Host ''
    if ($envState.Mode -eq 'Ready') {
        Write-Host 'env-doctor: READY - the harnesses can run here'
    } else {
        Write-Host ("env-doctor: ENV_UNREADY - {0} prerequisite(s) missing" -f $envState.Problems.Count)
    }
}

if ($envState.Mode -eq 'Ready') { exit 0 }
exit $script:MikoExitEnvUnready
