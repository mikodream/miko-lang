# runtime-resource-registry-test.ps1 - the registration rules for expect-failure entries must themselves
# be enforced.
#
#   pwsh -NoProfile -File tools/runtime-resource-registry-test.ps1
#
# The rules under test:
#
#   ExpectFail without ExpectFailReason  -> registration error
#   ExpectFailReason without ExpectFail  -> registration error
#   ExpectFail with no twin              -> registration error
#   a valid pair (twin + expect-fail)    -> accepted
#
# Why each exists.
#
# An expect-failure case that asserts only "it failed" is satisfied by a case that does not compile, by
# a missing #include, and by a misspelled macro. It stays green while the property it guards quietly
# stops existing. The reason must match the text of the assertion expected to go red, not the exit code:
# every failure exits non-zero, so matching the exit code asserts nothing.
#
# The twin rule is what shows a detector is alive. The red case alone does not show that the check
# passes when it should; the green case alone does not show it can ever fire. Both together do.
#
# A constraint with no test is a comment. These rules are enforced in the script, and this file is what
# stops the enforcement from being removed later without anyone noticing - which is exactly how the
# constraints cited above were lost the first time.
#
# Exit: 0 the rules are enforced, 1 one is not, 78 EX_CONFIG.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
if ($Help) { Write-Host 'runtime-resource-registry-test.ps1 - require the registration rules for ExpectFail.'; exit 0 }
if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }

$script = Join-Path $RepoRoot 'tools/runtime-resource-test.ps1'
if (-not (Test-Path $script)) {
    Write-Host "runtime-resource-registry: EX_CONFIG: no $script"
    exit 78
}

$scratch = Join-Path $RepoRoot 'out/runtime-resource-registry'
New-Item -ItemType Directory -Force -Path $scratch | Out-Null
$source = Join-Path $RepoRoot 'tests/runtime_resource.c'
if (-not (Test-Path $source)) {
    Write-Host "runtime-resource-registry: EX_CONFIG: no $source to name in the synthetic registries"
    exit 78
}

$rows = New-Object System.Collections.Generic.List[object]
$failures = New-Object System.Collections.Generic.List[string]

function Add-Row {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    $script:rows.Add([pscustomobject]@{ Case = $Name; Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); Detail = $Detail })
    if (-not $Ok) { $script:failures.Add("${Name}: $Detail") }
}

function Invoke-Registry {
    param([string]$Json, [string]$Name)
    $path = Join-Path $scratch "$Name.json"
    [System.IO.File]::WriteAllText($path, $Json, (New-Object System.Text.UTF8Encoding($false)))
    $out = & pwsh -NoProfile -File $script -RepoRoot $RepoRoot -RegistryPath $path -ValidateOnly 2>&1 | Out-String
    return @{ Exit = $LASTEXITCODE; Output = $out }
}

$p = $source.Replace('\', '\\')

# 1 - ExpectFail with no reason: must be a registration error, and the error must come before any compile
$r1 = Invoke-Registry -Name 'fail-no-reason' -Json @"
[ { "Path": "$p", "ExpectFail": true } ]
"@
$saidReason = $r1.Output -match 'ExpectFail without ExpectFailReason'
Add-Row -Name '1 ExpectFail without a reason is rejected' -Ok ($r1.Exit -ne 0 -and $saidReason) -Detail ("exit={0} saidReason={1}" -f $r1.Exit, $saidReason)

# 2 - a reason with no ExpectFail is also a mistake: it would be recorded and never checked
$r2 = Invoke-Registry -Name 'reason-no-expect' -Json @"
[ { "Path": "$p", "ExpectFailReason": "something" } ]
"@
$saidOrphan = $r2.Output -match 'ExpectFailReason without ExpectFail'
Add-Row -Name '2 orphan reason is rejected' -Ok ($r2.Exit -ne 0 -and $saidOrphan) -Detail ("exit={0} saidOrphan={1}" -f $r2.Exit, $saidOrphan)

# 3 - ExpectFail with no twin: nothing shows the case passes under a normal build
$r3 = Invoke-Registry -Name 'no-twin' -Json @"
[ { "Path": "$p", "Defines": ["-DMIKO_TEST_PERTURB"], "ExpectFail": true, "ExpectFailReason": "assertion text" } ]
"@
$saidTwin = $r3.Output -match 'no twin registration'
Add-Row -Name '3 missing twin is rejected' -Ok ($r3.Exit -ne 0 -and $saidTwin) -Detail ("exit={0} saidTwin={1}" -f $r3.Exit, $saidTwin)

# 4 - the valid pair is accepted. Without this, a validator that rejected everything would pass 1-3.
$r4 = Invoke-Registry -Name 'valid-pair' -Json @"
[
  { "Path": "$p" },
  { "Path": "$p", "Defines": ["-DMIKO_TEST_PERTURB"], "ExpectFail": true, "ExpectFailReason": "assertion text" }
]
"@
$accepted = $r4.Exit -eq 0 -and $r4.Output -match 'registry valid'
Add-Row -Name '4 a twin plus expect-fail pair is accepted' -Ok $accepted -Detail ("exit={0} accepted={1}" -f $r4.Exit, $accepted)

# 5 - and the validation must run before the compiler, or a registration mistake would be reported as a
#     build failure and blamed on the wrong thing.
$noCompile = $r1.Output -match 'nothing was compiled'
Add-Row -Name '5 rejection happens before compiling' -Ok $noCompile -Detail $(if ($noCompile) { 'said "nothing was compiled"' } else { 'no evidence the rejection preceded the compile step' })

$rows | Format-Table -AutoSize | Out-String -Width 170 | Write-Host

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "runtime-resource-registry: FAILED: $f" }
    exit 1
}
Write-Host 'runtime-resource-registry: the registration rules are enforced, and a valid pair is still accepted'
exit 0
