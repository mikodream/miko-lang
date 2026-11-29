# doctor-link-line-test.ps1 - `miko doctor` must be able to name the compiler its link step uses.
#
# Why this criterion exists
# -------------------------
# `miko doctor` prints a `link:` line obtained by running the link script with `--print-cc`. That flag
# was added to dist/miko-link.bat and .sh, and the caller in src/main.cpp was committed while the
# implementation stayed uncommitted for three days. HEAD was therefore a half-feature: doctor asked
# for a flag the script did not know, the script fell through to its normal path, complained about
# usage, and doctor printed
#
#     link:     dist\miko-link.bat -> no compiler found
#
# while a C compiler was present and working. Nothing went red, because nothing asserted this line -
# doctor's own exit status stayed 0 in the working tree (both halves present) and the parse test that
# does exist asserts the `linker:` line, which `--print-cc` does not go through.
#
# Two states, deliberately not merged
# -----------------------------------
# "no compiler found" has two completely different causes, and collapsing them into one red would
# make the failure unreportable:
#
#   ENV_UNREADY             this machine has no C compiler. Not a defect - an environment fact, and
#                           it must stay distinguishable so a gate on a bare image reports the truth
#                           about the image rather than a defect in the project. Exit 78.
#   LINK_PROBE_UNSUPPORTED  a compiler is present, but the link script does not answer --print-cc.
#                           That is the half-feature, and it is a defect in this repository. Exit 1.
#
# The discriminator is whether a compiler exists independently of the script, so it is asked of the
# environment rather than inferred from doctor's own output - asking the broken thing to describe its
# own brokenness is how the two got confused in the first place.
#
#   pwsh -NoProfile -File tools/doctor-link-line-test.ps1 -Doctor <path to miko>
#
# Exit codes: 0 doctor names a compiler, 1 LINK_PROBE_UNSUPPORTED or malformed output, 78 ENV_UNREADY.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Doctor,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'doctor-link-line-test.ps1 - assert miko doctor''s link: line names a compiler.'
    Write-Host ''
    Write-Host 'Exit codes: 0 named, 1 LINK_PROBE_UNSUPPORTED, 78 ENV_UNREADY (no C compiler here).'
    exit 0
}

$root = (Resolve-Path -LiteralPath $RepoRoot).Path
if (-not (Test-Path -LiteralPath $Doctor)) {
    Write-Host "doctor-link-line-test: EX_CONFIG: no miko binary at $Doctor"
    exit 78
}

# Independent of the link script: if this is absent the machine simply has no compiler, and the link
# script's inability to name one is correct behaviour rather than a defect.
$clangOnPath = Get-Command clang -ErrorAction SilentlyContinue
$compilerExists = [bool]$clangOnPath

Push-Location $root
try {
    $output = & $Doctor doctor 2>&1 | Out-String
    $status = $LASTEXITCODE
} finally {
    Pop-Location
}

$linkLine = @($output -split "`n" | Where-Object { $_ -match '^\s+link:\s' } | Select-Object -First 1)
if ($linkLine.Count -eq 0) {
    Write-Host 'doctor-link-line-test: FAILED: miko doctor printed no link: line at all'
    Write-Host $output
    exit 1
}

$linkText = $linkLine[0].Trim()
$saysNothing = $linkText -match 'no compiler found'

if (-not $saysNothing) {
    # Something was named. Require it to look like a path rather than like an error message that
    # happens not to contain the expected words - a check that only greps for one phrase reports
    # green when the phrase changes.
    if ($linkText -match '->\s*\S') {
        Write-Host "  ok: $linkText"
        Write-Host ''
        Write-Host 'doctor-link-line-test: miko doctor names the compiler its link step will use'
        exit 0
    }
    Write-Host "doctor-link-line-test: FAILED: the link: line names nothing recognisable: $linkText"
    exit 1
}

# It said "no compiler found". Which of the two is it?
if (-not $compilerExists) {
    Write-Host "  ENV_UNREADY: no C compiler on PATH, so the link script correctly says it found none"
    Write-Host "  link: $linkText"
    Write-Host "  fix:  install a C toolchain (or enter the VS developer environment), then rerun"
    exit 78
}

Write-Host 'doctor-link-line-test: FAILED: LINK_PROBE_UNSUPPORTED'
Write-Host "  link: $linkText"
Write-Host "  a C compiler IS present at $($clangOnPath.Source), so the link script should have named it."
Write-Host "  The script does not answer --print-cc, which src/main.cpp:1330 already invokes. That is a"
Write-Host '  half-feature: the caller shipped and the implementation did not.'
Write-Host "  fix:  check dist/miko-link.bat and dist/miko-link.sh contain the --print-cc branch"
exit 1
