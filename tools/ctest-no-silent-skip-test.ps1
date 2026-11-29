# ctest-no-silent-skip-test.ps1 - prove that ENV_UNREADY reaches ctest as a failure.
#
# The defect this guards is old and specific: ctest renders exit 78 as "Skipped" and returns
# 0, so a harness that could not run becomes a green test that measured nothing. The fix was
# tools/ctest-run.ps1, which keeps the harness's 78 and hands ctest an exit 1 with
# "ENV_UNREADY:" and "next:" still in the output.
#
# A fix for a silent-green defect needs its own proof, or the replacement state is just
# another unverified claim. So this builds a throwaway CMake project - no compiler, no
# repository build - registers one test through the wrapper around a script that exits 78,
# runs ctest, and requires:
#
#   1. ctest reports the test as Failed, not Skipped
#   2. the word "Skipped" does not appear in ctest's output
#   3. the output contains "ENV_UNREADY:" and the reason the harness gave
#   4. the output contains "next:" with an actionable command
#   5. ctest's exit code is non-zero
#
# All five, because each corresponds to a different way this can rot: the property coming
# back, the wrapper swallowing the reason, the next step being dropped, or ctest returning 0
# while printing a failure.
#
#   pwsh -NoProfile -File tools/ctest-no-silent-skip-test.ps1
#
# Exit codes: 0 every assertion held, 1 one did not, 1 also if the scratch project could not
# be configured. No 78: this is the test about 78 handling and it must not use the mechanism
# it is testing.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Generator = '',
    [switch]$KeepScratch,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'ctest-no-silent-skip-test.ps1 - assert exit 78 does not reach ctest as a skip.'
    Write-Host ''
    Write-Host 'Exit codes: 0 all assertions held, 1 one did not.'
    exit 0
}

$wrapper = Join-Path $RepoRoot 'tools/ctest-run.ps1'
if (-not (Test-Path $wrapper)) {
    Write-Host "ctest-no-silent-skip-test: EX_CONFIG: no wrapper at $wrapper"
    exit 1
}

$scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-noskip-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $scratch | Out-Null

try {
    # A harness stand-in that exits 78 with a recognisable reason, in the shape the real
    # harnesses use ("name: ENV_UNREADY(CODE): reason").
    $reason = 'the self-hosted compiler was not found (dist/miko.exe)'
    [System.IO.File]::WriteAllText((Join-Path $scratch 'env78.ps1'),
        "Write-Host 'stand-in: ENV_UNREADY(NO_COMPILER): $reason'`nexit 78`n",
        (New-Object System.Text.UTF8Encoding($false)))

    $cmakeLists = @"
cmake_minimum_required(VERSION 3.20)
project(miko_no_skip_probe NONE)
enable_testing()
add_test(NAME probe_env_unready
    COMMAND pwsh -NoProfile -File "$($wrapper -replace '\\','/')"
        -Script "$($scratch -replace '\\','/')/env78.ps1"
        -Next "build the self-hosted compiler: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot ."
)
"@
    [System.IO.File]::WriteAllText((Join-Path $scratch 'CMakeLists.txt'), $cmakeLists,
        (New-Object System.Text.UTF8Encoding($false)))

    $build = Join-Path $scratch 'build'
    $configureArgs = @('-S', $scratch, '-B', $build)
    if ($Generator) { $configureArgs += @('-G', $Generator) }
    $configureOutput = & cmake @configureArgs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host $configureOutput
        Write-Host "ctest-no-silent-skip-test: the scratch project could not be configured (exit $LASTEXITCODE)"
        exit 1
    }

    # -C Release because a multi-config generator marks tests NOT_AVAILABLE without it, and a
    # label or name filter then matches nothing: "0 ran" would mean "I did not ask correctly",
    # not "nothing was registered".
    $output = & ctest --test-dir $build -C Release --output-on-failure 2>&1 | Out-String
    $status = $LASTEXITCODE
    Write-Host $output

    $failures = New-Object System.Collections.Generic.List[string]

    if ($status -eq 0) {
        $failures.Add("ctest exited 0 - a harness that could not run must not return success")
    }
    if ($output -match 'Skipped') {
        $failures.Add('ctest said "Skipped" - the silent-green rendering is back')
    }
    if ($output -notmatch 'Failed') {
        $failures.Add('ctest did not report Failed - the test may not have run at all')
    }
    if ($output -notmatch 'ENV_UNREADY:') {
        $failures.Add('the wrapper did not report "ENV_UNREADY:" - the reason was swallowed')
    }
    if ($output -notmatch [regex]::Escape($reason)) {
        $failures.Add("the harness's own reason did not survive ('$reason')")
    }
    if ($output -notmatch 'next:') {
        $failures.Add('no "next:" line - a failure without a next step costs the reader more than it saved')
    }
    if ($output -notmatch 'rebuild-stage0\.ps1') {
        $failures.Add('the "next:" line did not carry the command to run')
    }

    if ($failures.Count -gt 0) {
        foreach ($failure in $failures) { Write-Host "ctest-no-silent-skip-test: FAILED: $failure" }
        exit 1
    }

    Write-Host ''
    Write-Host 'ctest-no-silent-skip-test: exit 78 reaches ctest as a failure carrying its reason'
    exit 0
} finally {
    if ($KeepScratch) {
        Write-Host "ctest-no-silent-skip-test: kept $scratch"
    } else {
        Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
    }
}
