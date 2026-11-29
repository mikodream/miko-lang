# t34-probe.ps1 - does the commit in --version come from configure time or compile time?
#
#   pwsh -NoProfile -File tools/t34-probe.ps1
#
# The question. `build-vs-llvm/Release/miko.exe --version` prints a commit, and BUILDINFO records a
# commit. They agreed on every build this session, but every one of those builds configured and
# compiled with the same HEAD, so "they agree" was guaranteed by the setup and said nothing about
# when either value is captured. A gate that compares the two - miko_buildinfo_agrees - is therefore
# satisfied by a condition that holds whether or not the mechanism is sound.
#
# This probe makes HEAD move between the two steps:
#
#   1  clone the repository into out/t34-clone          (never touches the shared working tree)
#   2  record H0 = HEAD
#   3  cmake configure                                   writes BUILDINFO
#   4  record what BUILDINFO says now
#   5  git commit --allow-empty                          HEAD becomes H1
#   6  cmake --build                                     embeds whatever it embeds
#   7  read BUILDINFO again, read --version
#
# Three outcomes, and they mean different things:
#
#   BUILDINFO=H1, --version=H1   both evaluated at compile time; there is no timing defect
#   BUILDINFO=H0, --version=H1   BUILDINFO is written at configure time: the defect is real, and it
#                                is the execute_process block in CMakeLists.txt
#   BUILDINFO=H0, --version=H0   both evaluated at configure time: worse, and one rebuild does not
#                                reconcile them after a commit
#
# Isolation is the point. The shared tree is where every seat is taking readings this hour; moving its
# HEAD to run a diagnostic would invalidate all of them. A diagnostic must not break other people's
# measurements.
#
# Exit: 0 probe completed and the outcome is one of the three above (the finding is in the output, not
# the exit code), 1 probe could not run, 78 EX_CONFIG.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$CloneDir = '',
    [switch]$KeepClone,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
if ($Help) { Write-Host 't34-probe.ps1 - move HEAD between configure and build, and read what each step captured.'; exit 0 }
if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }
if (-not $CloneDir) { $CloneDir = Join-Path $RepoRoot 'out/t34-clone' }

$result = [ordered]@{
    probe        = 't34'
    cloneDir     = $CloneDir
    h0           = $null
    h1           = $null
    buildinfoConfigure = $null
    buildinfoFinal     = $null
    versionCommit      = $null
    outcome            = 'INCOMPLETE'
    reason             = $null
}

function Write-Result {
    Write-Host ''
    Write-Host '=== t34 probe ==='
    foreach ($k in $result.Keys) {
        if ($k -in @('probe', 'cloneDir')) { continue }
        Write-Host ("  {0,-20}: {1}" -f $k, $result[$k])
    }
    Write-Host ''
    switch ($result.outcome) {
        'COMPILE-TIME'    { Write-Host '  BUILDINFO=H1 and --version=H1: both captured at compile time. No timing defect.' }
        'CONFIGURE-WRITE' { Write-Host '  BUILDINFO=H0, --version=H1: BUILDINFO is captured at configure time. T34 confirmed; the mechanism is the execute_process block.' }
        'CONFIGURE-BOTH'  { Write-Host '  BUILDINFO=H0 and --version=H0: both captured at configure time. Worse than T34 described - a rebuild does not reconcile them after a commit.' }
        default           { Write-Host '  probe did not establish which step captures the commit.' }
    }
}

# --- fresh clone. A dirty clone would put -dirty into both stamps and muddy the reading, so the clone
# is checked clean before anything else runs.
if (Test-Path $CloneDir) {
    Remove-Item $CloneDir -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path $CloneDir) {
        $result.reason = "could not clear $CloneDir"
        Write-Result; exit 1
    }
}
New-Item -ItemType Directory -Force -Path (Split-Path $CloneDir -Parent) | Out-Null

Write-Host "t34: cloning $RepoRoot -> $CloneDir"
& git clone --quiet --no-hardlinks $RepoRoot $CloneDir 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { $result.reason = 'git clone failed'; Write-Result; exit 1 }

Push-Location $CloneDir
try {
    & git config user.email 'probe@example.invalid' | Out-Null
    & git config user.name  't34 probe' | Out-Null

    $dirtyClone = @(& git status --porcelain | Where-Object { $_ -notmatch '^\?\?' })
    if ($dirtyClone.Count -gt 0) {
        $result.reason = "clone is not clean: $($dirtyClone -join '; ')"
        Write-Result; exit 1
    }

    $result.h0 = (& git rev-parse --short=12 HEAD | Out-String).Trim()
    Write-Host "t34: H0 = $($result.h0)"

    # --- configure. This is the step suspected of writing BUILDINFO.
    Write-Host 't34: configure'
    $cfg = & cmake -S . -B build-vs-llvm 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        $result.reason = 'configure failed'
        ($cfg -split "`n" | Where-Object { $_ -match 'Error|error' } | Select-Object -First 4) | ForEach-Object { Write-Host "  $_" }
        Write-Result; exit 1
    }

    $biPath = Join-Path $CloneDir 'build-vs-llvm/BUILDINFO'
    if (Test-Path $biPath) {
        $m = [regex]::Match((Get-Content $biPath -Raw), '(?m)^\s*commit:\s*(\S+)')
        if ($m.Success) { $result.buildinfoConfigure = $m.Groups[1].Value }
    } else {
        $result.buildinfoConfigure = '(no BUILDINFO after configure)'
    }
    Write-Host "t34: BUILDINFO after configure = $($result.buildinfoConfigure)"

    # --- move HEAD, without touching a single file
    Write-Host 't34: git commit --allow-empty'
    & git commit --allow-empty --quiet -m 'probe(t34): move HEAD between configure and build' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $result.reason = 'empty commit failed'; Write-Result; exit 1 }
    $result.h1 = (& git rev-parse --short=12 HEAD | Out-String).Trim()
    Write-Host "t34: H1 = $($result.h1)"

    # The tree is still clean: an empty commit changes HEAD, not any file. Confirm, because -dirty in
    # either stamp would confound the comparison this probe exists to make.
    $dirtyAfter = @(& git status --porcelain | Where-Object { $_ -notmatch '^\?\?' })
    if ($dirtyAfter.Count -gt 0) {
        Write-Host "t34: note - tree not clean after the empty commit: $($dirtyAfter -join '; ')"
    }

    # --- build. Does not re-run configure unless CMake decides it must.
    Write-Host 't34: build (this takes several minutes)'
    $build = & cmake --build build-vs-llvm --config Release 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        $result.reason = 'build failed'
        ($build -split "`n" | Where-Object { $_ -match 'error' } | Select-Object -First 6) | ForEach-Object { Write-Host "  $_" }
        Write-Result; exit 1
    }

    # Locate the binary rather than assuming a layout. The shared build directory uses the Visual
    # Studio generator and puts the executable under Release/; a fresh configure in this clone picked
    # Ninja, which is single-config and puts it directly in the build directory. The first version of
    # this probe hard-coded Release/ and reported "no binary" for a build that had in fact succeeded,
    # which is the same mistake as reading the wrong channel: the artifact was there, the search was
    # not.
    $exe = $null
    foreach ($candidate in @(
        (Join-Path $CloneDir 'build-vs-llvm/Release/miko.exe'),
        (Join-Path $CloneDir 'build-vs-llvm/miko.exe'),
        (Join-Path $CloneDir 'build-vs-llvm/RelWithDebInfo/miko.exe'),
        (Join-Path $CloneDir 'build-vs-llvm/Debug/miko.exe'))) {
        if (Test-Path -LiteralPath $candidate) { $exe = $candidate; break }
    }
    if (-not $exe) {
        $found = @(Get-ChildItem -LiteralPath (Join-Path $CloneDir 'build-vs-llvm') -Recurse -Filter 'miko.exe' -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($found.Count -gt 0) { $exe = $found[0].FullName }
    }
    if (-not $exe) {
        $result.reason = "no binary anywhere under $CloneDir/build-vs-llvm"
        Write-Result; exit 1
    }
    Write-Host "t34: binary = $exe"

    # --- read both stamps, after the build
    if (Test-Path $biPath) {
        $m2 = [regex]::Match((Get-Content $biPath -Raw), '(?m)^\s*commit:\s*(\S+)')
        if ($m2.Success) { $result.buildinfoFinal = $m2.Groups[1].Value }
    } else {
        $result.buildinfoFinal = '(no BUILDINFO after build)'
    }

    $verOut = (& $exe --version 2>&1 | Out-String)
    $mv = [regex]::Match($verOut, 'commit:\s*(\S+)')
    if ($mv.Success) { $result.versionCommit = $mv.Groups[1].Value } else { $result.versionCommit = '(no commit in --version)' }

    # --- judge. Strip -dirty: it is orthogonal here, and both stamps carry it for the same reason if
    # they carry it at all.
    $biLast = ($result.buildinfoFinal -replace '-dirty$', '')
    $verLast = ($result.versionCommit -replace '-dirty$', '')
    if ($biLast -eq $result.h1 -and $verLast -eq $result.h1) { $result.outcome = 'COMPILE-TIME' }
    elseif ($biLast -eq $result.h0 -and $verLast -eq $result.h1) { $result.outcome = 'CONFIGURE-WRITE' }
    elseif ($biLast -eq $result.h0 -and $verLast -eq $result.h0) { $result.outcome = 'CONFIGURE-BOTH' }
    else { $result.outcome = 'UNEXPECTED' }

    Write-Result
    $result | ConvertTo-Json -Depth 3 | Write-Host
}
finally {
    Pop-Location
    if (-not $KeepClone) {
        Write-Host "t34: removing $CloneDir (use -KeepClone to inspect it)"
        Remove-Item $CloneDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($result.outcome -in @('COMPILE-TIME', 'CONFIGURE-WRITE', 'CONFIGURE-BOTH', 'UNEXPECTED')) { exit 0 }
exit 1
