# stdlib-diff-lane-red-test.ps1 - a real defect in a stdlib case has to reach CI as a failure.
#
# What this guards
# ----------------
# Not "stdlib-diff can detect a syntax error" - it has always been able to, and that is
# covered by the twelve real cases. What is untested is the lane: that a failing column
# travels all the way to a non-zero exit that CI would stop on, and does not arrive as
# "Skipped" with a zero status.
#
# So there are two layers of assertion here, and the second one is the reason this file
# exists:
#
#   1. the harness reports the defect      - non-zero exit, and the injected module is named
#                                            in its output
#   2. the lane propagates it              - through ctest, the test is Failed and the word
#                                            "Skipped" appears nowhere
#
# The defect is a real one: a module with a syntax error, plus a case that imports it. No
# switch, no flag that tells the harness to fail. A red test driven by a switch measures the
# switch.
#
# The trap this file had to get past first
# ----------------------------------------
# stdlib-diff builds a shadow stdlib root - a copy of the real stdlib with the fixture
# directory laid on top - and refuses to report a verdict unless the copy matches its source
# by fingerprint (the fixture overlay excluded). Two ways to break this test by accident:
#
#   injecting into core/      the copy and the source disagree, so the harness fails on the
#                             fingerprint guard, and the syntax error is never compiled. Red,
#                             for the wrong reason.
#   a shadow root without     the T18 sentinel check rejects it as "stdlib not found", and
#     core/collections.miko   the case never runs. Also red, also for the wrong reason.
#     and core/string.miko
#
# Fixtures are the one place a defect may live: they are copied in and excluded from the
# fingerprint, so the guard passes and the module is importable. Both failure modes are
# checked for explicitly below - the output must name the injected module, and must not say
# "stdlib not found".
#
#   pwsh -NoProfile -File tools/stdlib-diff-lane-red-test.ps1 -CppCompiler <miko> -SelfCompiler <miko>
#
# Exit codes: 0 the lane went red for the right reason, 1 it did not.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [Parameter(Mandatory = $true)][string]$CppCompiler,
    [Parameter(Mandatory = $true)][string]$SelfCompiler,
    [switch]$KeepScratch,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'stdlib-diff-lane-red-test.ps1 - prove a real stdlib defect reaches CI as a failure.'
    Write-Host ''
    Write-Host 'Exit codes: 0 the lane went red for the right reason, 1 it did not.'
    exit 0
}

$wrapper = Join-Path $RepoRoot 'tools/ctest-run.ps1'
$harness = Join-Path $RepoRoot 'tools/stdlib-diff.ps1'
foreach ($required in @($wrapper, $harness)) {
    if (-not (Test-Path $required)) {
        Write-Host "stdlib-diff-lane-red-test: EX_CONFIG: missing $required"
        exit 1
    }
}

$scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-sdred-' + [guid]::NewGuid().ToString('N'))
$cases = Join-Path $scratch 'cases'
$fixtures = Join-Path $cases 'fixtures'
$utf8 = New-Object System.Text.UTF8Encoding($false)

try {
    New-Item -ItemType Directory -Force -Path $fixtures | Out-Null

    # The defect. Shaped like the real fixtures in tests/stdlib/fixtures - which start with
    # `fn`, not with a `module` declaration. The first version of this file put
    # `module fixtures.broken_module` at the top and the compiler rejected line 1 with
    # "expected declaration": a real error, but not the one being described, so the red would
    # have been about fixture syntax rather than about an unclosed body.
    #
    # A function body that is never closed: the compiler cannot get past it, so there is no
    # chance of this being mistaken for a semantic disagreement.
    $brokenName = 'broken_module'
    [System.IO.File]::WriteAllText((Join-Path $fixtures "$brokenName.miko"), @'
fn oops() -> i64 {
    return 1

'@, $utf8)

    # A case that imports it and claims it will pass. The harness must disagree.
    [System.IO.File]::WriteAllText((Join-Path $cases 'broken_import.miko'), @'
module broken_import

import fixtures.broken_module

fn main() {
    println(oops())
}
'@, $utf8)
    [System.IO.File]::WriteAllText((Join-Path $cases 'broken_import.expected'), @'
kind=pass
stdout=1

'@, $utf8)

    Write-Host "stdlib-diff-lane-red-test: injected $brokenName.miko (unclosed function body)"
    Write-Host "stdlib-diff-lane-red-test: and broken_import.miko, which imports it"

    # ---- layer 1: the harness reports the defect -------------------------------
    $directOut = & pwsh -NoProfile -File $harness `
        -RepoRoot $RepoRoot -CasesDir $cases `
        -CppCompiler $CppCompiler -SelfCompiler $SelfCompiler 2>&1 | Out-String
    $directStatus = $LASTEXITCODE
    Write-Host ''
    Write-Host "stdlib-diff-lane-red-test: direct run exit=$directStatus"
    ($directOut -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 8 | ForEach-Object {
        Write-Host ('  | ' + $_.Trim())
    })

    $failures = New-Object System.Collections.Generic.List[string]
    if ($directStatus -eq 0) {
        $failures.Add('stdlib-diff exited 0 with a syntax-error module imported - the harness did not report it')
    }
    # The harness's summary names cases, not modules, so the evidence that the injected corpus
    # was actually used is that the case which failed is the one injected here. That is a
    # weaker claim than "the module was read", so the module is checked separately below.
    if ($directOut -notmatch [regex]::Escape('broken_import')) {
        $failures.Add('the injected case does not appear in the output - the corpus substitution did not take effect')
    }
    if ($directOut -match 'stdlib not found') {
        $failures.Add('the shadow root failed the T18 sentinel check, so the case never ran and the red is about the sentinel')
    }
    if ($directOut -match 'not a faithful copy') {
        $failures.Add('the shadow root failed its fingerprint guard, so the syntax error was never compiled')
    }

    # Requirement: prove the injected module is a real defect and is really being read, not
    # merely unimportable. Compile it on its own and require a diagnostic that names the file.
    # Without this, "the case failed" would be consistent with the module being absent, or with
    # the import being unresolvable, and the red would be about something other than a defect.
    $fixturePath = Join-Path $fixtures "$brokenName.miko"
    $fixtureOut = & $CppCompiler --compile --emit-ir $fixturePath -o (Join-Path $scratch 'broken.ll') 2>&1 | Out-String
    $fixtureStatus = $LASTEXITCODE
    Write-Host ''
    Write-Host "stdlib-diff-lane-red-test: the injected module compiled on its own, exit=$fixtureStatus"
    ($fixtureOut -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 4 | ForEach-Object {
        Write-Host ('  | ' + $_.Trim())
    })
    if ($fixtureStatus -eq 0) {
        $failures.Add('the injected module compiles cleanly on its own, so it is not the syntax error this test needs')
    }
    if ($fixtureOut -notmatch [regex]::Escape($brokenName)) {
        $failures.Add("the compiler's diagnostic does not name $brokenName - the module may not be the thing that failed")
    }

    # ---- layer 2: the lane propagates it ---------------------------------------
    # Registered exactly as CMakeLists registers it: through tools/ctest-run.ps1. A throwaway
    # project, because the question is what ctest does with this exit code, not what the
    # repository's build does today.
    $wrapped = $harness -replace '\\', '/'
    $repoSlash = $RepoRoot -replace '\\', '/'
    $casesSlash = $cases -replace '\\', '/'
    $cmakeLists = @"
cmake_minimum_required(VERSION 3.20)
project(miko_sd_lane_probe NONE)
enable_testing()
add_test(NAME probe_stdlib_diff
    COMMAND pwsh -NoProfile -File "$($wrapper -replace '\\','/')"
        -Script "$wrapped"
        -Next "fix the case, or fix the module it imports"
        -RepoRoot "$repoSlash"
        -CasesDir "$casesSlash"
        -CppCompiler "$($CppCompiler -replace '\\','/')"
        -SelfCompiler "$($SelfCompiler -replace '\\','/')"
)
"@
    [System.IO.File]::WriteAllText((Join-Path $scratch 'CMakeLists.txt'), $cmakeLists, $utf8)

    $build = Join-Path $scratch 'build'
    $null = & cmake -S $scratch -B $build 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'stdlib-diff-lane-red-test: the probe project could not be configured'
        exit 1
    }

    # -C Release: without it a multi-config generator marks tests NOT_AVAILABLE and the run
    # reports "no tests", which is the zero that means "I did not ask correctly".
    $laneOut = & ctest --test-dir $build -C Release --output-on-failure 2>&1 | Out-String
    $laneStatus = $LASTEXITCODE
    Write-Host ''
    Write-Host "stdlib-diff-lane-red-test: lane exit=$laneStatus"
    ($laneOut -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 8 | ForEach-Object {
        Write-Host ('  | ' + $_.Trim())
    })

    if ($laneStatus -eq 0) {
        $failures.Add('ctest exited 0 - the lane did not propagate the failure')
    }
    if ($laneOut -match 'Skipped') {
        $failures.Add('ctest said "Skipped" - the failure was rendered as a skip')
    }
    if ($laneOut -notmatch 'Failed') {
        $failures.Add('ctest did not report Failed - the failure may not have run at all')
    }

    if ($failures.Count -gt 0) {
        foreach ($failure in $failures) { Write-Host "stdlib-diff-lane-red-test: FAILED: $failure" }
        exit 1
    }

    Write-Host ''
    Write-Host 'stdlib-diff-lane-red-test: a real stdlib defect reaches the lane as a failure, and the red is about the defect'
    exit 0
} finally {
    if ($KeepScratch) {
        Write-Host "stdlib-diff-lane-red-test: kept $scratch"
    } else {
        Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
    }
}
