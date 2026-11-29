# bootstrap-classification-test.ps1 - the classification order in bootstrap.ps1 is load
# bearing, and this is what keeps it that way.
#
# The rule: a .reject marker means the case is a compile-time negative, so bootstrap's
# ladder never runs it. Bootstrap only compiles positive cases and compares output; a
# program the compiler is supposed to refuse cannot pass that check.
#
# The defect this test guards: bootstrap used to ask "is there a .expected" first, and
# only looked for .reject when the answer was no. So the classification depended on which
# files happened to sit beside a case, not on what the case is. Nothing used to give a
# .reject case an .expected as well, so the rule held by coincidence. A case that declares
# its engine boundary with [backends=...] needs both files, and under the old order it
# fell through to the marker parser, matched engine 'self', joined the positive cases, and
# was compiled - a negative case run as a positive one, which cannot pass.
#
# Two states are asserted, because one of them is not enough:
#
#   1. current order  -> the fixture case is EXCLUDED, and the ladder is green.
#   2. old order      -> the same fixture makes bootstrap RED.
#
# Without state 2 this test would pass for any number of reasons; with it, the test is
# tied to this defect specifically. State 2 runs a patched copy of the tools directory in
# a temporary location, so the real bootstrap.ps1 is never modified.
#
#   pwsh -NoProfile -File tools/bootstrap-classification-test.ps1
#   pwsh -NoProfile -File tools/bootstrap-classification-test.ps1 -KeepFixture
#
# Exit codes: 0 both states as expected, 1 a check failed OR the fixture could not be built.
#
# No 78: ctest shows it as "Skipped" and exits 0, a green run over zero measurements, and
# that rendering is why this project spent several rounds removing 78 from difftest and
# dwarfcheck. A missing start compiler is a failure that names the step to run; leaving
# this test out is done on the command line (ctest -LE harness-selftest).

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$StartCompiler = '',
    [switch]$KeepFixture,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'bootstrap-classification-test.ps1 - assert a .reject case never enters the ladder.'
    Write-Host ''
    Write-Host 'Builds a scratch corpus holding one positive case and one compile-time negative'
    Write-Host 'that also carries a [backends=self] expectation, then checks that bootstrap'
    Write-Host 'excludes the negative (current order) and goes red if the old order returns.'
    Write-Host ''
    Write-Host 'Exit codes: 0 ok, 1 failed or could not run.'
    exit 0
}

# The ladder needs a compiler that understands --self, which is the self-hosted binary.
# The C++ front end does not implement it, and passing it produces "unknown option:
# --self" from a code path that looks unrelated to this test.
if (-not $StartCompiler) {
    $candidates = @('dist/miko.exe', 'dist/miko') | ForEach-Object { Join-Path $RepoRoot $_ }
    $StartCompiler = ($candidates | Where-Object { Test-Path $_ } | Select-Object -First 1)
}
if (-not $StartCompiler -or -not (Test-Path $StartCompiler)) {
    Write-Host 'bootstrap-classification-test: EX_CONFIG: no dist/miko found to test.'
    Write-Host '  build it first: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot .'
    exit 1
}

$fixture = Join-Path $RepoRoot 'out/bt-classification-fixture'
if (Test-Path $fixture) { Remove-Item -Recurse -Force $fixture }
New-Item -ItemType Directory -Force -Path (Join-Path $fixture 'tests/diff') | Out-Null

# The scratch root needs the rest of the tree, but only to be findable. Junctions keep it
# a directory listing rather than a copy, so the fixture cannot go stale against the repo.
foreach ($entry in 'dist', 'runtime', 'stdlib', 'compiler', 'tools', 'src', 'cmake') {
    $target = Join-Path $RepoRoot $entry
    if (Test-Path $target) {
        New-Item -ItemType Junction -Path (Join-Path $fixture $entry) -Target $target | Out-Null
    }
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
$diff = Join-Path $fixture 'tests/diff'

# A positive case, so the ladder has something it can legitimately pass. Without it a red
# result could be blamed on an empty run instead of on the classification.
[System.IO.File]::WriteAllText((Join-Path $diff '01_hello.miko'),
    "fn main() {`n    print(`"hello`");`n}`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $diff '01_hello.expected'), "hello`n", $utf8)

# The case under test: a compile-time negative that also declares its engine boundary.
# The .miko body is a program the compiler refuses - a const assignment - so if it ever
# reaches the ladder the ladder reports it as wrong rather than passing by accident.
[System.IO.File]::WriteAllText((Join-Path $diff '99_negative_with_expected.miko'),
    "fn main() {`n    const x = 1;`n    x = 2;`n    print(`"unreachable`");`n}`n", $utf8)
[System.IO.File]::WriteAllText((Join-Path $diff '99_negative_with_expected.reject'), '', $utf8)
[System.IO.File]::WriteAllText((Join-Path $diff '99_negative_with_expected.expected'),
    "[backends=self]`n", $utf8)

$failures = New-Object System.Collections.Generic.List[string]

function Invoke-Bootstrap {
    param([string]$Script, [string]$RepoRootPath)
    $arguments = @(
        '-NoProfile', '-File', $Script,
        '-RepoRoot', $RepoRootPath,
        '-StartCompiler', $StartCompiler,
        '-Generations', '2',
        '-AllowUnconvergedProbe',
        '-NoLedger',
        '-NoRebuild'
    )
    $text = & pwsh @arguments 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $text }
}

try {
    # ---- state 1: the current order excludes the negative ------------------------
    Write-Host 'bootstrap-classification-test: state 1 - current order must exclude the negative'
    $result = Invoke-Bootstrap -Script (Join-Path $PSScriptRoot 'bootstrap.ps1') -RepoRootPath $fixture

    if ($result.ExitCode -ne 0) {
        $failures.Add("state 1: bootstrap exited $($result.ExitCode); the negative case should be excluded and the ladder green")
        ($result.Text -split "`n" | Where-Object { $_ -match 'FAILED|wrong|cases \(' } | Select-Object -First 4) |
            ForEach-Object { Write-Host "    $($_.Trim())" }
    } else {
        # The count is the assertion, not the exit code. Green alone is also what an
        # empty corpus produces; "1 compile-time negatives excluded" is what says the
        # negative was seen and classified rather than missed.
        if ($result.Text -notmatch '1 compile-time negatives excluded') {
            $failures.Add('state 1: the report does not say one compile-time negative was excluded')
        }
        if ($result.Text -notmatch '1/1 cases') {
            $failures.Add('state 1: expected 1/1 cases checked (one positive, one excluded)')
        }
        Write-Host '  excluded, ladder green'
    }

    # ---- state 2: the old order must go red -------------------------------------
    #
    # A patched copy of tools/ is used so the real script is never edited. The patch makes
    # the .reject guard inert, which for a case that has both files is exactly the old
    # behaviour: the .expected branch wins and the case joins the positive list.
    Write-Host 'bootstrap-classification-test: state 2 - the old order must make this fixture red'
    $patchedTools = Join-Path $fixture 'tools-oldorder'
    Copy-Item -Recurse -Force (Join-Path $PSScriptRoot '.') $patchedTools
    $patchedScript = Join-Path $patchedTools 'bootstrap.ps1'
    $text = [System.IO.File]::ReadAllText($patchedScript)
    $needle = "        if (Test-Path ([System.IO.Path]::ChangeExtension(`$file.FullName, '.reject'))) {"
    if (-not $text.Contains($needle)) {
        $failures.Add('state 2: could not find the .reject guard to disable; this test needs updating alongside bootstrap.ps1')
    } else {
        [System.IO.File]::WriteAllText($patchedScript, $text.Replace($needle, '        if ($false) {'),
            (New-Object System.Text.UTF8Encoding($false)))
        $oldResult = Invoke-Bootstrap -Script $patchedScript -RepoRootPath $fixture
        if ($oldResult.ExitCode -eq 0) {
            $failures.Add('state 2: with the .reject guard disabled bootstrap still passed, so this test does not guard the classification order')
        } else {
            Write-Host "  red as required (exit $($oldResult.ExitCode))"
        }
    }
} finally {
    if (-not $KeepFixture -and (Test-Path $fixture)) {
        Remove-Item -Recurse -Force $fixture -ErrorAction SilentlyContinue
    }
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "bootstrap-classification-test: FAILED: $failure" }
    Write-Host "bootstrap-classification-test: $($failures.Count) problem(s)"
    exit 1
}
Write-Host 'bootstrap-classification-test: both states correct - negative excluded now, red under the old order'
exit 0
