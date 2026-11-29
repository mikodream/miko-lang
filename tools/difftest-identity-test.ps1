# difftest-identity-test.ps1 - keep the identity line honest, including when it cannot be computed.
#
#   pwsh -NoProfile -File tools/difftest-identity-test.ps1
#
# The identity line says which artifact a difftest run measured. It exists because a verdict is only
# valid for the binary that produced it, and that binary can be many commits behind HEAD while
# BUILDINFO and --version agree with each other perfectly - both are captured at configure time from
# the same CMake variable, so they are equal whether or not both are stale.
#
# The assertions, in the order that matters:
#
#   1  the summary line is present and unchanged in shape. External callers parse its byte shape; a
#      differently shaped line in its place would turn "parsed successfully" into "parsed half a
#      sentence", silently.
#   2  the identity line is present, and appears AFTER the summary.
#   3  with HEAD moved, the state reads STALE-BUILD and the number of commits behind is reported.
#      "different" and "behind by 8" are different situations and only one of them is actionable.
#   4  INJECTED FAILURE: with an identity input that cannot be read, the run still exits 0, the
#      summary line is still printed, and the identity line says unknown.
#
# Case 4 is the main assertion, not an extra. The failure it guards against has no natural trigger -
# the normal path always computes - so without injecting a failure the try/catch can never be
# observed, and "the diagnostic cannot take the result down with it" stays a claim read off the source
# rather than a property that was measured.
#
# The first version of the identity feature failed exactly this way: a null path variable threw under
# $ErrorActionPreference='Stop' and difftest printed no summary at all. The result did not say "I do
# not know what I measured" - it ceased to exist.
#
# Exit: 0 all assertions hold, 1 one does not, 78 EX_CONFIG.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
if ($Help) { Write-Host 'difftest-identity-test.ps1 - require the identity line, and require it to survive its own failure.'; exit 0 }
if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }

$difftest = Join-Path $RepoRoot 'tools/difftest.ps1'
if (-not (Test-Path $difftest)) {
    Write-Host "difftest-identity: EX_CONFIG: no $difftest"
    exit 78
}

$case = '01_hello'
$failures = New-Object System.Collections.Generic.List[string]
$rows = New-Object System.Collections.Generic.List[object]

function Add-Row {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    $rows.Add([pscustomobject]@{ Case = $Name; Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); Detail = $Detail })
    if (-not $Ok) { $failures.Add("${Name}: $Detail") }
}

function Invoke-DifftestCase {
    param([hashtable]$Env = @{})
    $saved = @{}
    foreach ($k in $Env.Keys) {
        $saved[$k] = [Environment]::GetEnvironmentVariable($k)
        [Environment]::SetEnvironmentVariable($k, $Env[$k])
    }
    try {
        $out = & pwsh -NoProfile -File $difftest -RepoRoot $RepoRoot -Filter "*$case*" 2>&1 | Out-String
        return @{ Exit = $LASTEXITCODE; Output = $out }
    } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
    }
}

# The summary line's shape, matched exactly as an external parser would. The stale-ledger field is part
# of it now: a stale entry is an out-of-date ledger, not a defective program, and folding the two into
# one counter teaches people that some fails are not about the code, after which the counter is noise.
$summaryPattern = 'difftest: \d+ pass, \d+ known, \d+ fail, \d+ stale-ledger, \d+ env-unready  \(\d+ cases\)'

# --- 1-2: normal run
$normal = Invoke-DifftestCase
$hasSummary = [regex]::IsMatch($normal.Output, $summaryPattern)
Add-Row -Name '1 summary line present, shape unchanged' -Ok $hasSummary -Detail $(if ($hasSummary) { 'matched the exact published shape' } else { 'summary line missing or reshaped' })

$summaryIdx = [regex]::Match($normal.Output, $summaryPattern).Index
$identityIdx = $normal.Output.IndexOf('difftest: identity:')
$identityAfter = $identityIdx -ge 0 -and $identityIdx -gt $summaryIdx
Add-Row -Name '2 identity printed after the summary' -Ok $identityAfter -Detail $(if ($identityAfter) { 'identity at offset ' + $identityIdx + ', summary at ' + $summaryIdx } else { "identity missing or printed before the summary (identity=$identityIdx summary=$summaryIdx)" })

# --- 3: HEAD moved, state must say STALE-BUILD and say by how much
# The assertion is "the state is no longer current, and a distance is reported", not "the state reads
# STALE-BUILD". Hard-coding STALE-BUILD made this test fail for a correct reason: re-running configure
# rewrites BUILDINFO to the current HEAD while the binary stays old, so the line said INCONSISTENT -
# which outranks STALE-BUILD - and the test called that a failure. A test that insists on one of two
# correct answers reports the other one as a defect.
$stale = Invoke-DifftestCase -Env @{ MIKO_DIFFTEST_HEAD_OVERRIDE = 'deadbee12345' }
$saidNotCurrent = $stale.Output -match '(STALE-BUILD|INCONSISTENT)'
$saidCount = $stale.Output -match 'behind HEAD by \d+ commit'
Add-Row -Name '3 not-current announced with a count' -Ok ($saidNotCurrent -and $saidCount) -Detail ("not-current={0} count={1}" -f $saidNotCurrent, $saidCount)

# --- 4: INJECTED FAILURE. Point the identity computation at a binary that does not exist. The run
#        must still finish, still print its summary, and say unknown rather than throwing.
$broken = Invoke-DifftestCase -Env @{
    MIKO_DIFFTEST_HEAD_OVERRIDE = 'deadbee12345'
    MIKO_DIFFTEST_IDENTITY_EXE  = (Join-Path $RepoRoot 'out/does-not-exist/miko.exe')
}
$brokenSummary = [regex]::IsMatch($broken.Output, $summaryPattern)
$brokenExit = $broken.Exit -eq 0
Add-Row -Name '4a injected failure keeps the summary' -Ok ($brokenSummary -and $brokenExit) -Detail ("exit={0} summary={1}" -f $broken.Exit, $brokenSummary)

$brokenIdentity = [regex]::Match($broken.Output, 'difftest: identity: (.*)')
$saidUnknown = $brokenIdentity.Success -and ($brokenIdentity.Groups[1].Value -match 'unknown')
Add-Row -Name '4b injected failure says unknown' -Ok $saidUnknown -Detail $(if ($saidUnknown) { 'identity: ' + $brokenIdentity.Groups[1].Value } else { 'no identity line, or it did not say unknown' })

# 4c: and it must not volunteer a number about a commit it could not read. "behind HEAD by 2" beside
# "commit: unknown" is two answers to one question, and the confident-looking one wins.
$saidBehindAnyway = $brokenIdentity.Success -and ($brokenIdentity.Groups[1].Value -match 'behind HEAD')
Add-Row -Name '4c unknown does not claim a distance' -Ok (-not $saidBehindAnyway) -Detail $(if ($saidBehindAnyway) { 'reported a commit distance while the commit was unknown' } else { 'no distance claimed' })

# --- 3b: staleness must be split, not merely counted, and split per subject.
#
# A binary behind only by test registration still describes the product; one behind by sources does
# not. And "artifact-relevant" without a subject is an incomplete claim: difftest measures the driver
# (src/ include/), the generated program (runtime/), the bootstrap path (compiler/*.miko) and the
# expectations (tests/). A runtime/ change leaves the driver's identity untouched while making every
# runtime-dependent reading stale, so one number would be narrower than the sentence it appears in.
$saidDriverScope = $stale.Output -match 'artifact-relevant: driver \d+ file'
$saidReadingScope = $stale.Output -match 'artifact-relevant: driver \d+ file\(s\).*readings \d+ file'
Add-Row -Name '3b artifact-relevant split by subject' -Ok ($saidDriverScope -and $saidReadingScope) -Detail $(if ($saidReadingScope) { ([regex]::Match($stale.Output, 'artifact-relevant:.*$')).Value } else { 'line does not report both the driver and the readings scope' })

# --- 3c: the classifier itself, on synthetic diffs.
#
# Asserted on constructed input rather than on whatever the last few commits happened to contain, so
# the result does not change meaning when someone else commits. A line-based keyword scan cannot do
# this: add_test( opens a block whose continuation lines carry no keyword, and a lenient default would
# classify them as build logic.
. (Join-Path $RepoRoot 'tools/lib/miko-identity.ps1')
$buildDiff = "+target_compile_definitions(miko PRIVATE`n+    MIKO_BUILD_COMMIT=`"x`"`n+)`n"
$regDiff = "+add_test(NAME miko_x`n+    COMMAND pwsh -NoProfile -File a.ps1`n+)`n+set_tests_properties(miko_x PROPERTIES`n+    LABELS `"harness-selftest`"`n+)`n"
$buildCount = Get-MikoCmakeBuildLogicChanges -DiffText $buildDiff
$regCount = Get-MikoCmakeBuildLogicChanges -DiffText $regDiff
Add-Row -Name '3c classifier separates build from registration' -Ok ($buildCount -gt 0 -and $regCount -eq 0) -Detail ("build={0} registration={1}" -f $buildCount, $regCount)

$rows | Format-Table -AutoSize | Out-String -Width 170 | Write-Host

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "difftest-identity: FAILED: $f" }
    exit 1
}
Write-Host 'difftest-identity: the line is present, after the summary, and survives its own failure'
exit 0
