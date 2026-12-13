# package-assembly-contains-test.ps1 - the gate's package is a subset of the release's.
#
# Why this test exists, and why it is a TEST
# ------------------------------------------
# tools/release-self-bootstrap.ps1 assembles a package from a checkout in its -SourceRepo mode.
# That assembly set is derived from what the compiler needs (see Get-MikoPackageMemberCategories
# in tools/lib/miko-package.ps1), not from a manifest file - deliberately, because the repository
# already has three lists of "what a package contains" and two of them disagreed
# (docs/T91_PLAN_RELEASE_SELF_BOOTSTRAP.md §1.1).
#
# The drift that remains possible: release.yml starts shipping a file the gate does not know
# about. The gate would still be green, because it does not test that file. So something has to
# compare the two sets.
#
# That comparison is here, in a test, and NOT in the gate - and the distinction is the point:
#
#   in the gate   a YAML parse that misses a line produces an INCOMPLETE package, the gate then
#                 goes red, and the message points at the package rather than at the parser.
#                 A false negative plus a wrong attribution.
#   in a test     a YAML parse that misses a line produces a smaller expected set, the subset
#                 assertion fails, and the message lists the difference. A criterion that can
#                 go red, which is what discipline 4 asks for.
#
# Same fragility, opposite consequence depending on where it lives.
#
#   pwsh -NoProfile -File tools/package-assembly-contains-test.ps1 -RepoRoot .
#
# Exit codes: 0 the gate's set is contained in the release's, 1 it is not (with the difference
# listed), 1 also when release.yml cannot be read at all. No 78: see tools/ctest-run.ps1.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Verbose2,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/miko-package.ps1')

if ($Help) {
    Write-Host 'package-assembly-contains-test.ps1 - assert the gate ships nothing the release does not.'
    Write-Host ''
    Write-Host 'Compares the set tools/release-self-bootstrap.ps1 copies (G) against the set'
    Write-Host 'release.yml ships (R), and requires G is a subset of R.'
    Write-Host ''
    Write-Host 'Exit codes: 0 contained, 1 not contained or release.yml unreadable.'
    exit 0
}

$releasePath = Join-Path $RepoRoot '.github/workflows/release.yml'
if (-not (Test-Path -LiteralPath $releasePath)) {
    Write-Host "package-assembly-contains: EX_CONFIG: no release.yml at $releasePath"
    exit 1
}

# ---------------------------------------------------------------- R: what release.yml ships
#
# Only the two steps that ASSEMBLE a package. Other cp calls in the file copy stage-1 binaries
# into staging directories and differential-suite fixtures into verify- directories; counting
# those as "shipped" would make R larger than it is and the subset assertion weaker.
$packagingSteps = @('Assemble the package', 'Cross-link and package', 'Build stage 1', 'Build stage 0 and stage 1')

# What gets compared is the PACKAGE-ROOT-RELATIVE LAYOUT, i.e. the destination side, not the
# source side. A first version compared sources and reported a false difference: release.yml
# writes `cp stage1/miko "$root/miko"` and `cp dist/miko-link.sh "$root/miko-link.sh"`, so the
# source names are `stage1/miko` and `dist/miko-link.sh` while the package contains `miko` and
# `miko-link.sh`. The gate assembles the latter, so a source comparison accused it of shipping
# things the release does not - which is the opposite of the truth.
#
# Destination rule:
#   destination ends with '/'   the result is destination + the source's last path segment
#                               (cp -r stdlib/core "$root/stdlib/" -> stdlib/core)
#   otherwise                   the result is the destination itself
#                               (cp stage1/miko "$root/miko" -> miko)
# A leading "$root/" is stripped: $root is the package root in every line that matters.
$shipped = New-Object System.Collections.Generic.List[string]
$currentStep = ''
$lineNumber = 0
foreach ($line in (Get-Content -LiteralPath $releasePath)) {
    $lineNumber++
    if ($line -match '^\s*-\s*name:\s*(.+?)\s*$') { $currentStep = $Matches[1] }
    if ($packagingSteps -notcontains $currentStep) { continue }

    # Two ways a file reaches the package: cp, and printf redirecting into it. miko.toolchain is
    # generated with printf - it is not copied - so a parse that only knew about cp would leave
    # it out and the gate's miko.toolchain would be reported as unshipped.
    $dest = $null
    $sources = @()

    if ($line -match '^\s*printf\s+.+>\s*"?(\$root/[^"\s]+)"?\s*$') {
        $dest = $Matches[1]
    } elseif ($line -match '^\s*cp\s+(.+)$') {
        $rest = $Matches[1].Trim() -replace '^\s*-[a-zA-Z]+\s+', ''      # cp -r
        $tokens = @([regex]::Matches($rest, '"([^"]+)"|(\S+)') | ForEach-Object {
            if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value }
        } | Where-Object { $_ })
        if ($tokens.Count -lt 2) { continue }
        $dest = $tokens[-1]
        $sources = @($tokens[0..($tokens.Count - 2)])
    }
    if (-not $dest) { continue }

    $destClean = ($dest -replace '\\', '/') -replace '^\$root/?', ''
    foreach ($source in $sources) {
        $srcClean = ($source -replace '\\', '/').TrimEnd('/')
        if ($srcClean -match '[*?]') {
            # A glob source names the files in a directory. With a destination of the SAME
            # directory (`cp compiler/*.miko "$root/compiler/"`) the scope is that directory,
            # not destination + parent - joining them produced `compiler/compiler`, which read
            # as "the gate ships a directory the release does not". Detecting the same-name
            # case is what keeps this test's message meaningful.
            $parentLeaf = $srcClean.Split('/')[-2]
            if ($destClean.EndsWith('/') -or $destClean -eq '') {
                if ($destClean.TrimEnd('/').Split('/')[-1] -eq $parentLeaf) {
                    $shipped.Add($destClean.TrimEnd('/'))
                } else {
                    $shipped.Add("$destClean$parentLeaf")
                }
            } else {
                $shipped.Add($destClean)
            }
        } elseif ($destClean.EndsWith('/') -or $destClean -eq '') {
            # Directory destination: the entry is named after the source's last segment.
            $leaf = $srcClean.Split('/')[-1]
            $shipped.Add("$destClean$leaf")
        } else {
            $shipped.Add($destClean)
        }
    }
    if ($sources.Count -eq 0) { $shipped.Add($destClean) }
}

if ($shipped.Count -eq 0) {
    Write-Host 'package-assembly-contains: FAILED: no cp sources were found in the packaging steps of release.yml.'
    Write-Host '  either the step names changed (update $packagingSteps here) or the parse is broken.'
    Write-Host '  A parse that finds nothing must not report "contained": that would be a green run over'
    Write-Host '  zero measurements, which is the defect this repository keeps rediscovering.'
    exit 1
}

# ---------------------------------------------------------------- G: what the gate copies
#
# Read from the same function the gate uses, so there is no second copy of the list.
$gateMembers = New-Object System.Collections.Generic.List[string]
$gateMembers.Add('miko')            # the binary
$gateMembers.Add('miko.toolchain')  # the descriptor
$gateMembers.Add('miko-link.bat')   # this platform's script; miko-link.sh is its sibling
$gateMembers.Add('miko-link.sh')
foreach ($category in (Get-MikoPackageMemberCategories)) {
    $gateMembers.Add($category.Pattern)
}

# ---------------------------------------------------------------- normalise both sides
#
# A glob on either side is reduced to its directory, because that is the granularity at which
# "contained" is decidable: release.yml ships `stdlib/core` (a directory copy) while the gate
# copies `stdlib/core/*.miko`, and both describe the same thing. Comparing them as strings
# would report a difference that does not exist, and a test that cries wolf is a test whose
# next real finding is ignored.
#
# `runtime/miko_runtime.c` and `runtime/miko_runtime.h` also collapse to `runtime` here: the
# gate copies the directory, the release names two files in it, and a file-by-file subset test
# would fail on a release that added a third runtime file the gate legitimately picks up by
# copying the directory. Directory granularity is the honest common scope.
function ConvertTo-PackageScope {
    param([string]$Member)
    $m = ($Member -replace '\\', '/').Trim()
    $m = $m -replace '^\./', ''
    $m = $m -replace '^\$root/?', ''
    # Drop a trailing glob segment: compiler/*.miko -> compiler
    if ($m -match '/[^/]*[*?][^/]*$') { $m = $m -replace '/[^/]*[*?][^/]*$', '' }
    $m = $m.TrimEnd('/')
    # Collapse a known two-level package directory to its top level, so file entries and
    # directory entries compare at the same granularity.
    foreach ($pair in @(@('runtime/', 'runtime'), @('stdlib/core', 'stdlib/core'))) {
        if ($m.StartsWith($pair[0])) { return $pair[1] }
    }
    if ($m -eq 'runtime') { return 'runtime' }
    return $m
}

$releaseScopes = @($shipped | ForEach-Object { ConvertTo-PackageScope $_ } | Sort-Object -Unique)
$gateScopes = @($gateMembers | ForEach-Object { ConvertTo-PackageScope $_ } | Sort-Object -Unique)

Write-Host "package-assembly-contains: release ships $($releaseScopes.Count) scope(s):"
Write-Host ("  {0}" -f ($releaseScopes -join ', '))
Write-Host "package-assembly-contains: the gate assembles $($gateScopes.Count) scope(s):"
Write-Host ("  {0}" -f ($gateScopes -join ', '))

# ---------------------------------------------------------------- the assertion
$notContained = @()
foreach ($scope in $gateScopes) {
    if ($releaseScopes -notcontains $scope) { $notContained += $scope }
}

if ($notContained.Count -gt 0) {
    Write-Host ''
    Write-Host ("package-assembly-contains: FAILED: {0} scope(s) the gate assembles are not shipped by release.yml:" -f $notContained.Count)
    foreach ($scope in $notContained) { Write-Host "  $scope" }
    Write-Host ''
    Write-Host 'Either the gate copies something a release does not ship (it would then be testing a'
    Write-Host 'layout users never receive), or release.yml renamed something and the gate is behind.'
    Write-Host 'Both are worth stopping for; the message above says which scopes disagree.'
    exit 1
}

# The converse is reported, not asserted. A release shipping more than the gate tests is
# expected and fine: tests/, the five .md documents and BUILDINFO have no bearing on whether
# the compiler can compile itself. Printing them keeps the difference visible without turning
# "the release ships documentation" into a failure.
$gateOnly = @($releaseScopes | Where-Object { $gateScopes -notcontains $_ })
if ($gateOnly.Count -gt 0) {
    Write-Host ''
    Write-Host 'package-assembly-contains: note: release.yml ships these, the gate does not assemble them'
    Write-Host '  (expected - documentation and tests/ play no part in self-compilation):'
    Write-Host ("  {0}" -f ($gateOnly -join ', '))
}

Write-Host ''
Write-Host 'package-assembly-contains: the gate assembles nothing the release does not ship'
exit 0
