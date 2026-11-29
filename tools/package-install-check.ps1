# package-install-check.ps1 - install into a scratch prefix, then assert the layout.
#
# package-check.ps1 answers "is this install prefix complete and self-consistent". It needs a
# prefix to look at, and asking a human (or a CI step) to produce one first is how a test
# ends up not running. This wrapper produces the prefix itself, so the ctest entry is
# self-contained: give it a build tree, it installs and checks in one step.
#
#   pwsh -NoProfile -File tools/package-install-check.ps1 -BuildDir <build> [-Config Release]
#
# Exit codes: 0 the installed layout is correct, 1 it is not or the install step failed.
#
# No 78. ctest renders 78 as "Skipped" and returns 0, so a prerequisite that is missing
# would leave this green having measured nothing. When the install step fails, the message
# names the command that failed; leaving this test out is done on the command line
# (ctest -LE packaging), where the log records it.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [Parameter(Mandatory = $true)][string]$BuildDir,
    [string]$Config = 'Release',
    [switch]$KeepPrefix,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'package-install-check.ps1 - cmake --install into a scratch prefix, then package-check.'
    Write-Host ''
    Write-Host 'Exit codes: 0 layout correct, 1 incorrect or the install step failed.'
    exit 0
}

if (-not (Test-Path $BuildDir)) {
    Write-Host "package-install-check: EX_CONFIG: no build directory at $BuildDir"
    Write-Host '  configure and build first: cmake -S . -B <build> && cmake --build <build> --target miko'
    exit 1
}

$prefix = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-install-' + [guid]::NewGuid().ToString('N'))
$check = Join-Path $RepoRoot 'tools/package-check.ps1'
if (-not (Test-Path $check)) {
    Write-Host "package-install-check: EX_CONFIG: package-check.ps1 not found at $check"
    exit 1
}

try {
    # The install step is run first and its exit code is kept separate from the check's,
    # because "the install failed" and "the installed layout is wrong" need different
    # fixes and a merged exit code cannot tell them apart.
    Write-Host "package-install-check: installing into $prefix"
    $installOutput = & cmake --install $BuildDir --config $Config --prefix $prefix 2>&1 | Out-String
    $installStatus = $LASTEXITCODE
    if ($installStatus -ne 0) {
        Write-Host $installOutput
        Write-Host "package-install-check: FAILED: cmake --install exited $installStatus"
        Write-Host "  the command was: cmake --install $BuildDir --config $Config --prefix $prefix"
        exit 1
    }

    & pwsh -NoProfile -File $check -Prefix $prefix
    $checkStatus = $LASTEXITCODE
    if ($checkStatus -ne 0) {
        Write-Host "package-install-check: package-check.ps1 reported exit $checkStatus"
        exit 1
    }
    Write-Host 'package-install-check: installed layout is complete and self-consistent'
    exit 0
} finally {
    if (-not $KeepPrefix) {
        Remove-Item -Recurse -Force $prefix -ErrorAction SilentlyContinue
    } else {
        Write-Host "package-install-check: kept the prefix at $prefix"
    }
}
