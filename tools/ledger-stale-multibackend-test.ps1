# ledger-stale-multibackend-test.ps1 - prove the STALE-LEDGER check fires for a multi-backend entry.
#
#   pwsh -NoProfile -File tools/ledger-stale-multibackend-test.ps1 [-Case 01_hello] [-OldScript <path>]
#
# Why this exists.
#
# The stale check asks "this entry says the case is known-failing; does it now pass, in which case the
# entry is a lie and should be removed?". Its original form read
#
#   $entryVerdict = $verdicts[$entry.Backend]
#
# With a multi-backend entry `$entry.Backend` is an array, and an array used as a hashtable key does
# not find a verdict. `$entryVerdict` came back null, the guard `if ($entryVerdict -and ...)` was
# false, and the note was never emitted. Nothing reported an error: the check simply did not speak.
#
# A check that only speaks when a condition holds is indistinguishable, when silent, from a check with
# nothing to report. So this test constructs the condition - an entry that is certainly stale, because
# its case passes - and requires the note.
#
# Two assertions:
#
#   A  a single-backend entry whose case passes produces the stale note          (regression)
#   B  a multi-backend entry whose case passes produces one note per backend     (the path that never
#                                                                                fired before)
#
# B can be run against the pre-change script with -OldScript, and it must then FAIL - that failure is
# the evidence that the old code was silent, not merely different. A test that only ever runs against
# the fixed code proves the fix exists, not that the defect did.
#
# Exit: 0 both assertions hold, 1 one does not, 78 EX_CONFIG.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$Case = '01_hello',
    [string]$OldScript = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
if ($Help) { Write-Host 'ledger-stale-multibackend-test.ps1 - require the STALE-LEDGER note for multi-backend entries.'; exit 0 }
if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }

$difftest = Join-Path $RepoRoot 'tools/difftest.ps1'
if (-not (Test-Path $difftest)) {
    Write-Host "ledger-stale: EX_CONFIG: no difftest.ps1 at $difftest"
    exit 78
}

$scratch = Join-Path $RepoRoot 'out/stale-test'
New-Item -ItemType Directory -Force -Path $scratch | Out-Null

function New-TempLedger {
    param([string]$Path, [string]$BackendLiteral, [string]$Kind = 'DIFF')
    $body = @"
@{
    '$Case' = @{
        Backend = $BackendLiteral
        Kind    = '$Kind'
        Owner   = 'tools'
        Task    = 'T40'
        Note    = 'synthetic entry used by tools/ledger-stale-multibackend-test.ps1 to require the stale note'
    }
}
"@
    [System.IO.File]::WriteAllText($Path, $body, (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-Difftest {
    param([string]$Script, [string]$Ledger)
    $out = & pwsh -NoProfile -File $Script -RepoRoot $RepoRoot -Filter "*$Case*" -KnownDefects $Ledger 2>&1 | Out-String
    return @{ Exit = $LASTEXITCODE; Output = $out }
}

# A: single-backend entry
$single = Join-Path $scratch 'single.psd1'
New-TempLedger -Path $single -BackendLiteral "'cpp'"

# B: multi-backend entry
$multi = Join-Path $scratch 'multi.psd1'
New-TempLedger -Path $multi -BackendLiteral "@('interp','cpp','self')"

$failures = New-Object System.Collections.Generic.List[string]
$rows = New-Object System.Collections.Generic.List[object]

foreach ($probe in @(
    @{ Name = 'A single-backend'; Ledger = $single; ExpectNotes = 1 },
    @{ Name = 'B multi-backend';  Ledger = $multi;  ExpectNotes = 3 }
)) {
    $r = Invoke-Difftest -Script $difftest -Ledger $probe.Ledger
    $notes = @([regex]::Matches($r.Output, '(?m)^.*STALE-LEDGER.*$') | ForEach-Object { $_.Value.Trim() })
    # difftest may phrase the note without the literal token; count "but it now passes" instead
    if ($notes.Count -eq 0) {
        $notes = @([regex]::Matches($r.Output, '(?m)^.*but it now passes.*$') | ForEach-Object { $_.Value.Trim() })
    }
    $ok = $notes.Count -ge $probe.ExpectNotes
    if (-not $ok) { $failures.Add("$($probe.Name): expected at least $($probe.ExpectNotes) stale note(s), saw $($notes.Count)") }
    $rows.Add([pscustomobject]@{ Assertion = $probe.Name; Expected = $probe.ExpectNotes; Seen = $notes.Count; Result = $(if ($ok) { 'PASS' } else { 'FAIL' }) })
    foreach ($n in ($notes | Select-Object -First 4)) { Write-Host "    note: $n" }
}

foreach ($r in $rows) {
    Write-Host ("{0} | expected {1} | saw {2} | {3}" -f $r.Assertion, $r.Expected, $r.Seen, $r.Result)
}

# --- the counting half: a stale entry must be counted as a stale ledger, not as a failure.
#
# "fail" in this gate means the program under test is wrong. A stale entry means the ledger is out of
# date - the program is fine and our record of it is old. Folding the two into one number makes "delete
# a record" look like "the code broke", and a counter that mixes two meanings has to be re-interpreted
# every time it is read.
#
# The count must also be able to be non-zero. A field that is only ever asserted at zero is satisfied by
# a field that is never incremented, which is the defect this whole session keeps meeting: a check whose
# silence cannot be told apart from its absence.
$multiRun = Invoke-Difftest -Script $difftest -Ledger $multi
$summary = [regex]::Match($multiRun.Output, 'difftest: (\d+) pass, (\d+) known, (\d+) fail, (\d+) stale-ledger, (\d+) env-unready')
$countingOk = $false
$detail = 'summary line in the new shape not found'
if ($summary.Success) {
    $failSeen = [int]$summary.Groups[3].Value
    $staleSeen = [int]$summary.Groups[4].Value
    $countingOk = ($staleSeen -ge 3) -and ($failSeen -eq 0)
    $detail = "fail=$failSeen stale-ledger=$staleSeen (expected fail=0, stale-ledger>=3)"
}
if (-not $countingOk) { $failures.Add("counting: $detail") }
$rows.Add([pscustomobject]@{ Assertion = 'C stale counted apart and non-zero'; Expected = 'fail=0 stale>=3'; Seen = $detail; Result = $(if ($countingOk) { 'PASS' } else { 'FAIL' }) })
Write-Host ("C stale counted apart and non-zero | {0} | {1}" -f $detail, $(if ($countingOk) { 'PASS' } else { 'FAIL' }))

# And the exit code must still be non-zero: an out-of-date ledger has to stop the gate. Counted apart
# so the message is not in the vocabulary of a defect, not so that it stops mattering.
$exitOk = $multiRun.Exit -ne 0
if (-not $exitOk) { $failures.Add('exit: a run with stale entries exited 0, so the gate would not stop') }
$rows.Add([pscustomobject]@{ Assertion = 'D stale still fails the run'; Expected = 'exit != 0'; Seen = "exit=$($multiRun.Exit)"; Result = $(if ($exitOk) { 'PASS' } else { 'FAIL' }) })
Write-Host ("D stale still fails the run | exit={0} | {1}" -f $multiRun.Exit, $(if ($exitOk) { 'PASS' } else { 'FAIL' }))


# Optional: the same assertions against a pre-change copy of difftest.ps1. This is the half that
# matters - it establishes that the silence was real.
if ($OldScript) {
    if (-not (Test-Path $OldScript)) {
        Write-Host "ledger-stale: EX_CONFIG: -OldScript not found: $OldScript"
        exit 78
    }
    Write-Host ''
    Write-Host "=== the same assertions against $OldScript ==="
    $old = Invoke-Difftest -Script $OldScript -Ledger $multi
    $oldNotes = @([regex]::Matches($old.Output, '(?m)^.*but it now passes.*$') | ForEach-Object { $_.Value.Trim() })
    Write-Host ("  multi-backend entry, old script: exit={0}, stale notes={1}" -f $old.Exit, $oldNotes.Count)
    if ($oldNotes.Count -gt 0) {
        Write-Host '  the old script DID emit the note, so this test does not demonstrate a fix:'
        foreach ($n in $oldNotes) { Write-Host "    $n" }
        $failures.Add('the old script emitted the stale note, so the silence this test asserts was not present')
    } else {
        Write-Host '  the old script emitted no stale note - the check was silent, which is what this test exists to fix'
    }
}

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "ledger-stale: FAILED: $f" }
    exit 1
}
Write-Host 'ledger-stale: the stale check speaks for single-backend and multi-backend entries'
exit 0
