# miko-outcome.ps1 - the three-state vocabulary shared by every miko harness.
#
# Every harness in tools/ answers the same question per case per backend, and it
# may only answer it one of three ways:
#
#   PASS         the backend behaved as the case demands.
#   FAIL         the compiler or the language is wrong. A real defect.
#   ENV_UNREADY  the harness could not put the backend in a position to answer.
#                Never a verdict about the code.
#
# The distinction exists because this project has already shipped two instruments
# that lied in opposite directions: difftest scored a link failure as "the
# compiler rejected the source" (so negative cases passed for the wrong reason),
# and bootstrap scored a stale stage0 as "the IR is not a fixed point". Both were
# environment facts wearing the costume of a code verdict.
#
# Exit codes (the contract every harness follows, see Get-MikoRunExitCode):
#
#   0                          everything passed, or only ledgered known defects
#   1..N                       N cases failed for real (the historical difftest
#                              contract: the count is the exit code so ctest and
#                              a human both read it directly)
#   78                         nothing failed, but at least one thing could not run
#                              (EX_CONFIG from sysexits.h; ctest gets
#                              SKIP_RETURN_CODE 78 so CI can tell it apart)
#
# A run that has both failures and unready backends exits with the failure count:
# a real defect outranks an environment gap, because the gap can be fixed later
# and the defect cannot be ignored now.

if (-not (Get-Variable -Name MikoExitEnvUnready -Scope Script -ErrorAction SilentlyContinue)) {
    $script:MikoExitEnvUnready = 78
}

# Diagnostic text that means "the toolchain could not run", not "this input is
# wrong". Each entry is anchored on a message a tool emits before it has looked at
# the input at all. The list is deliberately short: widening it is how an
# IR_INVALID gets misfiled as ENV_UNREADY (the failure mode condition 8 forbids).
$script:MikoEnvFailurePatterns = @(
    @{ Kind = 'NO_TMP';        Pattern = 'unable to make temporary file' }
    @{ Kind = 'NO_TMP';        Pattern = 'no space left on device' }
    @{ Kind = 'NO_CLANG';      Pattern = 'clang: (?:command )?not found' }
    @{ Kind = 'NO_CLANG';      Pattern = 'clang(?:\.exe)?: (?:No such file or directory|is not recognized)' }
    @{ Kind = 'NO_LINKER';     Pattern = 'linker command failed|cannot find -l(m|c)\b' }
    @{ Kind = 'NO_LLVM';       Pattern = '--compile requires LLVM support|LLVM support is (?:disabled|not enabled)' }
    @{ Kind = 'NO_SDK';        Pattern = "fatal error: '(?:stdio|stdlib|string|math|time)\.h' file not found" }
    @{ Kind = 'NO_SDK';        Pattern = "cannot open include file: '(?:stdio|stdlib|string)\.h'" }
    @{ Kind = 'NO_LINKER';     Pattern = 'LINK : fatal error LNK(?:1104|1181)' }
    @{ Kind = 'NO_PERMISSION'; Pattern = 'cannot open output file|access is denied' }
)

function Get-MikoEnvFailureKind {    <#
    .SYNOPSIS
    Classify diagnostic text as an environment failure, or return '' if it is a
    verdict about the input.
    #>
    param([string]$Text)

    if (-not $Text) { return '' }
    foreach ($entry in $script:MikoEnvFailurePatterns) {
        if ($Text -match $entry.Pattern) { return $entry.Kind }
    }
    return ''
}

function New-MikoOutcome {
    <#
    .SYNOPSIS
    One backend's answer for one case.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('PASS', 'FAIL', 'ENV_UNREADY')][string]$State,
        [string]$Kind = '',
        [string]$Detail = ''
    )
    return [pscustomobject]@{
        State  = $State
        Kind   = $Kind
        Detail = $Detail
    }
}

function Test-MikoOutcomePass {
    param($Outcome)
    return ($null -ne $Outcome -and $Outcome.State -eq 'PASS')
}

function Get-MikoRunExitCode {    <#
    .SYNOPSIS
    Apply the exit-code contract: failures outrank an unready environment.
    #>
    param(
        [int]$FailCount = 0,
        [int]$EnvUnreadyCount = 0
    )
    if ($FailCount -gt 0) { return $FailCount }
    if ($EnvUnreadyCount -gt 0) { return $script:MikoExitEnvUnready }
    return 0
}

function Format-MikoStateCell {
    <#
    .SYNOPSIS
    Render an outcome for the case table. Cells stay narrow: the table is read at
    a glance, and the reason is available with -ShowDetail or in the log.
    #>
    param($Outcome, [switch]$Known)

    switch ($Outcome.State) {
        'PASS' {
            if ($Outcome.Kind -eq 'reject') { return 'reject' }
            # A must-fail case that passed did not "work": it failed the way it was
            # supposed to. Printing "ok" in that column reads as if it ran fine.
            if ($Outcome.Kind -eq 'fail') { return 'fails' }
            return 'ok'
        }
        'FAIL' {
            $text = if ($Outcome.Kind) { $Outcome.Kind } else { 'FAIL' }
            if ($Known) { return "$text*" }
            return $text
        }
        'ENV_UNREADY' {
            if ($Outcome.Kind) { return "ENV:$($Outcome.Kind)" }
            return 'ENV_UNREADY'
        }
        default { return '?' }
    }
}

function Write-MikoExitContract {
    <#
    .SYNOPSIS
    Print the exit-code contract. Called from every harness's -Help path and from
    the failure path, so the numbers are never folklore.
    #>
    Write-Host ''
    Write-Host 'exit codes:'
    Write-Host '  0    every case passed (ledgered known defects are reported, not counted)'
    Write-Host '  1..N N cases failed for real; failures outrank an unready environment'
    Write-Host '  78   nothing failed, but at least one backend could not run (EX_CONFIG)'
}
