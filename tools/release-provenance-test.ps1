# release-provenance-test.ps1 - the shipped compiler must be able to say what it is.
#
# Why this is a separate test from tools/package-check-red-test.ps1
# ----------------------------------------------------------------
# package-check-red-test builds its subject with `cmake --install`, whose binary is the C++
# driver. That binary reports its commit from a compile-time -DMIKO_BUILD_COMMIT and opens no
# file at all, so it answers --version correctly with a root BUILDINFO, with miko.buildinfo, or
# with both removed. Measured 2026-12-14:
#
#     prefix with only BUILDINFO    -> miko 0.5.1 (LLVM disabled) ... commit: 070dfaf4e36a-dirty
#
# The shipped compiler is a DIFFERENT binary: release.yml builds the self-hosted one as
# stage1/miko and packages that. It finds its provenance by opening a file relative to the
# working directory (compiler/main_ll.miko's build_info_field, searching "miko.buildinfo",
# "dist/miko.buildinfo", "build/miko.buildinfo", "dist/BUILDINFO", "build/BUILDINFO" - and NOT a
# bare root "BUILDINFO").
#
# So `cmake --install` can never exercise the release package's provenance behaviour. A suite
# built on it would report the release path as covered while testing the other binary. That is
# the same defect T102 is about, one layer up: a check whose subject is not the thing it names.
#
# This test therefore assembles a package with the SELF-HOSTED compiler in it - the layout
# release.yml produces - and asserts the property a release archive must have.
#
#   pwsh -NoProfile -File tools/release-provenance-test.ps1 -RepoRoot .
#
# Exit codes: 0 both directions held, 1 one did not. No 78: see tools/ctest-run.ps1.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Compiler = '',
    [string]$PackageCheck = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/miko-package.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')

if ($Help) {
    Write-Host 'release-provenance-test.ps1 - a release-shaped package can report its own version.'
    Write-Host ''
    Write-Host 'Assembles a package containing the self-hosted compiler and requires that:'
    Write-Host '  - with miko.buildinfo present, package-check accepts it AND --version reports a version'
    Write-Host '  - with only a root BUILDINFO, package-check refuses it and says the binary cannot read it'
    Write-Host ''
    Write-Host 'Exit codes: 0 both held, 1 one did not.'
    exit 0
}

$exeSuffix = Get-MikoExeSuffix
if (-not $Compiler) { $Compiler = Join-Path $RepoRoot "dist/miko$exeSuffix" }
if (-not $PackageCheck) { $PackageCheck = Join-Path $PSScriptRoot 'package-check.ps1' }

foreach ($needed in @($Compiler, $PackageCheck)) {
    if (-not (Test-Path -LiteralPath $needed)) {
        Write-Host "release-provenance-test: EX_CONFIG: missing $needed"
        Write-Host '  the self-hosted compiler: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot .'
        exit 1
    }
}

# The compiler must be the SELF-HOSTED one. If it is the C++ driver, every assertion below is
# about the wrong binary - it ignores files entirely - and this test would be the very defect it
# exists to catch. Asking the binary rather than trusting the path is the same rule
# tools/lib/miko-compiler-find.ps1 was written for.
$versionProbe = & $Compiler --version 2>&1 | Out-String
if ($versionProbe -notmatch '\(miko-implemented') {
    Write-Host 'release-provenance-test: EX_CONFIG: this test needs the self-hosted compiler'
    Write-Host "  $Compiler reports: $(($versionProbe -split "`n")[0].Trim())"
    Write-Host '  it must contain "(miko-implemented". The C++ driver answers from a compile-time'
    Write-Host '  constant and never opens a provenance file, so testing it here would prove nothing.'
    Write-Host '  fix: build the self-hosted compiler (tools/rebuild-stage0.ps1) and pass it as -Compiler'
    exit 1
}

$location = Find-MikoPackageRoot -RepoRoot $RepoRoot -ExeSuffix $exeSuffix
if (-not $location.Ok) {
    Write-Host 'release-provenance-test: EX_CONFIG: no directory can hold the package'
    foreach ($candidate in $location.Candidates) {
        Write-Host ("  {0,-7} {1}  [{2}] {3}" -f $candidate.Verdict, $candidate.Path, $candidate.Source, $candidate.Detail)
    }
    exit 1
}
$scratch = Join-Path $location.Path ('miko-relprov-' + [guid]::NewGuid().ToString('N'))
$failures = New-Object System.Collections.Generic.List[string]

function Invoke-Check([string]$prefix) {
    $output = & pwsh -NoProfile -File $PackageCheck -Prefix $prefix 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

try {
    New-Item -ItemType Directory -Force -Path $scratch | Out-Null
    $version = ''
    $cmakeText = Get-Content -LiteralPath (Join-Path $RepoRoot 'CMakeLists.txt') -Raw
    if ($cmakeText -match 'set\(MIKO_VERSION "([^"]+)"\)') { $version = $Matches[1] }
    if (-not $version) {
        Write-Host 'release-provenance-test: EX_CONFIG: could not read MIKO_VERSION from CMakeLists.txt'
        exit 1
    }
    $commit = (& git -C $RepoRoot rev-parse --short=12 HEAD 2>$null)
    if (-not $commit) { $commit = 'unknown' }
    $commit = ([string]$commit).Trim()

    Write-Host ("release-provenance-test: package root {0}  [{1}]" -f $location.Path, $location.Source)
    Write-Host ("release-provenance-test: version {0} commit {1}" -f $version, $commit)

    # ---------------------------------------------------------------- direction 1: good
    #
    # The layout T102 makes release.yml produce: miko.buildinfo present, BUILDINFO also present
    # (same bytes) so both readers of a package are answered.
    $good = Join-Path $scratch 'good'
    $null = New-MikoReleasePackage -Destination $good -SourceRepo $RepoRoot -CompilerPath $Compiler `
        -ExeSuffix $exeSuffix -Quiet
    $provenance = "version: $version`ntarget: test`ncommit: $commit`n"
    [System.IO.File]::WriteAllText((Join-Path $good 'miko.buildinfo'), $provenance, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $good 'BUILDINFO'), $provenance, (New-Object System.Text.UTF8Encoding($false)))

    Push-Location $good
    try { $fromGood = (& $Compiler --version 2>&1 | Out-String) } finally { Pop-Location }
    if ($fromGood -notmatch [regex]::Escape($version)) {
        $failures.Add("with miko.buildinfo present, --version still does not report version $version : $(($fromGood -split "`n")[0].Trim())")
    }
    if ($commit -ne 'unknown' -and $fromGood -notmatch [regex]::Escape($commit)) {
        $failures.Add("with miko.buildinfo present, --version does not report commit $commit")
    }
    $result = Invoke-Check $good
    if ($result.ExitCode -ne 0) {
        $failures.Add("package-check refused the release-shaped package (exit $($result.ExitCode)): $(($result.Output -split "`n" | Where-Object { $_ -match 'FAILED' }) -join '; ')")
    }
    if ($failures.Count -eq 0) {
        Write-Host '  ok: a release-shaped package reports its version and commit, and package-check accepts it'
    }

    # ---------------------------------------------------------------- direction 2: the defect
    #
    # The shape every release archive had before T102: root BUILDINFO only, named the way
    # install() shipped it and the way package-check demanded it. The self-hosted compiler
    # cannot read that name, so it reports `unknown` - and package-check must SAY SO rather than
    # passing because some file called BUILDINFO exists.
    $bad = Join-Path $scratch 'buildinfo-only'
    Copy-Item -Recurse -Force $good $bad
    Remove-Item -LiteralPath (Join-Path $bad 'miko.buildinfo') -Force
    $result = Invoke-Check $bad
    if ($result.ExitCode -eq 0) {
        $failures.Add('package-check ACCEPTED a package whose only provenance file is a root BUILDINFO, which the self-hosted compiler cannot read - the release-path defect this test exists for')
    } elseif ($result.Output -notmatch 'unknown') {
        $failures.Add("package-check refused the BUILDINFO-only package, but the message does not mention 'unknown', so it did not notice the unreadable name: $(($result.Output -split "`n" | Where-Object { $_ -match 'FAILED' }) -join '; ')")
    } else {
        Write-Host '  ok: a BUILDINFO-only package is refused, and the message names the binary''s "unknown" answer'
    }

    # ---------------------------------------------------------------- direction 3: agreement
    #
    # Two provenance files written from one variable must agree. If they do not, one is stale or
    # came from a different build, and at least one reader of the package is being misled.
    $mismatch = Join-Path $scratch 'mismatch'
    Copy-Item -Recurse -Force $good $mismatch
    [System.IO.File]::WriteAllText((Join-Path $mismatch 'BUILDINFO'),
        ($provenance -replace '(?m)^version:.*$', 'version: 9.9.9'),
        (New-Object System.Text.UTF8Encoding($false)))
    $result = Invoke-Check $mismatch
    if ($result.ExitCode -eq 0) {
        $failures.Add('package-check accepted a package whose miko.buildinfo and BUILDINFO disagree about the version')
    } elseif ($result.Output -notmatch '9\.9\.9') {
        $failures.Add('package-check refused the mismatched package but did not name the disagreeing version')
    } else {
        Write-Host '  ok: disagreeing provenance files are refused, and the message names the version'
    }

} finally {
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "release-provenance-test: FAILED: $failure" }
    Write-Host "release-provenance-test: $($failures.Count) problem(s)"
    exit 1
}
Write-Host 'release-provenance-test: the shipped compiler can report what it is, and the check notices when it cannot'
exit 0
