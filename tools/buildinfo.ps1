# buildinfo.ps1 - does the binary agree with the BUILDINFO written beside it?
#
# The two are produced from one set of CMake variables, so they should never disagree.
# "Should never" is the reason to check: the version drifted between the two compilers
# once already, and a provenance block that quietly disagrees with the file next to it is
# worse than no provenance, because it is believed.
#
# This asserts the weaker but checkable direction: every `key: value` in BUILDINFO has
# its value present in `miko --version`. Not the formatting, not the order - just that
# the same facts are in both places.
#
#   pwsh -NoProfile -File tools/buildinfo.ps1 -RepoRoot . -Binary build-vs-llvm/Release/miko.exe
#
# Exit codes, same contract as the rest of the harnesses:
#   0  the binary and BUILDINFO agree
#   1  they disagree, or a field is missing
#   78 the inputs are not there (no binary, no BUILDINFO) - a configuration problem,
#      never a verdict about the compiler

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Binary = '',
    [string]$BuildInfoPath = '',
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

function Write-Help {
    Write-Host 'buildinfo.ps1 - check that miko --version agrees with BUILDINFO.'
    Write-Host ''
    Write-Host '  -Binary <path>         the compiler to ask (default: <RepoRoot>/build-vs-llvm/Release/miko.exe)'
    Write-Host '  -BuildInfoPath <path>  the BUILDINFO to compare against (default: beside the binary)'
    Write-Host ''
    Write-Host 'Exit codes: 0 agree, 1 disagree, 78 inputs missing (EX_CONFIG).'
}

if ($Help) { Write-Help; exit 0 }

if (-not $Binary) {
    $Binary = Join-Path $RepoRoot 'build-vs-llvm/Release/miko.exe'
}
if (-not (Test-Path $Binary)) {
    $alt = Join-Path $RepoRoot 'build-vs-llvm/miko'
    if (Test-Path $alt) { $Binary = $alt }
}
if (-not (Test-Path $Binary)) {
    Write-Host "buildinfo: EX_CONFIG: no compiler at $Binary"
    Write-Host 'buildinfo:   build one first: cmake --build build-vs-llvm --config Release --target miko'
    exit 78
}

if (-not $BuildInfoPath) {
    # Two names are in use and both are legitimate, which is why both are searched.
    #
    #   BUILDINFO       written by CMake at configure time, into the build directory
    #                   (the parent of Release/ on a multi-config generator). Names
    #                   the C++ driver's provenance.
    #
    #   miko.buildinfo  written by tools/rebuild-stage0.ps1 beside dist/miko.exe.
    #                   Names the self-hosted binary's provenance.
    #
    # Only BUILDINFO was searched before, so this assertion silently skipped the
    # self-hosted compiler - it reported EX_CONFIG, which reads as "not configured"
    # rather than "not checked". The version drift this test exists to catch
    # (CMakeLists bumped, one binary updated, the other not) went uncaught on exactly
    # the binary that used to carry a hardcoded version string.
    #
    # Order matters: the file beside the binary wins, then the build directory. A
    # dist/ checkout has miko.buildinfo and no BUILDINFO, and vice versa.
    $dir = Split-Path -Parent (Resolve-Path -LiteralPath $Binary)
    foreach ($candidate in @(
            (Join-Path $dir 'BUILDINFO'),
            (Join-Path $dir 'miko.buildinfo'),
            (Join-Path (Split-Path -Parent $dir) 'BUILDINFO'),
            (Join-Path (Split-Path -Parent $dir) 'miko.buildinfo'))) {
        if (Test-Path $candidate) { $BuildInfoPath = $candidate; break }
    }
}
if (-not $BuildInfoPath -or -not (Test-Path $BuildInfoPath)) {
    Write-Host 'buildinfo: EX_CONFIG: no BUILDINFO beside the binary'
    Write-Host 'buildinfo:   it is written by configure; re-run cmake against this build directory'
    exit 78
}

$fields = [ordered]@{}
foreach ($line in (Get-Content -LiteralPath $BuildInfoPath)) {
    if ($line -match '^\s*([a-z][a-z0-9-]*)\s*:\s*(.+?)\s*$') {
        $fields[$Matches[1]] = $Matches[2]
    }
}
if ($fields.Count -eq 0) {
    Write-Host "buildinfo: FAILED: $BuildInfoPath has no 'key: value' lines"
    exit 1
}

$versionLines = & $Binary --version 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Write-Host "buildinfo: FAILED: $Binary --version exited $LASTEXITCODE"
    exit 1
}

$failures = New-Object System.Collections.Generic.List[string]
# Fields a binary cannot report about itself, and why each is not a defect in either
# file:
#
#   sha256   the digest of the binary that is printing. A program cannot contain its
#            own hash - computing it requires the bytes, which requires having been
#            built already. It is recorded in the stamp so that a *reader* can verify
#            the file it is holding, which is a different question from what the file
#            says about itself.
#
#   built    a timestamp. Left out deliberately rather than by oversight: a binary
#            whose --version changes when it is rebuilt cannot be compared across
#            builds, and the reproducibility work in this repository depends on
#            comparing exactly that. The stamp carries it; --version does not.
#
# Everything else in the stamp has to appear in --version. That is the direction that
# catches drift: a version bumped in one file and not the other.
$notSelfReportable = @('sha256', 'built')
foreach ($key in $fields.Keys) {
    if ($notSelfReportable -contains $key) { continue }
    $value = $fields[$key]
    if (-not $versionLines.Contains($value)) {
        $failures.Add("BUILDINFO says $key = '$value', and --version does not mention it")
    }
}

# The version field is special only in that --version carries it on the first line as
# part of a sentence, so a bare "0.2.0" check is enough and is what the loop above does.
if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "buildinfo: FAILED: $f" }
    Write-Host "buildinfo: $($failures.Count) of $($fields.Count) fields missing from --version"
    exit 1
}

if ($Json) {
    [pscustomobject]@{
        binary  = (Resolve-Path -LiteralPath $Binary).Path
        buildinfo = (Resolve-Path -LiteralPath $BuildInfoPath).Path
        fields  = $fields
        ok      = $true
    } | ConvertTo-Json -Depth 4
} else {
    Write-Host "buildinfo: $($fields.Count) fields agree between BUILDINFO and --version"
    Write-Host "buildinfo:   binary    $((Resolve-Path -LiteralPath $Binary).Path)"
    Write-Host "buildinfo:   buildinfo $((Resolve-Path -LiteralPath $BuildInfoPath).Path)"
    foreach ($key in $fields.Keys) { Write-Host "buildinfo:   $key = $($fields[$key])" }
}
exit 0
