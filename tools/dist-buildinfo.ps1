# dist-buildinfo.ps1 - write, or verify, the provenance file the self-hosted compiler reads back.
#
#   pwsh -NoProfile -File tools/dist-buildinfo.ps1 -Write     # write dist/miko.buildinfo
#   pwsh -NoProfile -File tools/dist-buildinfo.ps1            # verify (exit 1 on any mismatch)
#
# Why the writer must not say "HEAD"
# ----------------------------------
# The value has to be the commit the binary was actually built from, recorded at build time. Writing
# `git rev-parse HEAD` at write time looks equivalent and is not: a rebuild that happens after new
# commits would stamp the new HEAD onto a binary made from older sources, and the binary would then
# report a distance of zero while being stale. That turns the one number meant to reveal staleness
# into the number that hides it.
#
# When the commit is not recorded, this writes `unknown`. A file that admits it has no answer is more
# useful than one that confidently gives the wrong one - and a borrowed answer is the failure mode
# worth fearing most, because it reads as a record while being somebody else's.
#
# Why writing happens after the link
# ----------------------------------
# A stamp written during configure describes the configure action, not the build. Measured today: a
# BUILDINFO written at configure time kept saying the binary was 24 commits behind after a successful
# rebuild, and said so identically on every run. A stamp belongs in the action it describes.
#
# Exit codes, same contract as the rest of the harnesses:
#   0   written, or verified and in agreement
#   1   verification failed
#   78  inputs missing (no binary, no ledger, no provenance file to verify)

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$Binary = '',
    [string]$Path = '',
    [string]$LedgerPath = '',
    # Test seam only. Injects the text that would have been read from `--version`, so branches keyed on
    # what the binary says can be exercised without building a fake binary. Empty by default, and no
    # production path sets it. When it is used the output says "via test seam", so a branch proven this
    # way cannot be mistaken for one proven on the real path.
    [string]$VersionTextOverride = '',
    [switch]$Write,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
if ($Help) {
    Write-Host 'dist-buildinfo.ps1 - write or verify dist/miko.buildinfo for the self-hosted compiler.'
    Write-Host 'Exit codes: 0 ok, 1 verification failed, 78 inputs missing (EX_CONFIG).'
    exit 0
}
if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }
if (-not $Binary) { $Binary = Join-Path $RepoRoot 'dist/miko.exe' }
if (-not $Path) { $Path = Join-Path $RepoRoot 'dist/miko.buildinfo' }
if (-not $LedgerPath) { $LedgerPath = Join-Path $RepoRoot 'tools/fixedpoint-ledger.json' }

if (-not (Test-Path -LiteralPath $Binary)) {
    Write-Host "dist-buildinfo: EX_CONFIG: no compiler at $Binary"
    Write-Host 'dist-buildinfo:   build one first: pwsh -NoProfile -File tools/rebuild-stage0.ps1'
    exit 78
}

function Get-ProvenanceCommit {
    param([string]$Ledger)
    if (-not (Test-Path -LiteralPath $Ledger)) { return 'unknown' }
    try {
        $data = Get-Content -LiteralPath $Ledger -Raw | ConvertFrom-Json
        $withCommit = @($data.entries.PSObject.Properties | Where-Object { $_.Value.stage0Identity.provenanceCommit })
        if ($withCommit.Count -eq 0) { return 'unknown' }
        $newest = $withCommit | Sort-Object { [string]$_.Value.stage0Identity.builtAt } -Descending | Select-Object -First 1
        $c = [string]$newest.Value.stage0Identity.provenanceCommit
        if ($c) { return $c }
    } catch { }
    return 'unknown'
}

if ($Write) {
    $commit = Get-ProvenanceCommit -Ledger $LedgerPath
    if ($commit -eq 'unknown') {
        Write-Host 'dist-buildinfo: no build-time commit recorded in the ledger, writing unknown'
        Write-Host 'dist-buildinfo:   a rebuild through rebuild-stage0.ps1 records it; do not substitute HEAD'
    }
    $built = (Get-Item -LiteralPath $Binary).LastWriteTime.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ssZ')
    $sha = (Get-FileHash -LiteralPath $Binary -Algorithm SHA256).Hash.ToLowerInvariant()
    # Read, not written down. This line used to say `version: 0.5.0` as a literal, so
    # a version bump updated CMakeLists and left this stamp announcing the previous
    # release - and `tools/buildinfo.ps1` asserts that every value in the stamp
    # appears in `--version`, so the two would then disagree in a way that reads as a
    # broken binary rather than as a stale script.
    $version = (Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'CMakeLists.txt') -Raw |
        Select-String -Pattern 'set\(MIKO_VERSION "([^"]+)"\)').Matches[0].Groups[1].Value
    if (-not $version) { throw "could not read MIKO_VERSION from CMakeLists.txt" }
    $lines = @(
        "version: $version"
        "commit: $commit"
        "built: $built"
        "sha256: $sha"
    )
    [System.IO.File]::WriteAllLines($Path, $lines, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "dist-buildinfo: wrote $Path (commit $commit)"
    exit 0
}

# ---------------------------------------------------------------- verify
if (-not (Test-Path -LiteralPath $Path)) {
    Write-Host "dist-buildinfo: EX_CONFIG: no provenance file at $Path"
    Write-Host 'dist-buildinfo:   write it: pwsh -NoProfile -File tools/dist-buildinfo.ps1 -Write'
    exit 78
}

$fields = [ordered]@{}
foreach ($line in (Get-Content -LiteralPath $Path)) {
    if ($line -match '^\s*([a-z][a-z0-9-]*)\s*:\s*(.+?)\s*$') { $fields[$Matches[1]] = $Matches[2] }
}
$failures = New-Object System.Collections.Generic.List[string]
if ($fields.Count -eq 0) { $failures.Add("$Path has no 'key: value' lines") }

$viaSeam = $false
if ($VersionTextOverride) {
    # Injected for a test. The flag exists so the report can say so: a branch exercised this way is
    # proven, but it is not proven on the path a reader would hit.
    $versionLines = $VersionTextOverride
    $viaSeam = $true
} else {
    $versionLines = (& $Binary --version 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { $failures.Add("$Binary --version exited $LASTEXITCODE") }
}

# The point of the whole exercise: the binary must be able to answer "which commit were you built
# from". A missing commit line is the defect, not a pass with less detail.
if ($versionLines -notmatch '(?m)^\s*commit:\s*(\S+)') {
    $failures.Add('--version does not print a commit line, so the binary cannot report its own provenance')
} else {
    $declared = $Matches[1]
    $recorded = [string]$fields['commit']
    if ($recorded -and $declared -ne $recorded) {
        $failures.Add("--version says commit $declared, the provenance file says $recorded")
    }
    if ($recorded -eq 'unknown') {
        $failures.Add("the provenance file records commit 'unknown', so nothing about this binary is verified")
    }
    # The -dirty suffix marks the tree, not the commit, so it comes off before the commit is looked up.
    # Passing it through asked git about an object that cannot exist, and the check then reported "not
    # in this repository's history" about a commit that was right there - a false red on the happy path,
    # produced by the same qualifier that another check already had to strip once.
    $commitForLookup = $declared -replace '-dirty$', ''
    & git -C $RepoRoot cat-file -e "$commitForLookup^{commit}" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $failures.Add("commit $commitForLookup is not in this repository's history") }
}

if ($fields['sha256']) {
    $actual = (Get-FileHash -LiteralPath $Binary -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $fields['sha256']) {
        $failures.Add("the provenance file describes sha256 $($fields['sha256']), the binary is $actual")
    }
}

$seamNote = if ($viaSeam) { ' [via test seam: --version text was injected, not read from the binary]' } else { '' }
if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "dist-buildinfo: FAILED: $f" }
    Write-Host "dist-buildinfo: $($failures.Count) problem(s) with $Path$seamNote"
    exit 1
}
Write-Host "dist-buildinfo: $Path agrees with the binary (commit $($fields['commit']))$seamNote"
exit 0
