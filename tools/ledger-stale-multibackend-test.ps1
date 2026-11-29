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
