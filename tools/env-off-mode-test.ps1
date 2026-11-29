# env-off-mode-test.ps1 - prove that removing the environment is detectable.
#
# Get-MikoEnv has three modes, and the third one exists for a reason worth testing:
#
#   auto     bootstrap what can be bootstrapped, then prove it with a positive control
#   require  diagnose only, never bootstrap - CI uses this so a failure is a property of the image
#   off      strip the SDK/CRT variables, so "no environment" is reproducible on a machine that
#            has one
#
# A gate that can only be observed passing has not been shown to be able to fail. Every other test
# in this project asserts that some check goes red, and the environment check is no different - but
# it is harder, because a machine with Visual Studio installed is always ready. `off` makes the
# unready state reachable on purpose, and this test asserts the result.
#
# What it protects specifically: run-in-vs-env.ps1 must exit 78 when the environment is unready
# rather than running the target anyway. If `off` silently had no effect, the wrapper would proceed
# under a working environment and report success - and every future claim that "the unready path
# works" would be based on a mode that did nothing.
#
# The assertion is on the exit code and on the message, because 78 with no explanation is nearly as
# unusable as a pass.
#
#   pwsh -NoProfile -File tools/env-off-mode-test.ps1 [-RepoRoot .]
#
# Exit codes: 0 the unready state is reachable and reported, 1 it is not.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'env-off-mode-test.ps1 - prove that Get-MikoEnv -Mode off produces a detectable unready state.'
    Write-Host ''
    Write-Host 'Exit codes: 0 the unready state is reachable and reported, 1 it is not.'
    exit 0
}

$root = (Resolve-Path -LiteralPath $RepoRoot).Path
$lib = Join-Path $PSScriptRoot 'lib/miko-env.ps1'
if (-not (Test-Path -LiteralPath $lib)) {
    Write-Host "env-off-mode-test: EX_CONFIG: no environment helper at $lib"
    exit 1
}
. $lib

$failures = New-Object System.Collections.Generic.List[string]

# NOT -SkipControl. The control probe is what notices a stripped environment: with the SDK
# variables removed, clang cannot compile the probe, and that failure is the evidence. My first
# version of this test passed -SkipControl and then asserted the mode had no effect - the test was
# wrong, not the mode. Skipping the detector and concluding there is nothing to detect is exactly
# the shape this suite exists to catch, so it is written down here rather than quietly fixed.
$off = Get-MikoEnv -RepoRoot $root -Mode 'off'

# The point of `off` is that the state it produces is not Ready. If it comes back Ready, the mode
# did nothing and every claim about the unready path is unfounded.
if ($off.Mode -eq 'Ready') {
    $failures.Add('Get-MikoEnv -Mode off reported Ready, so stripping the SDK variables has no effect')
} else {
    Write-Host '  ok: -Mode off produces an Unready state'
}

# A failure with no explanation costs the reader more than it cost to write. Every problem must
# carry a Fix, because "the environment is not ready" is not actionable on its own.
$problemsWithoutFix = @($off.Problems | Where-Object { -not $_.Fix })
if ($off.Problems.Count -eq 0) {
    $failures.Add('-Mode off was Unready but reported no problems, so nothing says what is missing')
} elseif ($problemsWithoutFix.Count -gt 0) {
    foreach ($problem in $problemsWithoutFix) {
        $failures.Add("-Mode off reported a problem with no fix: $($problem.Detail)")
    }
} else {
    Write-Host ("  ok: {0} problem(s) reported, each with a fix" -f $off.Problems.Count)
}

# The wrapper must refuse to run the target. Proven against a target that would leave a marker, so
# "did it run?" is answered by the filesystem and not by reading the wrapper's intent.
$scratch = Join-Path $root ('out/env-off-probe/' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $scratch | Out-Null
$marker = Join-Path $scratch 'target-ran.txt'
$target = Join-Path $scratch 'target.ps1'
$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($target,
    ('[System.IO.File]::WriteAllText("' + $marker.Replace('\', '\\') + '", "ran")' + [char]10 + 'exit 0' + [char]10), $utf8)

try {
    $output = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'run-in-vs-env.ps1') `
        -Target $target -RepoRoot $root -Mode off 2>&1 | Out-String
    $status = $LASTEXITCODE

    if ($status -ne 78) {
        $failures.Add("-Mode off through the wrapper exited $status instead of 78")
    } else {
        Write-Host '  ok: the wrapper exits 78 when the environment is unready'
    }
    if ($output -notmatch 'ENV_UNREADY') {
        $failures.Add('the wrapper did not say ENV_UNREADY, so the failure does not name itself')
    } else {
        Write-Host '  ok: the failure names itself as ENV_UNREADY'
    }
    # THE ASSERTION THAT CARRIES THE WHOLE TEST. The other four - Unready produced, problems carry
    # fixes, exit 78, ENV_UNREADY named - can all be satisfied by an implementation that prints a
    # correct refusal and then runs the target anyway. Four green and one red, and only the red one
    # is worth anything: it is answered by the filesystem rather than by reading the wrapper's
    # intent. A wrapper saying it refused is not a wrapper that refused.
    if (Test-Path -LiteralPath $marker) {
        $failures.Add('the target ran despite the environment being unready - the wrapper reports but does not refuse')
    } else {
        Write-Host '  ok: the target did not run, so the wrapper refuses rather than warns'
    }
} finally {
    Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
}

if ($failures.Count -gt 0) {
    Write-Host ''
    foreach ($failure in $failures) { Write-Host "env-off-mode-test: FAILED: $failure" }
    exit 1
}
Write-Host ''
Write-Host 'env-off-mode-test: the unready state is reachable, named, and refuses to run anything'
exit 0
