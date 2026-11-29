# link-script-print-cc-test.ps1 - the link script must answer --print-cc.
#
# The defect this exists for
# --------------------------
# src/main.cpp calls `miko-link --print-cc` so `miko doctor` can report the compiler the script would
# actually use, instead of reimplementing the search order and drifting from it. The caller was
# committed; the implementation in dist/miko-link.bat and .sh was not. HEAD was therefore broken and
# nothing noticed, because a dirty working tree contains both halves and every reading here was
# taken in the working tree:
#
#   committed dist/miko-link.bat --print-cc  ->  clang: error: unknown argument: '--print-cc'  (exit 1)
#   working tree, same command               ->  C:\Program Files\LLVM\bin\clang.exe            (exit 0)
#
# The committed script does not recognise the flag, falls through to the link path, and hands it to
# clang as an input argument.
#
# The existing doctor test asserts the clang command-line linker parser. --print-cc reaches the link
# script by a different route, and nothing asserted that the script answers it. The half that
# shipped was the half that was tested.
#
# So this asserts the contract the caller depends on, from the side the caller depends on: run the
# script with the flag, and require a non-empty compiler path on stdout with exit 0. It is a
# contract between a committed C++ caller and a committed shell script, and neither side can be left
# behind again without this going red.
#
#   pwsh -NoProfile -File tools/link-script-print-cc-test.ps1 [-RepoRoot .]
#
# Exit codes: 0 both scripts answer, 1 one does not. Not 78: no environment is needed to ask a
# script what it would run, and pretending otherwise would let this test skip itself.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'link-script-print-cc-test.ps1 - assert dist/miko-link.* answer --print-cc.'
    Write-Host ''
    Write-Host 'Exit codes: 0 both scripts answer, 1 one does not.'
    exit 0
}

$root = (Resolve-Path -LiteralPath $RepoRoot).Path
$failures = New-Object System.Collections.Generic.List[string]

# Only the script for this platform is exercised. The other one is committed alongside and would rot
# the same way, but running a .sh on Windows needs a shell this test should not assume - and a test
# that skips itself on a missing interpreter reports green about nothing.
if ($env:OS -eq 'Windows_NT') {
    $script = Join-Path $root 'dist/miko-link.bat'
    if (-not (Test-Path -LiteralPath $script)) {
        Write-Host "link-script-print-cc-test: EX_CONFIG: no $script"
        exit 1
    }
    $output = & cmd /c "`"$script`" --print-cc" 2>&1 | Out-String
    $status = $LASTEXITCODE
    $asked = 'dist/miko-link.bat'
} else {
    $script = Join-Path $root 'dist/miko-link.sh'
    if (-not (Test-Path -LiteralPath $script)) {
        Write-Host "link-script-print-cc-test: EX_CONFIG: no $script"
        exit 1
    }
    $output = & sh $script --print-cc 2>&1 | Out-String
    $status = $LASTEXITCODE
    $asked = 'dist/miko-link.sh'
}

$answer = ($output -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
if ($answer) { $answer = $answer.Trim() }

# Exit 0 and something that is not an error message. The specific failure seen when this was broken
# was clang complaining about the flag, so a non-zero exit or clang's own words are both red.
if ($status -ne 0) {
    $failures.Add("$asked --print-cc exited $status instead of 0; it does not recognise the flag")
} elseif (-not $answer) {
    $failures.Add("$asked --print-cc printed nothing, so miko doctor would report an empty compiler")
} elseif ($output -match 'unknown argument|error:|usage:') {
    $failures.Add("$asked --print-cc fell through to the link path: $answer")
} else {
    Write-Host "  ok: $asked --print-cc answered '$answer'"
}

if ($failures.Count -gt 0) {
    Write-Host ''
    foreach ($failure in $failures) { Write-Host "link-script-print-cc-test: FAILED: $failure" }
    Write-Host '  the caller src/main.cpp:1330 already invokes this flag, so HEAD cannot be shipped without it'
    exit 1
}

Write-Host ''
Write-Host 'link-script-print-cc-test: the link script answers --print-cc, so miko doctor has a compiler to report'
exit 0
