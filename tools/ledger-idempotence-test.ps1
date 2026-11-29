# ledger-idempotence-test.ps1 - a gate must not dirty the tree by recording what it already recorded.
#
#   pwsh -NoProfile -File tools/ledger-idempotence-test.ps1
#
# T41 says "a gate dirties the working tree when it runs". The claim to test is narrower and it
# matters which one is true:
#
#   a run that observes NEW evidence may write; that is the ledger doing its job, and calling it a
#   defect would delete the reason the ledger exists.
#   a run that observes the SAME evidence must write nothing. Otherwise every gate run dirties the
#   tree, every commit carries ledger noise, and - now that -dirty means "a tracked file differs from
#   HEAD" - the next build is mislabelled as unreproducible.
#
# So the assertion is idempotence, not silence: write the same section twice and require the file to
# be byte-identical afterwards. Repeating the write with different evidence must still write.
#
# This runs against out/, never the shared tree, and it costs milliseconds - no rebuild involved.
#
# Exit: 0 idempotent, 1 not, 78 EX_CONFIG.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
if ($Help) { Write-Host 'ledger-idempotence-test.ps1 - require that recording the same evidence twice writes once.'; exit 0 }
if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }

$lib = Join-Path $RepoRoot 'tools/lib/miko-stage0.ps1'
if (-not (Test-Path $lib)) {
    Write-Host "ledger-idempotence: EX_CONFIG: no $lib"
    exit 78
}
. $lib

$probeDir = Join-Path $RepoRoot 'out/ledger-idempotence'
New-Item -ItemType Directory -Force -Path $probeDir | Out-Null
$ledgerPath = Join-Path $probeDir 'ledger.json'
if (Test-Path $ledgerPath) { Remove-Item $ledgerPath -Force }

function Get-LedgerHash {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return 'MISSING' }
    return (Get-FileHash $Path -Algorithm SHA256).Hash
}

$fingerprintA = 'a' * 64
$fingerprintB = 'b' * 64
$fields = @{
    path                 = 'out/probe/miko.exe'
    builtFrom            = 'out/probe/miko.exe'
    builtFromFingerprint = $fingerprintA
    bytes                = 1004032
    irBytes              = 2912556
}

$failures = New-Object System.Collections.Generic.List[string]
$rows = New-Object System.Collections.Generic.List[object]

function Add-Row {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    $script:rows.Add([pscustomobject]@{ Case = $Name; Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); Detail = $Detail })
    if (-not $Ok) { $script:failures.Add("${Name}: $Detail") }
}

# 1 - first write must create the record
$null = Write-MikoLedgerSection -Path $ledgerPath -SourceFingerprint $fingerprintA -Section 'stage0Identity' -Fields $fields
$created = Test-Path $ledgerPath
Add-Row -Name '1 first write creates the record' -Ok $created -Detail $(if ($created) { 'file written' } else { 'no file after the first write' })

# 2 - the same evidence again must not change a byte
$before = Get-LedgerHash -Path $ledgerPath
# The announcement goes to the information stream, not to the returned object. Capturing it is the
# point: the first version of this assertion looked for a Message property, found none, and reported
# a failure for a skip that had been announced - a test measuring the wrong channel, which is its own
# small version of the defect this file is about.
$announced = & { Write-MikoLedgerSection -Path $ledgerPath -SourceFingerprint $fingerprintA -Section 'stage0Identity' -Fields $fields 6>&1 | Out-String }
$after = Get-LedgerHash -Path $ledgerPath
Add-Row -Name '2 same evidence writes nothing' -Ok ($before -eq $after) -Detail ("hash {0} -> {1}" -f $before.Substring(0, 12), $after.Substring(0, 12))

# 3 - and it says so. A silent no-write is indistinguishable from a write that produced the same
#     bytes, and the difference matters when the next step is "why is the tree dirty".
$saidSkip = $announced -match 'unchanged'
Add-Row -Name '3 the skip is announced' -Ok $saidSkip -Detail ("announced: {0}" -f $(if ($saidSkip) { ($announced.Trim() -split "`n")[0] } else { '(nothing said - a reader cannot tell a skip from a no-op write)' }))

# 4 - different evidence must still write: idempotence must not decay into never writing
$fieldsB = $fields.Clone()
$fieldsB['builtFromFingerprint'] = $fingerprintB
$beforeB = Get-LedgerHash -Path $ledgerPath
# a different source fingerprint is a different entry key, so this is a new record, not a rewrite
$null = Write-MikoLedgerSection -Path $ledgerPath -SourceFingerprint $fingerprintB -Section 'stage0Identity' -Fields $fieldsB
$afterB = Get-LedgerHash -Path $ledgerPath
Add-Row -Name '4 new evidence still writes' -Ok ($beforeB -ne $afterB) -Detail ("hash {0} -> {1}" -f $beforeB.Substring(0, 12), $afterB.Substring(0, 12))

# 5 - and the first entry survived: section replacement must not drop other entries
$reparsed = Read-MikoFixedPointLedger -Path $ledgerPath
$keptA = $reparsed.Entries.ContainsKey("$fingerprintA/windows-x64") -or ($reparsed.Entries.Keys | Where-Object { $_ -like "$fingerprintA/*" })
Add-Row -Name '5 the earlier entry survives' -Ok ([bool]$keptA) -Detail ("entries: {0}" -f $reparsed.Entries.Count)

$rows | Format-Table -AutoSize | Out-String -Width 160 | Write-Host

Remove-Item $ledgerPath -Force -ErrorAction SilentlyContinue

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "ledger-idempotence: FAILED: $f" }
    exit 1
}
Write-Host 'ledger-idempotence: recording the same evidence twice writes once, and announces the skip'
exit 0
