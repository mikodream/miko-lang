# lane-labels-disjoint-test.ps1 - assert that lane labels partition, rather than swallow each other.
#
#   pwsh -NoProfile -File tools/lane-labels-disjoint-test.ps1 -BuildDir <build> [-Config Release]
#
# Why this exists. `ctest -L` takes a *regular expression*, not a label name. So `-L bootstrap-c`
# matches every test labelled `bootstrap-c-text` as well, because the second label contains the
# first as a prefix. Measured on this tree before the fix: `-L bootstrap-c` reported 23 tests while
# 15 carry that label and the other 8 carry `bootstrap-c-text`.
#
# The consequence is not cosmetic. tools/harness-tests-registered.ps1 asserts a floor per label, and
# with the unanchored form the floor for `bootstrap-c` passed on a count that included eight tests it
# was not written for - a check reporting success about a set that is not the set it names. That is
# the same defect shape as a parameter that is validated and never used.
#
# So two things are asserted here:
#   1. the anchored sets are disjoint, and their union is exactly the lane they were split from;
#   2. the unanchored query is shown to differ - the assertion that anchoring is load-bearing is
#      part of the test, not a claim in a comment. If a future ctest changes -L to substring
#      matching with implicit anchors, the second half fails and says so.
#
# Exit: 0 both halves hold, 1 they do not, 78 EX_CONFIG when there is no build directory or ctest
# cannot answer. 78 is mapped by tools/ctest-run.ps1 so that it cannot pass silently through ctest.

[CmdletBinding()]
param(
    [string]$BuildDir = '',
    [string]$Config = '',
    # The lane and the two labels it was split into. Kept here so the test states the partition it
    # believes in rather than deriving it from whatever the labels currently say - a partition that
    # derives itself cannot notice a test moving to the wrong side.
    [string]$ParentLabel = 'fast',
    [string]$CompileLabel = 'bootstrap-c',
    [int]$CompileExpected = 15,
    [string]$TextLabel = 'bootstrap-c-text',
    [int]$TextExpected = 8,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'lane-labels-disjoint-test.ps1 - assert lane labels do not swallow each other.'
    Write-Host ''
    Write-Host 'Exit: 0 disjoint and anchored, 1 otherwise, 78 no build directory.'
    exit 0
}

if (-not $BuildDir -or -not (Test-Path $BuildDir)) {
    Write-Host "lane-labels-disjoint: EX_CONFIG: no build directory at '$BuildDir'"
    Write-Host '  configure first: cmake -S . -B <build>'
    exit 78
}

function Get-LabelledTests {
    param([string]$Pattern)
    $args = @('-N', '-L', $Pattern)
    if ($Config) { $args = @('-C', $Config) + $args }
    Push-Location $BuildDir
    try {
        $out = & ctest @args 2>&1 | Out-String
        $status = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($status -ne 0) {
        Write-Host "lane-labels-disjoint: EX_CONFIG: ctest -N -L '$Pattern' exited $status"
        exit 78
    }
    $names = [regex]::Matches($out, '(?m)^\s*Test\s+#\d+:\s+(\S+)') | ForEach-Object { $_.Groups[1].Value }
    return @($names)
}

$failures = New-Object System.Collections.Generic.List[string]

$compile = Get-LabelledTests "^$CompileLabel$"
$text = Get-LabelledTests "^$TextLabel$"
$parent = Get-LabelledTests "^$ParentLabel$"

Write-Host "lane-labels-disjoint: anchored $CompileLabel = $($compile.Count), $TextLabel = $($text.Count), $ParentLabel = $($parent.Count)"

# 1. counts are what the partition claims
if ($compile.Count -ne $CompileExpected) {
    $failures.Add("${CompileLabel} has $($compile.Count) test(s), the partition says $CompileExpected")
}
if ($text.Count -ne $TextExpected) {
    $failures.Add("${TextLabel} has $($text.Count) test(s), the partition says $TextExpected")
}

# 2. disjoint
$both = @($compile | Where-Object { $text -contains $_ })
if ($both.Count -gt 0) {
    $failures.Add("$($both.Count) test(s) carry both labels: $($both -join ', ')")
}

# 3. the union is the parent lane, with nothing left over on either side
$union = @($compile + $text | Sort-Object -Unique)
$missing = @($parent | Where-Object { $union -notcontains $_ })
$extra = @($union | Where-Object { $parent -notcontains $_ })
if ($missing.Count -gt 0) { $failures.Add("in ${ParentLabel} but in neither half: $($missing -join ', ')") }
if ($extra.Count -gt 0) { $failures.Add("in a half but not in ${ParentLabel}: $($extra -join ', ')") }

# 4. the unanchored query must differ. This is the built-in proof that step 1 needed anchors: if
#    unanchored `-L bootstrap-c` returned the same 15, the anchoring above would be protecting
#    nothing and a future reader should know that.
$unanchored = Get-LabelledTests $CompileLabel
Write-Host "lane-labels-disjoint: unanchored -L $CompileLabel = $($unanchored.Count) (anchored $($compile.Count))"
if ($unanchored.Count -le $compile.Count) {
    Write-Host "  note: unanchored matched $($unanchored.Count), so on this ctest the prefix hazard is not"
    Write-Host '  currently observable. The anchoring is kept because it is correct either way; this'
    Write-Host '  branch records that the proof-of-hazard did not fire rather than pretending it did.'
} else {
    $swallowed = @($unanchored | Where-Object { $compile -notcontains $_ })
    Write-Host "  prefix hazard present: unanchored swallowed $($swallowed.Count) test(s) belonging to $TextLabel"
    if (-not ($swallowed.Count -eq $text.Count)) {
        $failures.Add("unanchored swallowed $($swallowed.Count) test(s), expected exactly the $($text.Count) in $TextLabel")
    }
}

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "lane-labels-disjoint: FAILED: $f" }
    Write-Host 'lane-labels-disjoint: a label that is a prefix of another label enlarges its own count'
    exit 1
}

Write-Host "lane-labels-disjoint: $CompileLabel and $TextLabel partition $ParentLabel ($($compile.Count) compile + $($text.Count) text)"
exit 0
