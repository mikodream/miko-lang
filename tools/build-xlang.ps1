# tools\\build-xlang.ps1 - build the cross-language benchmark binaries, once, loudly.
#
# This script exists because the first version of this work had a silent hole: the
# Miko floor program was never successfully built, its build output was captured
# into a variable and never inspected, and the measurement that followed timed a
# path that did not exist. PowerShell's `& 'missing.exe'` returns immediately, so
# the stopwatch read a perfect 1.16 ms and the result looked like the best number
# in the whole set. It was reported, and it was wrong.
#
# Hence the two rules this script is built around:
#
#   1. H0 - every artifact is asserted to exist, be non-empty, and run with exit 0
#      BEFORE any timer touches it. A measurement of a nonexistent binary is not a
#      bad measurement, it is not a measurement.
#   2. A failed build prints its output and stops. Output is never captured into a
#      variable that nobody looks at.
#
# Exit codes: 0 everything built and verified, 1 a build or a smoke run failed,
# 78 the environment is not ready (no compiler, no VS env, no Go).
#
#   pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/build-xlang.ps1 `
#        -RepoRoot . -Compiler build/Release/miko.exe
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Compiler = '',
    [string]$Go = '',
    [string]$Rustc = '',
    [string]$Gcc = '',
    [string]$Clang = '',
    [switch]$SkipGo,
    [switch]$SkipRust,
    [switch]$SkipC,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'build-xlang.ps1 - build every cross-language benchmark artifact and verify it runs.'
    Write-Host ''
    Write-Host 'Exit codes: 0 built and verified, 1 a build failed, 78 environment not ready.'
    exit 0
}

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$benchDir = Join-Path $RepoRoot 'benchmarks/xlang'
$outRoot = Join-Path $RepoRoot 'out/xlang'

# ---------------------------------------------------------------- environment
if (-not $Compiler) {
    foreach ($candidate in @(
            (Join-Path $RepoRoot "build/Release/miko$exeSuffix"),
            (Join-Path $RepoRoot "build/miko$exeSuffix"),
            (Join-Path $RepoRoot "build-vs-llvm/Release/miko$exeSuffix"),
            (Join-Path $RepoRoot "dist/miko$exeSuffix"))) {
        if (Test-Path $candidate) { $Compiler = $candidate; break }
    }
}
if (-not $Compiler -or -not (Test-Path $Compiler)) {
    Write-Host 'build-xlang: ENV_UNREADY(NO_COMPILER): no miko compiler found'
    Write-Host '  fix: cmake --build build --config Release --target miko'
    exit 78
}

if (-not $SkipGo -and -not $Go) {
    $goCmd = Get-Command go -ErrorAction SilentlyContinue
    if ($goCmd) { $Go = $goCmd.Source }
}
if (-not $SkipGo -and (-not $Go -or -not (Test-Path $Go))) {
    Write-Host 'build-xlang: ENV_UNREADY(NO_GO): go not found, and -SkipGo was not given'
    Write-Host '  A run without the Go column is not a cross-language run. Pass -SkipGo to'
    Write-Host '  build the Miko side only, but the report will say the ratio was not measured.'
    exit 78
}

if (-not $SkipRust -and -not $Rustc) {
    $rustCmd = Get-Command rustc -ErrorAction SilentlyContinue
    if ($rustCmd) { $Rustc = $rustCmd.Source }
}
if (-not $SkipRust -and (-not $Rustc -or -not (Test-Path $Rustc))) {
    Write-Host 'build-xlang: ENV_UNREADY(NO_RUSTC): rustc not found, and -SkipRust was not given'
    Write-Host '  fix: add the cargo bin directory to PATH, or pass -Rustc <path>, or -SkipRust'
    exit 78
}

if (-not $SkipC) {
    if (-not $Gcc) {
        $gccCmd = Get-Command gcc -ErrorAction SilentlyContinue
        if ($gccCmd) { $Gcc = $gccCmd.Source }
    }
    if (-not $Clang) {
        $clangCmd = Get-Command clang -ErrorAction SilentlyContinue
        if ($clangCmd) { $Clang = $clangCmd.Source }
    }
    if (-not $Gcc -and -not $Clang) {
        Write-Host 'build-xlang: ENV_UNREADY(NO_CC): neither gcc nor clang found, and -SkipC was not given'
        Write-Host '  fix: put one on PATH, pass -Gcc/-Clang, or -SkipC'
        exit 78
    }
}

if (-not (Test-Path $benchDir)) {
    Write-Host "build-xlang: EX_CONFIG: no benchmark directory at $benchDir"
    exit 1
}

# ---------------------------------------------------------------- helpers
# H0, applied to every artifact the moment it is produced. Nothing downstream may
# assume an artifact exists because a build was attempted.
function Assert-Artifact {
    param([string]$Path, [string]$Label, [string[]]$SmokeArgs = @())

    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Host "build-xlang: FAILED H0: $Label was not produced at $Path"
        return $false
    }
    $info = Get-Item -LiteralPath $Path
    if ($info.Length -le 0) {
        Write-Host "build-xlang: FAILED H0: $Label exists but is empty ($Path)"
        return $false
    }

    # Running it is the only way to know it is executable rather than merely
    # present. A binary that exists and refuses to start is the same trap one
    # step further along.
    $output = & $Path @SmokeArgs 2>&1
    $status = $LASTEXITCODE
    if ($status -ne 0) {
        Write-Host "build-xlang: FAILED H0: $Label exited $status on its smoke run"
        Write-Host ($output | Out-String)
        return $false
    }
    return $true
}

# Builds one Miko benchmark. Returns $true only if both the build and H0 passed.
function Build-Miko {
    param([string]$Name)

    $src = Join-Path $benchDir "$Name.miko"
    $dest = Join-Path $outRoot "miko/$Name$exeSuffix"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null

    # The IR writer puts its intermediate in TMP; on this host a spawned program
    # cannot write outside the workspace. Scoped to this invocation.
    $buildTmp = Join-Path $outRoot 'tmp'
    New-Item -ItemType Directory -Force -Path $buildTmp | Out-Null
    $previousTmp = $env:TMP
    $previousTemp = $env:TEMP
    $env:TMP = $buildTmp
    $env:TEMP = $buildTmp
    try {
        # -O2 explicitly. --opt defaults to 0 while dist/miko-link.bat defaults to
        # -O2, so relying on the default would silently benchmark -O0 and call it
        # the shipped configuration (discipline 28).
        $buildOutput = & $Compiler $src --compile --opt 2 -o $dest 2>&1
        $buildExit = $LASTEXITCODE
    } finally {
        $env:TMP = $previousTmp
        $env:TEMP = $previousTemp
    }

    if ($buildExit -ne 0) {
        # Printed, not captured and forgotten. This is the exact place where the
        # first version lost the failure.
        Write-Host "build-xlang: miko/$Name FAILED to build (exit $buildExit)"
        Write-Host ($buildOutput | Out-String)
        return $false
    }
    return (Assert-Artifact -Path $dest -Label "miko/$Name")
}

function Build-Go {
    param([string]$Name)

    $src = Join-Path $benchDir "$Name.go"
    if (-not (Test-Path $src)) { return $true }   # no Go twin for this benchmark yet
    $dest = Join-Path $outRoot "go/$Name$exeSuffix"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null

    $buildOutput = & $Go build -C $benchDir -o $dest "$Name.go" 2>&1
    $buildExit = $LASTEXITCODE
    if ($buildExit -ne 0) {
        Write-Host "build-xlang: go/$Name FAILED to build (exit $buildExit)"
        Write-Host ($buildOutput | Out-String)
        return $false
    }
    return (Assert-Artifact -Path $dest -Label "go/$Name")
}

# -C opt-level=2, explicitly. Rust's release default is 3, which is LLVM -O3; Miko
# links at -O2. Using the default would hand this column one tier more than the
# product under test and depress the ratio for a reason that is not the language.
function Build-Rust {
    param([string]$Name)

    $src = Join-Path $benchDir "$Name.rs"
    if (-not (Test-Path $src)) { return $true }
    $dest = Join-Path $outRoot "rust/$Name$exeSuffix"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null

    $buildOutput = & $Rustc -C opt-level=2 -o $dest $src 2>&1
    $buildExit = $LASTEXITCODE
    if ($buildExit -ne 0) {
        Write-Host "build-xlang: rust/$Name FAILED to build (exit $buildExit)"
        Write-Host ($buildOutput | Out-String)
        return $false
    }
    return (Assert-Artifact -Path $dest -Label "rust/$Name")
}

# One C source, two compilers, both at -O2. They are separate columns because the
# same source at the same level differed by 64% between gcc and clang on this host
# (docs/BENCH_CROSSLANG_PLAN.md 2.3) - "the C column" without naming the compiler is
# not a fact about the language.
function Build-C {
    param([string]$Name, [string]$CompilerExe, [string]$Column)

    $src = Join-Path $benchDir "$Name.c"
    if (-not (Test-Path $src)) { return $true }
    if (-not $CompilerExe) { return $true }
    $dest = Join-Path $outRoot "$Column/$Name$exeSuffix"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null

    # -lm where libm is separate (needed by float_loop's sqrt on POSIX); harmless on
    # Windows where the math functions live in the CRT.
    $buildOutput = & $CompilerExe -O2 $src -o $dest -lm 2>&1
    $buildExit = $LASTEXITCODE
    if ($buildExit -ne 0) {
        # Retry without -lm: some Windows toolchains reject it outright.
        $buildOutput = & $CompilerExe -O2 $src -o $dest 2>&1
        $buildExit = $LASTEXITCODE
    }
    if ($buildExit -ne 0) {
        Write-Host "build-xlang: $Column/$Name FAILED to build (exit $buildExit)"
        Write-Host ($buildOutput | Out-String)
        return $false
    }
    return (Assert-Artifact -Path $dest -Label "$Column/$Name")
}

# ---------------------------------------------------------------- build
$mikoBenchmarks = @('floor', 'int_loop', 'float_loop', 'str_build', 'str_scan',
    'array_walk', 'vec_growth', 'call_overhead', 'fib', 'perf_compare')

$failures = New-Object System.Collections.Generic.List[string]
$built = New-Object System.Collections.Generic.List[string]

Write-Host 'build-xlang: Miko side (-O2, explicit)'
foreach ($name in $mikoBenchmarks) {
    if (Build-Miko -Name $name) {
        $built.Add("miko/$name")
        Write-Host "  ok    miko/$name"
    } else {
        $failures.Add("miko/$name")
    }
}

if (-not $SkipGo) {
    Write-Host 'build-xlang: Go side (its optimisation level is not adjustable)'
    foreach ($name in $mikoBenchmarks) {
        if (-not (Test-Path (Join-Path $benchDir "$name.go"))) { continue }
        if (Build-Go -Name $name) {
            $built.Add("go/$name")
            Write-Host "  ok    go/$name"
        } else {
            $failures.Add("go/$name")
        }
    }
}

if (-not $SkipRust) {
    Write-Host 'build-xlang: Rust side (-C opt-level=2, explicit)'
    foreach ($name in $mikoBenchmarks) {
        if (-not (Test-Path (Join-Path $benchDir "$name.rs"))) { continue }
        if (Build-Rust -Name $name) {
            $built.Add("rust/$name")
            Write-Host "  ok    rust/$name"
        } else {
            $failures.Add("rust/$name")
        }
    }
}

if (-not $SkipC) {
    Write-Host 'build-xlang: C side (-O2, one source per compiler)'
    foreach ($name in $mikoBenchmarks) {
        if (-not (Test-Path (Join-Path $benchDir "$name.c"))) { continue }
        foreach ($column in @(@{ Name = 'c-gcc'; Compiler = $Gcc }, @{ Name = 'c-clang'; Compiler = $Clang })) {
            if (-not $column.Compiler) { continue }
            if (Build-C -Name $name -CompilerExe $column.Compiler -Column $column.Name) {
                $built.Add("$($column.Name)/$name")
                Write-Host "  ok    $($column.Name)/$name"
            } else {
                $failures.Add("$($column.Name)/$name")
            }
        }
    }
}

# ---------------------------------------------------------------- verdict
Write-Host ''

# H4's evidence: the optimisation level each column was actually built at, written
# next to the artifacts so tools/bench-xlang.ps1 can assert it rather than trust a
# comment. A table built from the wrong tier is a table about a compiler nobody ships.
#
# `go = n/a` is not a gap: the Go toolchain has no optimisation-level switch, so the
# honest answer is "not adjustable" rather than a number invented to match the others.
$levelPath = Join-Path $outRoot 'build.json'
$levels = [ordered]@{ miko = '-O2'; go = 'n/a'; rust = 'opt-level=2'; 'c-gcc' = '-O2'; 'c-clang' = '-O2' }
if ($SkipGo) { $levels['go'] = 'skipped' }
if ($SkipRust) { $levels['rust'] = 'skipped' }
if ($SkipC) { $levels['c-gcc'] = 'skipped'; $levels['c-clang'] = 'skipped' }
[ordered]@{
    recordedAt = (Get-Date).ToString('o')
    compiler   = $Compiler
    levels     = $levels
    # Recorded, not asserted: a different gcc or clang is a different comparison
    # (measured 64% apart on identical C at identical -O2), so the readings have to
    # carry which ones produced them.
    versions   = [ordered]@{
        miko  = (& $Compiler --version 2>&1 | Out-String).Trim()
        go    = if ($Go) { (& $Go version 2>&1 | Out-String).Trim() } else { '' }
        rust  = if ($Rustc) { (& $Rustc --version 2>&1 | Out-String).Trim() } else { '' }
        gcc   = if ($Gcc) { (& $Gcc --version 2>&1 | Select-Object -First 1) } else { '' }
        clang = if ($Clang) { (& $Clang --version 2>&1 | Select-Object -First 1) } else { '' }
    }
} | ConvertTo-Json -Depth 5 | Set-Content -Path $levelPath -Encoding utf8
Write-Host "build-xlang: wrote $levelPath (optimisation levels and compiler versions)"

if ($built.Count -gt 0) {
    Write-Host "build-xlang: built and verified $($built.Count) artifact(s) under out/xlang/"
}
if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "build-xlang: FAILED $failure" }
    Write-Host "build-xlang: $($failures.Count) artifact(s) did not build or did not run"
    exit 1
}
Write-Host 'build-xlang: pass'
exit 0
