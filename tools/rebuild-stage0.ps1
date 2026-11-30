# rebuild-stage0.ps1 - rebuild dist/miko.exe from the current compiler sources, or
# say why it cannot be done.
#
# Why a separate entry point
# --------------------------
# `dist/miko.exe` is git-ignored, so a fresh clone has none, and every harness that
# consumes it (difftest, bootstrap, the ctest wrappers) would otherwise fail with
# "compiler not found" and no recovery path. Deleting the binary must regenerate it,
# not produce an environment error, so the rebuild is one command that either leaves a
# working compiler behind or explains precisely which prerequisite is missing.
#
# It also records provenance. The fixed-point ledger (tools/fixedpoint-ledger.json)
# stores, per compiler-source fingerprint, the SHA256 of the binary that fingerprint
# produced and the converged IR hash it reached. That record is what turns "which
# sources built this compiler" from folklore into a query, and it is what lets a
# stale stage0 be detected instead of silently shifting the first generation's hash.
#
#   pwsh -NoProfile -File tools/rebuild-stage0.ps1              # rebuild if stale
#   pwsh -NoProfile -File tools/rebuild-stage0.ps1 -Check       # report only
#   pwsh -NoProfile -File tools/rebuild-stage0.ps1 -Force       # rebuild regardless
#
# Exit codes (shared contract, tools/lib/miko-outcome.ps1):
#   0    the compiler exists and its provenance is recorded
#   1    the rebuild ran and failed (a defect in the compiler or the link)
#   78   a prerequisite is missing (no host compiler, no clang, no dev environment)

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Stage0Path = '',
    [string]$HostCompiler = '',
    [string]$LedgerPath = '',
    [ValidateSet('auto', 'require', 'off')][string]$EnvMode = 'auto',
    [string]$Vcvars = '',
    [switch]$Force,
    [switch]$Check,
    [switch]$NoLedger,
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/miko-outcome.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-stage0.ps1')

if ($Help) {
    Write-Host 'rebuild-stage0.ps1 - build the self-hosted compiler from compiler/*.miko.'
    Write-Host ''
    Write-Host '  -Check            report staleness and exit; do not rebuild'
    Write-Host '  -Force            rebuild even when the ledger says it is current'
    Write-Host '  -HostCompiler     C++ compiler used as the host (default: build-vs-llvm/Release/miko)'
    Write-Host '  -Stage0Path       artifact to produce (default: dist/miko[.exe])'
    Write-Host '  -LedgerPath       fixed-point ledger (default: tools/fixedpoint-ledger.json)'
    Write-Host '  -NoLedger         verify and build without touching the ledger (read-only checkouts)'
    Write-Host '  -EnvMode auto|require|off     environment handling, as in difftest'
    Write-MikoExitContract
    exit 0
}

$RepoRoot = (Resolve-Path $RepoRoot).Path
$exeSuffix = Get-MikoExeSuffix
if (-not $Stage0Path) { $Stage0Path = Join-Path $RepoRoot "dist/miko$exeSuffix" }
if (-not $LedgerPath) { $LedgerPath = Join-Path $RepoRoot 'tools/fixedpoint-ledger.json' }
if (-not $HostCompiler) {
    # The third candidate is single-config generator layout: Ninja writes
    # build-vs-llvm/miko with no Release/ level, and the Linux gate builds that way.
    $HostCompiler = Resolve-MikoExecutable -Candidates @(
        (Join-Path $RepoRoot "build-vs-llvm/Release/miko$exeSuffix"),
        (Join-Path $RepoRoot "build-vs-llvm/miko$exeSuffix"),
        (Join-Path $RepoRoot "build/miko$exeSuffix")
    )
}

function Write-Report($info, [string]$verdict) {
    if ($Json) { return }
    Write-Host ("stage0: {0}" -f $Stage0Path)
    Write-Host ("stage0: sources {0} files, {1} bytes, fingerprint {2}" -f `
            $info.Fingerprint.FileCount, $info.Fingerprint.TotalBytes,
        $(if ($info.Fingerprint.Hash) { $info.Fingerprint.Hash.Substring(0, 16) } else { '<none>' }))
    Write-Host ("stage0: artifact {0}" -f $(if ($info.Exists) { "built $($info.WriteUtc.ToString('u'))" } else { 'absent' }))
    Write-Host ("stage0: verdict {0}{1}" -f $verdict, $(if ($info.Reasons.Count) { " (" + ($info.Reasons -join ', ') + ")" } else { '' }))
}

$info = Get-MikoStage0Info -RepoRoot $RepoRoot -Stage0Path $Stage0Path -LedgerPath $LedgerPath

if ($Check) {
    Write-Report $info $(if ($info.Stale) { 'STALE' } else { 'current' })
    if ($Json) {
        [pscustomobject]@{
            stage0 = $Stage0Path; exists = $info.Exists; stale = $info.Stale
            reasons = @($info.Reasons)
            fingerprint = $info.Fingerprint.Hash
            fileCount = $info.Fingerprint.FileCount
            newestSource = $info.Fingerprint.NewestPath
        } | ConvertTo-Json -Depth 4 -Compress
    }
    if ($info.Stale) { exit 1 }
    exit 0
}

if (-not $info.Stale -and -not $Force) {
    Write-Report $info 'current'
    if ($Json) {
        [pscustomobject]@{ stage0 = $Stage0Path; rebuilt = $false; stale = $false; fingerprint = $info.Fingerprint.Hash } |
            ConvertTo-Json -Compress
    }
    exit 0
}

# --- rebuild ---------------------------------------------------------------
if (-not $HostCompiler) {
    Write-Host 'stage0: ENV_UNREADY(NO_COMPILER): no host compiler to build the self-hosted one with'
    Write-Host 'stage0:   fix: cmake -S . -B build-vs-llvm -DMIKO_ENABLE_LLVM=ON && cmake --build build-vs-llvm --config Release --target miko'
    if ($Json) { [pscustomobject]@{ stage0 = $Stage0Path; rebuilt = $false; problem = 'NO_COMPILER' } | ConvertTo-Json -Compress }
    exit $script:MikoExitEnvUnready
}

# The host compiler has to link, so the environment matters exactly as it does for the
# rest of the harnesses: without a developer environment the emit step succeeds and the
# link step fails with a message about a temporary file.
$envState = Get-MikoEnv -RepoRoot $RepoRoot -Mode $EnvMode -Vcvars $Vcvars -SelfCompiler $HostCompiler
if ($envState.Mode -ne 'Ready') {
    Write-MikoEnvReport -Env $envState -Prefix 'stage0'
    if ($Json) {
        [pscustomobject]@{
            stage0 = $Stage0Path; rebuilt = $false
            problems = @($envState.Problems | ForEach-Object { $_.Code })
        } | ConvertTo-Json -Depth 3 -Compress
    }
    exit $script:MikoExitEnvUnready
}

Write-Report $info 'STALE, rebuilding'
Write-Host ("stage0: host {0}" -f $HostCompiler)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$rebuild = Update-MikoStage0 -RepoRoot $RepoRoot -HostCompiler $HostCompiler -Stage0Path $Stage0Path `
    -EnvInjection $envState.Env -EnvUnset $envState.EnvUnset
$sw.Stop()

if (-not $rebuild.Ok) {
    Write-Host ("stage0: rebuild FAILED ({0}): {1}" -f $rebuild.Kind, $rebuild.Detail)
    if ($rebuild.Kind -in @('NO_CLANG', 'NO_TMP', 'NO_SDK', 'NO_LINKER', 'NO_COMPILER')) {
        exit $script:MikoExitEnvUnready
    }
    if ($Json) { [pscustomobject]@{ stage0 = $Stage0Path; rebuilt = $false; problem = $rebuild.Kind } | ConvertTo-Json -Compress }
    exit 1
}

$stage0Sha = Get-MikoFileSha256 -Path $Stage0Path
# The identity group is written as one section: path, size, hash, origin and the source
# fingerprint they describe. Written together so a reader can never see half of one run
# and half of another.
if ($NoLedger) {
    Write-Host 'stage0: ledger update skipped (-NoLedger)'
} else {
    $written = Write-MikoLedgerSection -Path $LedgerPath -SourceFingerprint $info.Fingerprint.Hash -Section 'stage0Identity' -Fields @{
        # Repo-relative on purpose: the ledger is meant to be committed, so an absolute
        # path would make the same entry differ per machine and per CI runner.
        path                 = (ConvertTo-MikoRepoRelative -Path $Stage0Path -RepoRoot $RepoRoot)
        sha256               = $stage0Sha
        bytes                = (Get-Item $Stage0Path).Length
        builtFrom            = (ConvertTo-MikoRepoRelative -Path $HostCompiler -RepoRoot $RepoRoot)
        builtFromFingerprint = $info.Fingerprint.Hash
        irBytes              = $rebuild.IrBytes
        builtAt              = (Get-Date).ToString('o')
    }
    if ($written.Ok) {
        Write-Host ("stage0: ledger entry {0}" -f $written.Key)
    } else {
        # A read-only checkout can still build; it just cannot record. The build is the
        # work, the ledger is the receipt.
        Write-Host ("stage0: warning: could not record the ledger ({0})" -f $written.Detail) -ForegroundColor Yellow
        Write-Host ("stage0:   ledger is read-only or the path is not writable: {0}" -f $LedgerPath)
    }
}

Write-Host ("stage0: rebuilt in {0:N1}s -> {1} ({2} bytes, sha256 {3})" -f `
        $sw.Elapsed.TotalSeconds, $Stage0Path, (Get-Item $Stage0Path).Length, $stage0Sha.Substring(0, 16))
if ($Json) {
    [pscustomobject]@{
        stage0 = $Stage0Path; rebuilt = $true; stale = $true
        fingerprint = $info.Fingerprint.Hash; stage0Sha256 = $stage0Sha
        seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        ledgerKey = $(if ($NoLedger) { '' } else { $written.Key })
        ledgerWritten = $(if ($NoLedger) { $false } else { $written.Ok })
    } | ConvertTo-Json -Compress
}
exit 0
