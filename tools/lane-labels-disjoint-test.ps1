# lane-labels-disjoint-test.ps1 - assert that no registered lane label is a prefix of another.
#
#   pwsh -NoProfile -File tools/lane-labels-disjoint-test.ps1 -BuildDir build-vs-llvm -Config Release
#
# `ctest -L` matches labels as a regular expression, so `-L bootstrap-c` also selects every test
# labelled `bootstrap-c-text`. Measured 2026-11-30: the unanchored form reported 23 where the anchored
# form reported 15.
#
# This test used to assert a specific two-label partition (bootstrap-c into bootstrap-c + 
# bootstrap-c-text). That partition no longer exists: the five text-shape assertions were deleted as
# tautological and the second label went with them (docs/ENVIRONMENT.md section 16). A test built
# around a partition that has been retired cannot be "updated" without inventing a new one to believe
# in, and inventing one would make the test describe a plan rather than the tree.
#
# So it now asserts the property the old test was a special case of: among all labels actually
# registered, none is a prefix of another. That keeps the hazard checked without depending on any
# particular label continuing to exist - and a lane split in the future is caught the moment the two
# names collide, which is exactly when the mistake is cheap to fix.
#
# Exit: 0 no prefix collisions, 1 a collision, 78 EX_CONFIG.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$BuildDir = '',
    [string]$Config = 'Release',
    [string]$Lane = 'bootstrap-c',
    [int]$LaneExpected = 18,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
if ($Help) { Write-Host 'lane-labels-disjoint-test.ps1 - no lane label may be a prefix of another.'; exit 0 }
if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }
if (-not $BuildDir) { $BuildDir = Join-Path $RepoRoot 'build-vs-llvm' }
$BuildDir = (Resolve-Path $BuildDir -ErrorAction SilentlyContinue)
if (-not $BuildDir -or -not (Test-Path (Join-Path $BuildDir 'CTestTestfile.cmake'))) {
    Write-Host "lane-labels-disjoint: EX_CONFIG: no configured build tree at '$BuildDir'"
    exit 78
}

Push-Location $BuildDir
try {
    $json = & ctest -C $Config --show-only=json-v1 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host "lane-labels-disjoint: EX_CONFIG: ctest --show-only=json-v1 failed"
        Write-Host $json
        exit 78
    }
} finally { Pop-Location }

$data = $json | ConvertFrom-Json
# label -> test names
$byLabel = @{}
foreach ($t in $data.tests) {
    foreach ($prop in @($t.properties)) {
        if (-not $prop -or $prop.name -ne 'LABELS') { continue }
        foreach ($lab in @($prop.value)) {
            if (-not $byLabel.ContainsKey($lab)) { $byLabel[$lab] = New-Object System.Collections.Generic.List[string] }
            if (-not $byLabel[$lab].Contains($t.name)) { $byLabel[$lab].Add($t.name) }
        }
    }
}

$labels = @($byLabel.Keys | Sort-Object)
Write-Host ("lane-labels-disjoint: {0} label(s) registered: {1}" -f $labels.Count, ($labels -join ', '))
if ($labels.Count -eq 0) {
    Write-Host 'lane-labels-disjoint: EX_CONFIG: no labels at all, so this test would assert nothing'
    exit 78
}

$failures = New-Object System.Collections.Generic.List[string]

# 1. the property: no label is a prefix of another
$collisions = 0
for ($i = 0; $i -lt $labels.Count; $i++) {
    for ($j = 0; $j -lt $labels.Count; $j++) {
        if ($i -eq $j) { continue }
        $a = $labels[$i]; $b = $labels[$j]
        if ($b.StartsWith($a)) {
            $collisions++
            $swallowed = @($byLabel[$b])
            $failures.Add("label '$a' is a prefix of '$b': -L $a also selects $($swallowed.Count) test(s) labelled '$b' ($($swallowed -join ', '))")
        }
    }
}
Write-Host ("  prefix collisions: {0}" -f $collisions)

# 2. and the lane itself still has the anchored count this build was expected to have.
#    A count asserted without anchoring would follow the same swallowing bug it is meant to catch.
Push-Location $BuildDir
try {
    $anchored = & ctest -C $Config -N -L "^$Lane$" 2>&1 | Out-String
    $n = ([regex]::Matches($anchored, '(?m)^\s*Test\s+#\d+:')).Count
} finally { Pop-Location }
Write-Host ("  anchored ^$Lane`$ = {0} (expected {1})" -f $n, $LaneExpected)
if ($n -ne $LaneExpected) {
    $failures.Add("anchored ^$Lane`$ selects $n test(s), expected $LaneExpected")
}

# 3. a lane whose anchored count is zero makes every assertion above vacuous
if ($n -eq 0) { $failures.Add("^$Lane`$ selects nothing, so the anchored form proves nothing") }

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "lane-labels-disjoint: FAILED: $f" }
    exit 1
}
Write-Host 'lane-labels-disjoint: no label is a prefix of another, and the lane count is anchored'
exit 0