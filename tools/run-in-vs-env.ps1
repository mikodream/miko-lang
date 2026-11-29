# run-in-vs-env.ps1 - run a harness with a C toolchain that can actually find its headers.
#
# Why this file is tracked
# ------------------------
# The setup it performs used to exist only as out/run-in-vs-env.cmd on one machine. An environment
# preparation that lives on one disk makes every reading taken under it irreproducible, and this
# round's entire class of comparability problems has the same root: the environment was never
# versioned alongside the measurement.
#
# What it fixes, measured
# -----------------------
# In a bare shell on this host, clang cannot find stdio.h:
#
#   clang -c probe.c                  -> exit 1, "fatal error: 'stdio.h' file not found"
#   run-in-vs-env.ps1 ... clang -c    -> exit 0, object written
#
# Two things are needed together, which is why one wrapper does both:
#
#   vcvars64.bat   puts the Windows SDK's INCLUDE/LIB on the environment, which the LLVM official
#                  installer relies on. dist/miko-link.bat documents the same constraint: LLVM's
#                  installer needs the Windows SDK present, while llvm-mingw carries its own
#                  headers and does not.
#   TMP/TEMP       give the clang that miko.exe spawns a temp directory it can create files in.
#                  Without it the link fails with "unable to make temporary file: permission
#                  denied" - and the intermediate .ll fails the same way.
#
# POSIX degenerates rather than being special-cased
# -------------------------------------------------
# On Linux and macOS there is no vcvars and nothing to prepare: the C library headers live in the
# compiler's standard search path, so a bare shell already works. The wrapper therefore reduces to
# "run the command", which is what the POSIX branch below says and does. It is written as a
# degeneration, not as "Linux is unsupported", because the first wording invites someone to add a
# skip and the second is simply false.
#
# Failing loudly
# --------------
# If the environment cannot be prepared on Windows, this exits 78 and says so. It never silently
# runs the target without the setup: that would turn "the wrapper did not take effect" into
# "the measurement proceeded under the wrong environment", which is the failure mode this whole
# file exists to prevent.
#
#   pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/bench.ps1 ``
#        -RepoRoot . -Compiler build/Release/miko.exe -SkipRatio -SkipTiming
#
# Exit codes: the target's own exit code; 78 when the environment could not be prepared.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Target,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # Optional explicit override, mainly for a second Visual Studio installation.
    [string]$VcVars = '',
    [switch]$Help,
    # Everything else goes to the target script unchanged, so callers do not have to know
    # which of the target's parameters this wrapper has an opinion about (none of them).
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'run-in-vs-env.ps1 - prepare a C toolchain environment, then run a harness in it.'
    Write-Host ''
    Write-Host '  -Target <script>   the PowerShell script to run'
    Write-Host '  -RepoRoot <path>   repository root (default: parent of this script)'
    Write-Host '  -VcVars <path>     override the detected vcvars64.bat'
    Write-Host ''
    Write-Host 'Windows: calls vcvars64.bat and redirects TMP/TEMP into the checkout.'
    Write-Host 'POSIX:   nothing to prepare - the C library headers are already in the search path.'
    Write-Host 'Exit codes: the target''s own; 78 if the environment could not be prepared.'
    exit 0
}

if (-not (Test-Path -LiteralPath $Target)) {
    Write-Host "run-in-vs-env: EX_CONFIG: no such target script: $Target"
    exit 1
}
$targetPath = (Resolve-Path -LiteralPath $Target).Path
$rootPath = (Resolve-Path -LiteralPath $RepoRoot).Path

# Arguments are rebuilt as an explicit array so that a value containing spaces survives. The
# earlier hand-built command strings lost exactly that, and a harness silently receiving fewer
# arguments looks like a harness with a default it never had.
$targetArgs = @('-NoProfile', '-File', $targetPath) + $Rest

$isWindowsHost = $true
if ($PSVersionTable.PSVersion.Major -ge 6) {
    $isWindowsHost = $IsWindows
} else {
    $isWindowsHost = ($env:OS -eq 'Windows_NT')
}

if (-not $isWindowsHost) {
    # Degenerate case, stated rather than skipped: glibc/macOS headers are in the default search
    # path, so the correct preparation is none. The target still runs, and its exit code stands.
    & pwsh @targetArgs
    exit $LASTEXITCODE
}

# ---- locate vcvars64.bat -------------------------------------------------------
# Explicit override first, then vswhere, then the layouts Visual Studio installs into. A hardcoded
# path alone would tie this to one machine, which is the mistake this file is undoing.
$candidates = New-Object System.Collections.Generic.List[string]
if ($VcVars) { $candidates.Add($VcVars) }

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (Test-Path -LiteralPath $vswhere) {
    $installPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null
    if ($installPath) {
        $candidates.Add((Join-Path $installPath.Trim() 'VC/Auxiliary/Build/vcvars64.bat'))
    }
}
foreach ($edition in @('Enterprise', 'Professional', 'Community', 'BuildTools')) {
    foreach ($year in @('18', '17', '16')) {
        $candidates.Add((Join-Path $env:ProgramFiles "Microsoft Visual Studio/$year/$edition/VC/Auxiliary/Build/vcvars64.bat"))
    }
}

$vcvarsPath = $null
foreach ($candidate in $candidates) {
    if ($candidate -and (Test-Path -LiteralPath $candidate)) { $vcvarsPath = $candidate; break }
}

if (-not $vcvarsPath) {
    Write-Host 'run-in-vs-env: ENV_UNREADY: no vcvars64.bat found, so the C toolchain cannot see the Windows SDK headers.'
    Write-Host '  Without it clang fails with "fatal error: ''stdio.h'' file not found" and the native'
    Write-Host '  build cannot run. This is an environment fact, not a problem with the harness.'
    Write-Host '  Fix: install the Visual Studio C++ build tools, point MIKO_CC at an llvm-mingw clang'
    Write-Host '  (which carries its own headers), or pass -VcVars <path>.'
    Write-Host '  Looked at:'
    foreach ($candidate in $candidates) { if ($candidate) { Write-Host "    $candidate" } }
    exit 78
}

# A temp directory inside the checkout: a spawned program cannot write outside it here, measured.
$tempDir = Join-Path $rootPath 'out/tmp-env'
New-Item -ItemType Directory -Force -Path $tempDir | Out-Null

# ---- run under the environment --------------------------------------------------
# cmd /c rather than setting this process's environment: vcvars64.bat is a batch file that mutates
# the environment of its own shell, so it has to be called from one. The exit code is carried out
# explicitly because `exit /b` inside cmd does not survive the pipe back into PowerShell.
function Quote-CmdArgument([string]$Value) {
    if ($Value -match '[\s"&|<>^]') { return '"' + ($Value -replace '"', '\"') + '"' }
    return $Value
}

$inner = @('pwsh') + $targetArgs | ForEach-Object { Quote-CmdArgument $_ }
$command = 'call ' + (Quote-CmdArgument $vcvarsPath) + ' >nul 2>&1' +
    ' && set "TMP=' + $tempDir + '"' +
    ' && set "TEMP=' + $tempDir + '"' +
    ' && ' + ($inner -join ' ') +
    ' & exit /b %ERRORLEVEL%'

& cmd /c $command
$status = $LASTEXITCODE
if ($status -eq 9009) {
    # cmd's "command not found". Reported as an environment problem, because that is what it is.
    Write-Host "run-in-vs-env: ENV_UNREADY: cmd could not start the harness under $vcvarsPath"
    exit 78
}
exit $status
