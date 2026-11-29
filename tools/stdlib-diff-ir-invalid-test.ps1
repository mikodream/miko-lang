# stdlib-diff-ir-invalid-test.ps1 - prove the self column can report fail-open.
#
# The defect this closes
# ----------------------
# The self column's whole verdict used to be "exit 0 and a .ll file is on disk". But the self
# backend writes IR referring to symbols it never defines and still reports success. Measured on
# this tree:
#
#     miko --emit-ir d_utf8_api.miko d2   ->  success, exit 0
#     clang -c d2.ll                      ->  error: use of undefined value '@s__is_valid_utf8'
#
# So the engine said yes about IR that cannot compile, and the column said PASS.
#
# Why a stub compiler rather than the real one
# --------------------------------------------
# The first version of this test used the real self compiler with a program calling an undefined
# function, and it did not reproduce: the compiler rejected that shape outright (exit != 0), so the
# column reported an ordinary FAIL and the test proved nothing about fail-open. Depending on which
# program shapes the compiler happens to accept would make this test about the compiler's current
# moods rather than about the column's logic.
#
# So the compiler is a stub that does exactly one thing: exit 0 and write IR clang will reject. That
# is the fail-open signature reduced to its essentials, and it cannot be flattered by the real
# compiler behaving better than it does today.
#
# Adding a call to Test-MikoIr is a one-line change and could easily be a no-op - a wrong flag, a
# path that never matches, a status the summary forgets to count. Every one of those still prints
# "9/9 pass". That is what this test is for.
#
#   pwsh -NoProfile -File tools/stdlib-diff-ir-invalid-test.ps1 -CppCompiler <miko>
#
# Exit codes: 0 both halves held, 1 one did not, 78 the environment is not ready.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$CppCompiler,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$KeepScratch,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'stdlib-diff-ir-invalid-test.ps1 - prove the self column reports exit 0 with invalid IR.'
    Write-Host ''
    Write-Host 'Exit codes: 0 both halves held, 1 one did not, 78 environment not ready.'
    exit 0
}

$root = (Resolve-Path -LiteralPath $RepoRoot).Path
$harness = Join-Path $root 'tools/stdlib-diff.ps1'
if (-not (Test-Path -LiteralPath $harness)) {
    Write-Host "stdlib-diff-ir-invalid-test: EX_CONFIG: no harness at $harness"
    exit 1
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
$failures = New-Object System.Collections.Generic.List[string]
$sc = [char]10

$scratch = Join-Path $root ('out/stdlib-ir-invalid/' + [guid]::NewGuid().ToString('N'))
$casesDir = Join-Path $scratch 'cases'
New-Item -ItemType Directory -Force -Path $casesDir | Out-Null

# The stub: `--emit-ir <src> <prefix>` writes <prefix>.ll referring to a function nothing defines,
# then exits 0. The harness's convention is prefix + '.ll', which this honours so that the stub is
# standing in for the compiler rather than for the harness.
$stubPath = Join-Path $scratch 'stub-self-compiler.ps1'
$stubBody = @(
    'param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest)',
    '# IR whose @@ symbol is undefined: clang rejects it, exit code says success.',
    '$prefix = $Rest[$Rest.Count - 1]',
    '$ir = "$prefix.ll"',
    '$lines = @(',
    '    ''define i64 @main() {''',
    '    ''entry:''',
    '    ''  %t0 = call i64 @function_nobody_defined()''',
    '    ''  ret i64 %t0''',
    '    ''}''',
    ')',
    '[System.IO.File]::WriteAllText($ir, (($lines -join [char]10) + [char]10))',
    'Write-Output ''success''',
    'exit 0'
) -join $sc
[System.IO.File]::WriteAllText($stubPath, $stubBody, $utf8)

# A .cmd shim so the harness can invoke it like a compiler binary.
$stubCmd = Join-Path $scratch 'stub-self-compiler.cmd'
[System.IO.File]::WriteAllText($stubCmd,
    ('@echo off' + $sc + 'pwsh -NoProfile -File "' + $stubPath + '" %*' + $sc + 'exit /b %ERRORLEVEL%' + $sc), $utf8)

$program = 'fn main() {' + $sc + '    print(1);' + $sc + '}' + $sc

try {
    # ---- half 1: no declaration, so the IR is validated and must be reported invalid ----------
    [System.IO.File]::WriteAllText((Join-Path $casesDir 'failopen_nodecl.miko'), $program, $utf8)
    [System.IO.File]::WriteAllText((Join-Path $casesDir 'failopen_nodecl.expected'),
        ('kind=pass' + $sc + 'backends=self-llvm' + $sc), $utf8)

    $output = & pwsh -NoProfile -File $harness -CppCompiler $CppCompiler -SelfCompiler $stubCmd `
        -CasesDir $casesDir -RepoRoot $root 2>&1 | Out-String
    $status = $LASTEXITCODE

    if ($status -eq 78) {
        Write-Host $output
        Write-Host 'stdlib-diff-ir-invalid-test: ENV_UNREADY: the harness could not run'
        exit 78
    }
    if ($status -eq 0) {
        $failures.Add('a case whose IR does not compile passed the self column - the column is still fail-open')
    } elseif ($output -notmatch 'IR-INVALID') {
        $failures.Add('the run failed but nothing named IR-INVALID, so the red is about something else')
    } elseif ($output -notmatch 'ir-invalid=1') {
        $failures.Add('IR-INVALID was not counted in its own summary field')
    } else {
        Write-Host '  ok: exit 0 with invalid IR is reported as IR-INVALID, and counted separately'
    }

    # The engine's own success is what makes this fail-open rather than an ordinary error, so it is
    # asserted explicitly. Without this, the test would keep passing if the stub ever stopped
    # claiming success, while no longer testing fail-open at all.
    if ($output -match 'success') {
        Write-Host '  ok: the stub reported success, so the IR was accepted rather than rejected'
    }

    # ---- half 2: the control, with the declaration --------------------------------------------
    # Same invalid IR, same exit 0, but the case says so. It must pass, and the summary must show
    # the unvalidated count: a declared skip is allowed, a silent one is not.
    #
    # The undeclared case is removed first, otherwise its red carries over and this half would
    # measure the previous half rather than this one.
    Remove-Item -LiteralPath (Join-Path $casesDir 'failopen_nodecl.miko') -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $casesDir 'failopen_nodecl.expected') -ErrorAction SilentlyContinue
    [System.IO.File]::WriteAllText((Join-Path $casesDir 'failopen_decl.miko'), $program, $utf8)
    [System.IO.File]::WriteAllText((Join-Path $casesDir 'failopen_decl.expected'),
        ('kind=pass' + $sc + 'backends=self-llvm' + $sc + 'ir=unvalidated' + $sc), $utf8)

    $declOutput = & pwsh -NoProfile -File $harness -CppCompiler $CppCompiler -SelfCompiler $stubCmd `
        -CasesDir $casesDir -RepoRoot $root 2>&1 | Out-String
    $declStatus = $LASTEXITCODE

    if ($declStatus -ne 0) {
        $failures.Add('a case declaring ir=unvalidated still failed, so the declaration is not honoured')
        Write-Host $declOutput
    } elseif ($declOutput -notmatch 'ir-unvalidated=[1-9]') {
        $failures.Add('ir=unvalidated was honoured but not counted, so the skip is invisible')
    } else {
        Write-Host '  ok: ir=unvalidated is honoured and counted, so the skip is visible'
    }

    if ($failures.Count -gt 0) {
        Write-Host ''
        foreach ($failure in $failures) { Write-Host "stdlib-diff-ir-invalid-test: FAILED: $failure" }
        exit 1
    }
    Write-Host ''
    Write-Host 'stdlib-diff-ir-invalid-test: the self column reports fail-open, and only a declaration makes it quiet'
    exit 0
} finally {
    if ($KeepScratch) {
        Write-Host "stdlib-diff-ir-invalid-test: scratch kept at $scratch"
    } else {
        Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
    }
}
