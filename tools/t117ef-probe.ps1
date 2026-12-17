<#
tools/t117ef-probe.ps1 - ceiling probe for the T117e index spine and the T117f field spine.

Why a separate script
---------------------
The shape matrix (tools/t117-shape-matrix.ps1) asserts PASS/FAIL at a fixed length.
That is the gate. This is the MEASUREMENT: it walks N up until the compiler dies and
prints the largest N that still compiles, per shape and per mode. Before/after numbers
come from this script run against two binaries, so the two readings use the same
generators and the same procedure.

A crash here is exit -1073741571 (0xC00000FD, STATUS_STACK_OVERFLOW). It is recorded as
a crash, never folded into "failed", because a rejection is a different fact.

Shapes
------
  index   `a[i][i]...[i]`    - one IndexExpr per level, target spine, index literal
  index_var `a[b][b]...`     - same with a variable index, so the index operand is not folded away
  field   `s.f.f.….v`        - one FieldAccessExpr per level, target spine
  mixed   `s.f[i].g`         - alternation, the shape a per-layer fix must not break

Usage
-----
  pwsh -NoProfile -File tools/t117ef-probe.ps1 -RepoRoot <abs> -CppCompiler <exe> [-Max N]

Exit 0 always when the probe itself ran (it reports, it does not judge); exit 2 on a
harness error. The gate lives in t117-shape-matrix.ps1.
#>

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$CppCompiler = "",
    [int]$Max = 520,
    [int]$Step = 1,
    [string]$WorkDir = "",
    [string]$OutJson = ""
)

$ErrorActionPreference = "Stop"
if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Script -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $false
}

$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
if (-not $CppCompiler) { $CppCompiler = Join-Path $RepoRoot 'build-vs-llvm/Release/miko.exe' }
if (-not (Test-Path -LiteralPath $CppCompiler)) { throw "t117ef-probe: no compiler at $CppCompiler" }
$CppCompiler = (Resolve-Path -LiteralPath $CppCompiler).Path

if (-not $WorkDir) { $WorkDir = Join-Path $RepoRoot 'out/t117ef-probe' }
$WorkDir = Join-Path $WorkDir ([guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

$CrashExit = -1073741571

# ---------------------------------------------------------------- generators
# Index chain. Type-correct by construction: level 0 is an i32 scalar, every later
# level is a one-element array of the previous level's type, so `aN[0][0]...[0]`
# stays well-typed to any depth. A 78-deep chain is already more levels than any
# real program has; it is the compiler's stack that is being measured.
function Get-IndexSource {
    param([int]$N, [switch]$VariableIndex)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('fn main() {')
    $lines.Add('    let a0 = 7;')
    for ($i = 1; $i -le $N; $i++) {
        $lines.Add("    let a$i = [a$($i-1)];")
    }
    $sub = if ($VariableIndex) { '[i]' } else { '[0]' }
    $chain = $sub * $N
    if ($VariableIndex) { $lines.Add('    let i = 0;') }
    $lines.Add("    let v = a$N$chain;")
    $lines.Add('    print(to_string_i64(v));')
    $lines.Add('}')
    return ($lines -join "`n")
}

# Field chain. `sN.f.f.….v` where S_i { f: S_{i-1} } and S_0 { v: i32 }.
# The value at depth 5 is 7 - the criterion says the value must still be right,
# not merely that the compiler survived.
function Get-FieldSource {
    param([int]$N)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('struct S0 { v: i32; }')
    for ($i = 1; $i -le $N; $i++) {
        $lines.Add("struct S$i { f: S$($i-1); }")
    }
    $lines.Add('fn main() {')
    $lines.Add('    let s0: S0 = S0 { v: 7 };')
    for ($i = 1; $i -le $N; $i++) {
        $lines.Add("    let s$i : S$i = S$i { f: s$($i-1) };")
    }
    $chain = '.f' * $N
    $lines.Add("    let v = s$N$chain.v;")
    $lines.Add('    print(to_string_i64(v));')
    $lines.Add('}')
    return ($lines -join "`n")
}

# Mixed chain: one FieldAccessExpr at the bottom, then N IndexExpr levels on top of
# it: `c.a[0][0]...[0]`. A single spine that CROSSES node kinds, so a fold that
# handles only IndexExpr still recurses N-1 times through the FieldAccessExpr at the
# bottom (and vice versa). This is the shape a half-fix fails.
#
# The first version of this generator was wrong twice: it re-declared `r$i` in one
# scope, and its final chain did not match `Cell { a: [0] }`. Both showed up as a
# type error at N=1, i.e. the shape measured nothing. Recorded so the next reader
# knows the probe reported 0 for a reason that was not a stack overflow.
function Get-MixedSource {
    param([int]$N)
    # The element type is built one level at a time: T_0 = i32, T_k = [T_{k-1}; 1].
    # Writing the literal `[[[i32; 1]; 1]; 1]` is not accepted by the parser ("expected
    # ';' after array element type"), so the wrappers are spelled out in order.
    $type = 'i32'
    $value = '7'
    for ($i = 0; $i -lt $N; $i++) {
        $type = "[$type; 1]"
        $value = "[$value]"
    }
    $zeros = '[0]' * $N
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("struct Cell { a: $type; }")
    $lines.Add('fn main() {')
    $lines.Add("    let c: Cell = Cell { a: $value };")
    $lines.Add("    let v = c.a$zeros;")
    $lines.Add('    print(to_string_i64(v));')
    $lines.Add('}')
    return ($lines -join "`n")
}

# ---------------------------------------------------------------- one attempt
function Invoke-ShapeOnce {
    param([string]$Source, [string]$Mode)
    $path = Join-Path $WorkDir ("probe_{0}.miko" -f ([guid]::NewGuid().ToString('N')))
    [System.IO.File]::WriteAllText($path, $Source, [System.Text.UTF8Encoding]::new($false))
    switch ($Mode) {
        '--debug-types' {
            $null = & $CppCompiler $path '--debug-types' 2>&1
            $code = $LASTEXITCODE
            return @{ Exit = $code; Output = '' }
        }
        '--compile' {
            $ll = [System.IO.Path]::ChangeExtension($path, '.ll')
            $null = & $CppCompiler $path '--compile' '--emit-ir' '-o' $ll 2>&1
            $code = $LASTEXITCODE
            return @{ Exit = $code; Output = $(if (Test-Path -LiteralPath $ll) { 'ir' } else { '' }) }
        }
        '--run' {
            $raw = & $CppCompiler $path '--run' 2>&1 | Out-String
            $code = $LASTEXITCODE
            $last = ($raw -split "`r?`n" | Where-Object { $_ -ne '' } | Select-Object -Last 1)
            return @{ Exit = $code; Output = $(if ($null -eq $last) { '' } else { $last.Trim() }) }
        }
        default { throw "unknown mode $Mode" }
    }
}

function Test-ShapeOk {
    param([scriptblock]$Builder, [int]$N, [string]$Mode, [string]$Want)
    $source = & $Builder -N $N
    $r = Invoke-ShapeOnce -Source $source -Mode $Mode
    if ($r.Exit -eq $CrashExit) { return @{ Ok = $false; State = 'CRASH'; Exit = $r.Exit; Output = $r.Output } }
    if ($r.Exit -ne 0) { return @{ Ok = $false; State = 'FAIL'; Exit = $r.Exit; Output = $r.Output } }
    if ($Mode -eq '--run' -and $Want -and $r.Output -ne $Want) {
        return @{ Ok = $false; State = 'WRONG'; Exit = $r.Exit; Output = $r.Output }
    }
    return @{ Ok = $true; State = 'PASS'; Exit = $r.Exit; Output = $r.Output }
}

# Walk up from 1 by Step, then bisect between the last good and the first bad.
# Bisection is over the integer range, so it terminates even when the failure
# point moves between runs (the memory-dependent thresholds this family has).
function Measure-Ceiling {
    param([scriptblock]$Builder, [string]$Mode, [string]$Want)
    $lo = 0; $loState = @{ State = 'PASS'; Exit = 0; Output = $Want }
    $n = 1
    while ($n -le $Max) {
        $r = Test-ShapeOk -Builder $Builder -N $n -Mode $Mode -Want $Want
        if ($r.Ok) { $lo = $n; $loState = $r }
        else { break }
        if ($n -ge 64) { $n += [math]::Ceiling($n / 2) } else { $n += $Step }
        if ($n -gt $Max) { break }
    }
    if ($n -gt $Max) {
        return @{ Ceiling = $Max; State = 'PASS'; Exit = 0; Capped = $true; Output = $loState.Output }
    }
    $hi = [math]::Min($n, $Max); $hiState = $r
    while ($hi - $lo -gt 1) {
        $mid = [int](($lo + $hi) / 2)
        $m = Test-ShapeOk -Builder $Builder -N $mid -Mode $Mode -Want $Want
        if ($m.Ok) { $lo = $mid; $loState = $m } else { $hi = $mid; $hiState = $m }
    }
    return @{ Ceiling = $lo; State = $hiState.State; Exit = $hiState.Exit; Capped = $false; Output = $loState.Output }
}

# ---------------------------------------------------------------- run
$shapes = @(
    @{ Name = 'index';      Builder = { param($N) Get-IndexSource -N $N };                     Want = '7'; Kind = 'T117e' },
    @{ Name = 'index_var';  Builder = { param($N) Get-IndexSource -N $N -VariableIndex };      Want = '7'; Kind = 'T117e' },
    @{ Name = 'field';      Builder = { param($N) Get-FieldSource -N $N };                     Want = '7'; Kind = 'T117f' },
    @{ Name = 'mixed';      Builder = { param($N) Get-MixedSource -N $N };                     Want = '7'; Kind = 'T117e/f' }
)
$modes = @('--debug-types', '--compile', '--run')

Write-Host "t117ef probe: compiler=$CppCompiler max=$Max"
Write-Host ('{0,-11} {1,-14} {2,-7} {3,-10} {4}' -f 'shape', 'mode', 'ceiling', 'first-bad', 'note')

$rows = New-Object System.Collections.Generic.List[object]
foreach ($shape in $shapes) {
    foreach ($mode in $modes) {
        $m = Measure-Ceiling -Builder $shape.Builder -Mode $mode -Want $shape.Want
        $note = if ($m.Capped) { "capped at max (passes $Max)" } else { "$($m.State) exit=$($m.Exit)" }
        $rows.Add([pscustomobject]@{
            Shape = $shape.Name; Mode = $mode; Ceiling = $m.Ceiling
            FirstBad = $(if ($m.Capped) { '' } else { $m.Ceiling + 1 })
            State = $m.State; Capped = $m.Capped; Owner = $shape.Kind
        })
        Write-Host ('{0,-11} {1,-14} {2,-7} {3,-10} {4}' -f $shape.Name, $mode, $m.Ceiling, $(if ($m.Capped) { '-' } else { $m.Ceiling + 1 }), $note)
    }
}

# Depth-5 value control: the criterion says the value must still be 7, not just
# that the compiler survived. Run in --run for every shape at N=5.
Write-Host ''
Write-Host 'value controls at depth 5 (--run, want 7):'
$valueOk = $true
foreach ($shape in $shapes) {
    $source = & $shape.Builder -N 5
    $r = Invoke-ShapeOnce -Source $source -Mode '--run'
    $ok = ($r.Exit -eq 0 -and $r.Output -eq '7')
    if (-not $ok) { $valueOk = $false }
    Write-Host ('{0,-11} exit={1,-6} got={2} want=7  {3}' -f $shape.Name, $r.Exit, $r.Output, $(if ($ok) { 'PASS' } else { 'FAIL' }))
}

if ($OutJson) {
    $payload = [pscustomobject]@{
        compiler = $CppCompiler
        max = $Max
        measuredAt = (Get-Date).ToString('o')
        rows = $rows.ToArray()
        depth5ValuesOk = $valueOk
    }
    [System.IO.File]::WriteAllText($OutJson, ($payload | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
    Write-Host "wrote $OutJson"
}

Write-Host "t117ef probe workdir: $WorkDir"
exit 0
