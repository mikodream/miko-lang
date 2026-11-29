# ircheck.ps1 - standalone IR validator.
#
# One .ll in, one verdict out. The differential harness uses the same code
# (tools/lib/miko-ir.ps1) for every artifact the self-hosted compiler produces, so
# this script is both a CI entry point and the way to reproduce a single verdict by
# hand:
#
#   pwsh -NoProfile -File tools/ircheck.ps1 -Ir out/negprobe/module_private_error.ll
#   > INVALID  IR_INVALID  out/negprobe/module_private_error.ll:214:23: error:
#   >   '%t50' defined with type 'double' but expected 'i64'
#
# Exit codes follow the shared contract (tools/lib/miko-outcome.ps1):
#   0   the module is valid LLVM
#   1   the module is not valid LLVM (a compiler defect)
#   78  the validator could not run (EX_CONFIG)
#
# llvm-as is not required and not used: see the header of tools/lib/miko-ir.ps1 for
# the measurements behind that decision.

[CmdletBinding()]
param(
    [string]$Ir = "",
    [string]$Clang = "",
    [string]$ScratchDir = "",
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/miko-outcome.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-ir.ps1')

if ($Help) {
    Write-Host 'ircheck.ps1 - decide whether one .ll file is valid LLVM.'
    Write-Host ''
    Write-Host '  -Ir <path>         the module to check (required unless -Help)'
    Write-Host '  -Clang <path>      validator to use (default: clang on PATH)'
    Write-Host '  -ScratchDir <path> where the temporary object goes (default: out/ircheck)'
    Write-Host '  -Json              machine-readable output'
    Write-Host ''
    Write-Host 'Validation runs clang -c, which invokes the LLVM verifier. llvm-as is not'
    Write-Host 'required and not used: it is absent from this machine and from the Windows'
    Write-Host 'gate image, and requiring it would turn an environment gap into a verdict.'
    Write-MikoExitContract
    exit 0
}

if (-not $Ir) {
    Write-Host 'ircheck.ps1: -Ir <path> is required (or -Help)'
    exit 1
}

if (-not $ScratchDir) {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    # Unique per invocation: the fixed out/ircheck let two validators race for the same
    # object file name and read each other's compiler diagnostics.
    . (Join-Path $PSScriptRoot 'lib/miko-workdir.ps1')
    $ScratchDir = (New-HarnessWorkDir -RepoRoot $repoRoot -Name 'ircheck' -Quiet).Path
}
if (-not (Test-Path $ScratchDir)) { New-Item -ItemType Directory -Force -Path $ScratchDir | Out-Null }

$result = Test-MikoIr -Ir $Ir -Clang $Clang -ScratchDir $ScratchDir `
    -WorkingDirectory (Split-Path -Parent $ScratchDir)

if ($Json) {
    [pscustomobject]@{
        Ir    = $Ir
        State = $result.State
        Kind  = $result.Kind
        Detail = $result.Detail
        Validator = (Get-MikoIrValidator -Clang $Clang).Clang
    } | ConvertTo-Json -Compress
} else {
    Write-Host ("{0}  {1}  {2}" -f $result.State, $result.Kind, $Ir)
    if ($result.Detail) { Write-Host ("  " + $result.Detail) }
}

switch ($result.State) {
    'VALID' { exit 0 }
    'ENV_UNREADY' { exit $script:MikoExitEnvUnready }
    default { exit 1 }
}
