# passthrough-args-test.ps1 - prove the wrapper does not eat the arguments it forwards.
#
# The defect this exists for
# --------------------------
# run-in-vs-env.ps1 declares -RepoRoot, so PowerShell binds it to the wrapper and the target never
# sees it. The target then falls back to its own default, which is usually the right value - so
# nothing looks wrong. Naming a *different* repository root is exactly the case where the two
# differ, and no test that merely checks "it works" can notice, because "it works" is what the
# default produces.
#
# That is the general shape: an argument silently dropped produces a confident answer about a tree
# the caller did not name. Discipline 9 says evidence is only valid for the tree it was measured on;
# this is the input side of the same rule - you thought you specified it and you did not.
#
# So the target here reports what it actually received, and the test compares that to what was sent.
# Every argument is checked, not just -RepoRoot, because the next one to be eaten will be whichever
# the wrapper grows a parameter for.
#
#   pwsh -NoProfile -File tools/passthrough-args-test.ps1 [-RepoRoot .]
#
# Exit codes: 0 every argument arrived, 1 one did not, 78 environment not ready.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Help,
    [switch]$KeepScratch
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'passthrough-args-test.ps1 - prove run-in-vs-env.ps1 forwards its arguments unaltered.'
    Write-Host ''
    Write-Host 'Exit codes: 0 every argument arrived, 1 one did not, 78 environment not ready.'
    exit 0
}

$root = (Resolve-Path -LiteralPath $RepoRoot).Path
$wrapper = Join-Path $PSScriptRoot 'run-in-vs-env.ps1'
if (-not (Test-Path -LiteralPath $wrapper)) {
    Write-Host "passthrough-args-test: EX_CONFIG: no wrapper at $wrapper"
    exit 1
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
$failures = New-Object System.Collections.Generic.List[string]
$nl = [char]10

$scratch = Join-Path $root ('out/passthrough-args/' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $scratch | Out-Null
$report = Join-Path $scratch 'received.txt'

# The target declares the same parameter names the real harnesses declare, and writes down what it
# got. PowerShell binds case-insensitively and by name, so a value that never arrived shows up as
# the parameter default - which is the whole point: the test can tell "not sent" from "sent and
# received" only if the default differs from the value sent.
$target = Join-Path $scratch 'echo-target.ps1'
$body = @(
    'param(',
    '    [string]$RepoRoot = ''DEFAULT-REPOROOT'',',
    '    [string]$CppCompiler = ''DEFAULT-CPP'',',
    '    [string]$SelfCompiler = ''DEFAULT-SELF'',',
    '    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest',
    ')',
    '$lines = @(',
    '    "RepoRoot=$RepoRoot"',
    '    "CppCompiler=$CppCompiler"',
    '    "SelfCompiler=$SelfCompiler"',
    '    "Rest=" + ($Rest -join " ")',
    ')',
    "[System.IO.File]::WriteAllLines('$($report.Replace('\','\\'))', `$lines)",
    'exit 0'
) -join $nl
[System.IO.File]::WriteAllText($target, $body, $utf8)

# A second checkout-shaped directory, so "the caller named a different root" is distinguishable from
# "the caller named the default". Using the real root would make the assertion pass on the default.
# A second checkout-shaped root that actually works. It has to be usable, because the wrapper runs
# the environment's control probe against it: a bare empty directory comes back NO_COMPILER and
# exits 78 before any argument is forwarded, which measures the environment rather than the
# passthrough. Junctions to the real dist/ and tests/ cost nothing and give the probe a compiler and
# a case to compile, while the root path itself stays distinct from the default - which is the only
# way "forwarded" and "defaulted" can be told apart.
# A real compiler path for -SelfCompiler, because the wrapper uses the compiler the caller names to
# drive the environment's control probe. Sending a fake value here made the probe fail with
# NO_COMPILER before anything was forwarded - which was the wrapper behaving correctly and the test
# asking the wrong question. The values that must be fake are the ones nothing validates.
$realSelf = Join-Path $root ('dist/' + $(if ($env:OS -eq 'Windows_NT') { 'miko.exe' } else { 'miko' }))

$otherRoot = Join-Path $scratch 'other-tree'
New-Item -ItemType Directory -Force -Path $otherRoot | Out-Null
foreach ($link in @('dist', 'tests', 'runtime', 'stdlib')) {
    $source = Join-Path $root $link
    if (Test-Path -LiteralPath $source) {
        $dest = Join-Path $otherRoot $link
        try {
            New-Item -ItemType Junction -Path $dest -Target $source -ErrorAction Stop | Out-Null
        } catch {
            Copy-Item -Recurse -Force $source $dest -ErrorAction SilentlyContinue
        }
    }
}
New-Item -ItemType Directory -Force -Path (Join-Path $otherRoot 'out') | Out-Null

try {
    $output = & pwsh -NoProfile -File $wrapper -Target $target `
        -RepoRoot $otherRoot `
        -CppCompiler 'SENT-CPP' -SelfCompiler $realSelf -ExtraFlag 'extra-value' 2>&1 | Out-String
    $status = $LASTEXITCODE

    if ($status -eq 78) {
        Write-Host 'passthrough-args-test: ENV_UNREADY: the wrapper could not prepare the environment'
        Write-Host $output
        exit 78
    }
    if (-not (Test-Path -LiteralPath $report)) {
        Write-Host "passthrough-args-test: FAILED: the target produced no report, so it did not run (wrapper exit $status)"
        Write-Host $output
        exit 1
    }

    $got = @{}
    foreach ($line in (Get-Content -LiteralPath $report)) {
        $idx = $line.IndexOf('=')
        if ($idx -gt 0) { $got[$line.Substring(0, $idx)] = $line.Substring($idx + 1) }
    }

    # -RepoRoot is the one that was actually being eaten, and it is also the one where a wrong answer
    # is least visible: the default usually points at the same tree, so only an explicit different
    # value can tell "forwarded" from "defaulted".
    if ($got['RepoRoot'] -ne $otherRoot) {
        $failures.Add("-RepoRoot did not arrive: target saw '$($got['RepoRoot'])', expected '$otherRoot'")
    } else {
        Write-Host '  ok: -RepoRoot arrived as the value sent, not the target''s default'
    }

    if ($got['CppCompiler'] -ne 'SENT-CPP') {
        $failures.Add("-CppCompiler did not arrive: target saw '$($got['CppCompiler'])'")
    } else {
        Write-Host '  ok: -CppCompiler arrived'
    }
    if ($got['SelfCompiler'] -ne $realSelf) {
        $failures.Add("-SelfCompiler did not arrive: target saw '$($got['SelfCompiler'])'")
    } else {
        Write-Host '  ok: -SelfCompiler arrived'
    }
    # Unknown arguments matter as much as known ones: the wrapper has no opinion about the target's
    # parameters, and a wrapper that only forwards the ones it recognises would silently shrink every
    # future harness's command line.
    if ($got['Rest'] -notmatch 'ExtraFlag' -or $got['Rest'] -notmatch 'extra-value') {
        $failures.Add("an unrecognised argument was dropped: target saw Rest='$($got['Rest'])'")
    } else {
        Write-Host '  ok: an argument the wrapper does not know about was forwarded anyway'
    }

    if ($failures.Count -gt 0) {
        Write-Host ''
        foreach ($failure in $failures) { Write-Host "passthrough-args-test: FAILED: $failure" }
        exit 1
    }
    Write-Host ''
    Write-Host 'passthrough-args-test: every argument reached the target with the value the caller sent'
    exit 0
} finally {
    if ($KeepScratch) { Write-Host "kept: $scratch" } else { Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue }
}
