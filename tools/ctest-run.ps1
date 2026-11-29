# ctest-run.ps1 - run a harness under ctest, turning ENV_UNREADY into a loud failure.
#
# The harnesses in this project have a three-state exit contract and it is worth keeping:
# 0 means everything held, N means N real failures, 78 means the environment was not ready
# and nothing was verified. "The setup is incomplete" and "the language is wrong" are
# different facts and the harnesses should not have to merge them.
#
# ctest cannot express that contract. It renders exit 78 as "Skipped" and returns 0, so a
# missing prerequisite becomes a green run over zero measurements. The historical answer was
# to attach SKIP_RETURN_CODE 78 and then add a text check for "Skipped" wherever a human
# remembered to; that is a property that stays silent and a safety net made of memory.
#
# This wrapper is the third option, and it is the one that keeps both properties:
#
#   the harness keeps its 78      the three-state contract is untouched
#   ctest sees a failure          no SKIP_RETURN_CODE, so red by default
#   the reason stays visible      "ENV_UNREADY: <what was missing>" and "next: <command>"
#
# So CI can still tell the two apart by grepping for ENV_UNREADY, while the default outcome
# is a failure rather than a skip. A skip is what nobody looks at.
#
#   pwsh -NoProfile -File tools/ctest-run.ps1 -Script tools/difftest.ps1 `
#        -Next "build the self-hosted compiler first" -RepoRoot . -CppCompiler <path>
#
# Everything after the wrapper's own parameters is passed through to the target script.
#
# Exit codes: the target's own exit code, except 78 which becomes 1.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Script,
    # What to run next when the environment is not ready. Required in spirit: a failure that
    # does not say what to do about it costs whoever reads it more than it cost to write.
    [string]$Next = '',
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'ctest-run.ps1 - run a harness, map exit 78 to a loud failure for ctest.'
    Write-Host ''
    Write-Host 'Exit codes: the target script''s own, except 78 -> 1 with ENV_UNREADY reported.'
    exit 0
}

if (-not (Test-Path $Script)) {
    Write-Host "ctest-run: EX_CONFIG: the script to run is not there: $Script"
    Write-Host '  this is a registration mistake, not an environment fact'
    exit 1
}

$output = & pwsh -NoProfile -File $Script @Rest 2>&1 | Out-String
$status = $LASTEXITCODE
Write-Host $output

if ($status -ne 78) {
    exit $status
}

# Exit 78: keep the harness's own words rather than inventing a reason. The harnesses print
# a recognisable line when they give up on the environment; if one of them stops doing that,
# the last non-empty line is the fallback, which is still the most informative thing here.
$reason = ''
foreach ($line in ($output -split "`n")) {
    if ($line -match 'env-not-ready|ENV_UNREADY|EX_CONFIG|not ready') {
        $reason = $line.Trim()
    }
}
if (-not $reason) {
    $nonEmpty = $output -split "`n" | Where-Object { $_.Trim() }
    if ($nonEmpty) { $reason = $nonEmpty[-1].Trim() }
}
if (-not $reason) { $reason = "$Script exited 78 without saying why" }

Write-Host ''
Write-Host "ENV_UNREADY: $reason"
if ($Next) {
    Write-Host "next: $Next"
} else {
    Write-Host 'next: (no step was recorded for this script - that is a gap in the registration)'
}
Write-Host ''
Write-Host 'Nothing was verified, so this is a failure rather than a skip: a skip returns 0 and'
Write-Host 'stops being looked at. Reported as exit 1 with ENV_UNREADY kept in the output, so a'
Write-Host 'reader can still tell "the environment is incomplete" from "the language is wrong".'
exit 1
