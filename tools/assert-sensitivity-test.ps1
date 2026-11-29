# assert-sensitivity-test.ps1 - prove that each codegen assertion can fail, by injecting a defect
# relevant to the fixture it claims to check.
#
#   pwsh -NoProfile -File tools/assert-sensitivity-test.ps1 -BuildDir build-vs-llvm [-Config Release]
#
# Why this exists (T38-B).
#
# An assertion that cannot be seen to fail is not known to assert anything. Eight tests in the
# bootstrap-c-text lane assert that a fragment appears in the generated C. Three of them were
# measured failing against a pinned defective compiler; five stayed green on output that clang
# rejects. This harness supplies what the pinned-compiler comparison could not: for *every* row, a
# defect that is specific to the fixture, injected into the product, and then fed through the real
# assertion (cmake/AssertCFile.cmake -DPREGENERATED=...), so that the answer comes from the assertion
# rather than from a re-implementation of it here.
#
# Each row also records whether its injection is *non-tautological*. This matters more than the
# red/green result:
#
#   A substring assertion always goes red when you remove the substring. Proving that is proving
#   nothing. An injection discriminates only when the assertion can still be satisfied in principle
#   by a defective product - that is, when part of what the regex requires survives the injection,
#   so the failure is caused by the property rather than by the deletion.
#
# Two rows are non-tautological in that sense (functions, control): their regexes are conjunctions,
# and the injection removes one conjunct while leaving the other. The other six assert a single
# fragment and their injection removes exactly that fragment, so the measured red is guaranteed by
# construction. That result is the point of the report, not a blemish on it: for a single-substring
# assertion, injection testing cannot distinguish a strong assertion from a weak one, and the way to
# strengthen it is to assert behaviour (compile the .c and compare output) rather than a token.
#
# Exit: 0 every row responded as required, 1 a row did not, 78 EX_CONFIG (no build directory).

[CmdletBinding()]
param(
    [string]$BuildDir = '',
    [string]$Config = 'Release',
    [string]$RepoRoot = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'assert-sensitivity-test.ps1 - for each codegen assertion, inject a fixture-relevant defect'
    Write-Host 'and require the assertion to go red.'
    Write-Host ''
    Write-Host 'Exit: 0 all rows behave as required, 1 otherwise, 78 no build directory.'
    exit 0
}

if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }
if (-not $BuildDir) { $BuildDir = Join-Path $RepoRoot 'build-vs-llvm' }
if (-not (Test-Path $BuildDir)) {
    Write-Host "assert-sensitivity: EX_CONFIG: no build directory at $BuildDir"
    exit 78
}

$miko = Join-Path $BuildDir "$Config/miko.exe"
if (-not (Test-Path $miko)) {
    Write-Host "assert-sensitivity: EX_CONFIG: no miko executable at $miko"
    exit 78
}

$scratch = Join-Path $RepoRoot 'out/t38b'
New-Item -ItemType Directory -Force -Path $scratch | Out-Null

# name, fixture, asserted property, mutation (regex -> replacement), what defect that mutation models,
# and whether the injection is non-tautological (does part of the assertion survive it?)
$rows = @(
    @{ Name = 'codegen_c_run';           Fixture = 'examples/hello.miko';            Regex = '#include <stdio.h>';
       Pattern = '#include <stdio\.h>\n';  Replacement = '';                         Defect = 'stdio header emission dropped';                 NonTautological = $false }
    @{ Name = 'functions_codegen_c_run'; Fixture = 'examples/functions.miko';        Regex = 'long long add.*long long a, long long b';
       Pattern = 'add\(long long a, long long b\)'; Replacement = 'add(a, b)';        Defect = 'parameter C types omitted from the signature';  NonTautological = $true }
    @{ Name = 'control_codegen_c_run';   Fixture = 'examples/control.miko';          Regex = 'while .*i < 5';
       Pattern = 'i < 5';                  Replacement = 'i <= 5';                    Defect = 'loop bound emitted off by one';                 NonTautological = $true }
    @{ Name = 'structs_codegen_c_run';   Fixture = 'examples/structs.miko';          Regex = 'typedef struct';
       Pattern = 'typedef struct';         Replacement = 'struct';                     Defect = 'struct alias dropped, bare struct emitted';      NonTautological = $false }
    @{ Name = 'arrays_codegen_c_run';    Fixture = 'examples/arrays.miko';           Regex = 'long long nums\[\]';
       Pattern = 'long long nums\[\]';     Replacement = 'long long* nums';            Defect = 'array emitted as a pointer parameter';          NonTautological = $false }
    @{ Name = 'strings_codegen_c_run';   Fixture = 'examples/strings_runtime.miko';  Regex = 'miko_str_concat';
       Pattern = 'miko_str_concat';        Replacement = 'miko_string_join';           Defect = 'concatenation not lowered to the runtime helper'; NonTautological = $false }
    @{ Name = 'compiler_main_codegen_c_run'; Fixture = 'compiler/main.miko';         Regex = 'miko_read_file';
       Pattern = 'miko_read_file';         Replacement = 'miko_slurp';                 Defect = 'file reader helper renamed away';               NonTautological = $false }
    @{ Name = 'compiler_main_args_codegen_c_run'; Fixture = 'compiler/main.miko';    Regex = '\(argc - 1\) >= 2';
       Pattern = '\(argc - 1\) >= 2';      Replacement = '(argc - 1) >= 3';            Defect = 'argv count requirement changed';                NonTautological = $false }
)

function Invoke-Assert {
    param([string]$ExpectedRegex, [string]$OutPrefix, [string]$Source, [string]$Pregenerated)
    $args = @(
        "-DMIKO_EXE=$miko",
        "-DSOURCE_DIR=$RepoRoot",
        "-DSOURCE=$Source",
        "-DEXPECTED_REGEX=$ExpectedRegex",
        '-P', (Join-Path $RepoRoot 'cmake/AssertCFile.cmake')
    )
    if ($Pregenerated) { $args = @("-DPREGENERATED=$Pregenerated") + $args } else { $args = @("-DOUT_PREFIX=$OutPrefix") + $args }
    $out = & cmake @args 2>&1 | Out-String
    return @{ Exit = $LASTEXITCODE; Output = $out }
}

$failures = New-Object System.Collections.Generic.List[string]
$table = New-Object System.Collections.Generic.List[object]

foreach ($row in $rows) {
    $stem = $row.Name -replace '^miko_bootstrap_', '' -replace '_codegen_c_run$', ''
    $base = Join-Path $scratch ("$stem.c")

    # 1. the honest product must satisfy the assertion, otherwise the row proves nothing
    $clean = Invoke-Assert -ExpectedRegex $row.Regex -OutPrefix (Join-Path $scratch $stem) -Source $row.Fixture
    if ($clean.Exit -ne 0) {
        $failures.Add("$($row.Name): assertion does not hold on the unmodified product")
        $table.Add([pscustomobject]@{ Test = $row.Name; Fixture = $row.Fixture; Assertion = $row.Regex; Defect = $row.Defect; Clean = 'RED'; Injected = '-'; Verdict = 'PRECONDITION FAILED' })
        continue
    }

    # 2. inject a fixture-relevant defect into a copy, then feed it through the same assertion
    $text = [System.IO.File]::ReadAllText($base)
    $mutated = [regex]::Replace($text, $row.Pattern, $row.Replacement, 1)
    if ($mutated -eq $text) {
        $failures.Add("$($row.Name): the injection did not change the product (pattern '$($row.Pattern)' not found)")
        $table.Add([pscustomobject]@{ Test = $row.Name; Fixture = $row.Fixture; Assertion = $row.Regex; Defect = $row.Defect; Clean = 'GREEN'; Injected = 'NO-OP'; Verdict = 'INJECTION DID NOT APPLY' })
        continue
    }
    $mutPath = Join-Path $scratch ("$stem.injected.c")
    [System.IO.File]::WriteAllText($mutPath, $mutated, (New-Object System.Text.UTF8Encoding($false)))

    $inj = Invoke-Assert -ExpectedRegex $row.Regex -Pregenerated $mutPath -Source $row.Fixture
    $verdict = if ($inj.Exit -ne 0) { 'red as required' } else { 'STILL GREEN - assertion cannot detect this defect' }
    if ($inj.Exit -eq 0) { $failures.Add("$($row.Name): still green after injecting '$($row.Defect)'") }

    $table.Add([pscustomobject]@{
        Test = $row.Name; Fixture = $row.Fixture; Assertion = $row.Regex; Defect = $row.Defect
        Clean = 'GREEN'; Injected = $(if ($inj.Exit -ne 0) { 'RED' } else { 'GREEN' })
        Verdict = $verdict
        NonTautological = $row.NonTautological
    })
}

Write-Host ''
Write-Host 'test | fixture | asserted property | injected defect | clean | injected | injection type'
Write-Host '---|---|---|---|---|---|---'
foreach ($r in $table) {
    $kind = if ($r.PSObject.Properties.Name -contains 'NonTautological') { if ($r.NonTautological) { 'non-tautological' } else { 'tautological' } } else { '-' }
    Write-Host ("{0} | {1} | {2} | {3} | {4} | {5} | {6}" -f $r.Test, $r.Fixture, $r.Assertion, $r.Defect, $r.Clean, $r.Injected, $kind)
}

$nonTaut = @($table | Where-Object { $_.PSObject.Properties.Name -contains 'NonTautological' -and $_.NonTautological }).Count
Write-Host ''
Write-Host "assert-sensitivity: $($table.Count) row(s), $nonTaut non-tautological injection(s)"
Write-Host 'assert-sensitivity: a substring assertion always goes red when the substring is removed.'
Write-Host '  A red from an injection that removes exactly what is asserted proves the assertion looks for'
Write-Host '  that text, and nothing more. The six rows marked tautological are in that position: their'
Write-Host '  red is guaranteed by construction, so it cannot distinguish a strong assertion from a weak'
Write-Host '  one. Strengthening them means asserting behaviour - compile the .c and compare its output -'
Write-Host '  not asserting a different token.'

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "assert-sensitivity: FAILED: $f" }
    exit 1
}

Write-Host 'assert-sensitivity: every row went red under a fixture-relevant injection'
exit 0
