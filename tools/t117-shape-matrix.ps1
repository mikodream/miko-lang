<#
tools/t117-shape-matrix.ps1 - shape matrix for the T117 stack-overflow family.

Background
----------
T117 measured that the crash point depends on the SHAPE of the expression, not just
the number of terms: `cp >= N && cp <= N+5` broke at 72 terms while a simple `||`
broke at 74. A criterion written only as "N terms must compile" therefore passes or
fails for the wrong reason. This script writes the shapes down explicitly.

Two blocks
----------
1. Shape matrix: 8 shapes x 2 modes (--compile, --run) at -Terms (default 500).
   Seven shapes are binary-expression shapes owned by T117b; the eighth is the
   unary chain owned by T117d. Both groups are now FIXED: every one of the 16
   cells must pass, and the script exits non-zero if any of them does not.
2. Arithmetic criteria added by T117b: + - * / % at -LongTerms (default 1200),
   '-' associativity against a hand-nested expression, mixed precedence, and explicit
   negative controls so a wrong fold cannot pass.
3. Unary criteria added by T117d: the long '!' chain, its odd/even negative
   control, `!!x` semantics, and a unary '-' chain at -Terms and -Terms+1.

Exit codes
----------
A stack overflow is exit -1073741571 (0xC00000FD, STATUS_STACK_OVERFLOW). A plain
"exit != 0" check would score it the same as a diagnostic, so every cell records
the exact number and a crash is tagged SEPARATELY from a rejection.

Usage
-----
  pwsh -NoProfile -File tools/t117-shape-matrix.ps1 -RepoRoot <abs path>
  pwsh -NoProfile -File tools/t117-shape-matrix.ps1 -RepoRoot <abs path> -CppCompiler <path>

Exit 0 when every shape cell and every long/unary criterion passes; 1 otherwise.
A regression in the unary group is no longer reported as an expected red.
#>

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$CppCompiler = "",
    [int]$Terms = 500,
    [int]$LongTerms = 1200,
    [int]$NestedDepth = 60,
    # T117e / T117f: depth for the mixed access chain. Capped well under the parser's
    # own nested-literal ceiling (measured 254 / first bad 255 in --debug-ast), which is
    # upstream of the access spine and is registered separately as T121.
    [int]$MixedTerms = 200,
    [string]$WorkDir = ""
)

$ErrorActionPreference = "Stop"
if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Script -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $false
}

$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

if (-not $CppCompiler) {
    foreach ($relative in @('build-vs-llvm/Release/miko.exe', 'build/Release/miko.exe')) {
        $candidate = Join-Path $RepoRoot $relative
        if (Test-Path -LiteralPath $candidate) { $CppCompiler = $candidate; break }
    }
}
if (-not $CppCompiler -or -not (Test-Path -LiteralPath $CppCompiler)) {
    throw "t117-shape-matrix: no C++ compiler found; pass -CppCompiler explicitly."
}
$CppCompiler = (Resolve-Path -LiteralPath $CppCompiler).Path

if (-not $WorkDir) { $WorkDir = Join-Path $RepoRoot 'out/t117-shape-matrix' }
$WorkDir = Join-Path $WorkDir ([guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

$CrashExit = -1073741571

$script:cells = New-Object System.Collections.Generic.List[object]
$script:extra = New-Object System.Collections.Generic.List[object]

function Add-Cell {
    param(
        [string]$Group, [string]$Name, [string]$Mode, [string]$Owner,
        [int]$ExitCode, [string]$Output, [string]$Want
    )
    $crashed = ($ExitCode -eq $CrashExit)
    $ok = (-not $crashed) -and ($ExitCode -eq 0) -and ($Output -eq $Want)
    $state = if ($ok) { 'PASS' } elseif ($crashed) { 'CRASH' } else { 'FAIL' }
    $script:cells.Add([pscustomobject]@{
        Group = $Group; Name = $Name; Mode = $Mode; Owner = $Owner
        Exit = $ExitCode; Output = $Output; Want = $Want; State = $state
    })
}

function Add-Extra {
    param([string]$Name, [string]$Owner, [int]$ExitCode, [string]$Output, [string]$Want, [string]$Note)
    $crashed = ($ExitCode -eq $CrashExit)
    $ok = (-not $crashed) -and ($ExitCode -eq 0) -and ($Output -eq $Want)
    $state = if ($ok) { 'PASS' } elseif ($crashed) { 'CRASH' } else { 'FAIL' }
    $script:extra.Add([pscustomobject]@{
        Name = $Name; Owner = $Owner; Exit = $ExitCode; Output = $Output
        Want = $Want; State = $state; Note = $Note
    })
}

# For assertions whose criterion is a THRESHOLD, not an equality.
#
# Add-Extra scores "Output == Want", which is right for a cell that prints a value and
# wrong for "the ceiling is at least N": Want is then prose and the comparison can never
# hold, so a correct reading is recorded as FAIL. That happened here - mixed_ceiling
# reported ok=True and still failed - and the failure was in the instrument, not in the
# compiler. This records the predicate's verdict directly and keeps the observed number
# in Output for the report.
function Add-Check {
    param([string]$Name, [string]$Owner, [bool]$Passed, [string]$Observed, [string]$Want, [string]$Note)
    $state = if ($Passed) { 'PASS' } else { 'FAIL' }
    $script:extra.Add([pscustomobject]@{
        Name = $Name; Owner = $Owner; Exit = $(if ($Passed) { 0 } else { 1 }); Output = $Observed
        Want = $Want; State = $state; Note = $Note
    })
}

function Write-Source {
    param([string]$Name, [string]$Body)
    $path = Join-Path $WorkDir "$Name.miko"
    [System.IO.File]::WriteAllText($path, $Body, [System.Text.UTF8Encoding]::new($false))
    return $path
}

function Invoke-Compile {
    param([string]$Path, [string]$Prefix)
    $ll = Join-Path $WorkDir "$Prefix.ll"
    $null = & $CppCompiler $Path '--compile' '--emit-ir' '-o' $ll 2>&1
    $code = $LASTEXITCODE
    return @{ Exit = $code; Ll = $ll }
}

function Invoke-Run {
    param([string]$Path)
    $raw = & $CppCompiler $Path '--run' 2>&1 | Out-String
    $code = $LASTEXITCODE
    $text = ($raw -split "`r?`n" | Where-Object { $_ -ne '' } | Select-Object -Last 1)
    return @{ Exit = $code; Output = if ($null -eq $text) { '' } else { $text.Trim() } }
}

# ---------------------------------------------------------------- shape matrix
$orSimple   = (1..$Terms | ForEach-Object { '1==1' }) -join ' || '
$orCompound = (1..$Terms | ForEach-Object { '(1 >= 0 && 1 <= 5)' }) -join ' || '
$andSimple  = (1..$Terms | ForEach-Object { '1==1' }) -join ' && '
$plus       = (1..$Terms | ForEach-Object { '1' }) -join ' + '
$mul        = (1..$Terms | ForEach-Object { '1' }) -join ' * '
$eqOr       = (1..$Terms | ForEach-Object { '1 == 1' }) -join ' || '
$unary      = ('!' * $Terms) + 'true'
$nested     = '0'
for ($i = 0; $i -lt $NestedDepth; $i++) { $nested = '(' + $nested + ' + 1)' }

# T117e / T117f: the index spine and the field spine. Both are chains of nodes that
# each have exactly one child that continues the chain, so both are N levels of
# emitExpr/inferExpr recursion. Measured before the fix: 83 for each in
# --debug-types. The mixed shape (`c.a[0][0]...`) is one FieldAccessExpr under N
# IndexExpr levels, so it crosses both kinds on a single spine; before the fix it
# broke at 81, i.e. EARLIER than either pure spine, which is what a fix that only
# flattens one node kind leaves behind.
$idxLines = New-Object System.Collections.Generic.List[string]
$idxLines.Add('fn main() {')
$idxLines.Add('    let a0 = 7;')
for ($i = 1; $i -le $Terms; $i++) { $idxLines.Add("    let a$i = [a$($i-1)];") }
$idxLines.Add("    let v = a$Terms$('[0]' * $Terms);")
$idxLines.Add('    print(to_string_i64(v));')
$idxLines.Add('}')
$indexShape = $idxLines -join "`n"

$fldLines = New-Object System.Collections.Generic.List[string]
$fldLines.Add('struct S0 { v: i32; }')
for ($i = 1; $i -le $Terms; $i++) { $fldLines.Add("struct S$i { f: S$($i-1); }") }
$fldLines.Add('fn main() {')
$fldLines.Add('    let s0: S0 = S0 { v: 7 };')
for ($i = 1; $i -le $Terms; $i++) { $fldLines.Add("    let s$i : S$i = S$i { f: s$($i-1) };") }
$fldLines.Add("    let v = s$Terms$('.f' * $Terms).v;")
$fldLines.Add('    print(to_string_i64(v));')
$fldLines.Add('}')
$fieldShape = $fldLines -join "`n"

# Mixed needs a nested array TYPE for `a`, and the element type has to be built one
# level at a time: the literal `[[[i32; 1]; 1]; 1]` is rejected by the parser.
#
# Mixed is measured at -MixedTerms (default 200), NOT at -Terms, and the reason is a
# measured fact rather than a convenience: a nested array literal of depth 255 already
# kills the PARSER (--debug-ast crashes at 255, passes at 254), which is upstream of
# every layer this task touches. At -Terms=500 a mixed cell would therefore be red for
# a parser reason, and a gate that is red for an unrelated reason teaches nothing. The
# access-spine criterion for mixed is asserted separately, against the pure spines, at
# the longest depth the parser allows.
$mixedType = 'i32'
$mixedValue = '7'
for ($i = 0; $i -lt $MixedTerms; $i++) { $mixedType = "[$mixedType; 1]"; $mixedValue = "[$mixedValue]" }
$mixedShape = @"
struct Cell { a: $mixedType; }
fn main() {
    let c: Cell = Cell { a: $mixedValue };
    let v = c.a$('[0]' * $MixedTerms);
    print(to_string_i64(v));
}
"@

$shapes = @(
    @{ Name = 'or_simple';   Body = "fn main() { let v = $orSimple; print(v); }";   Want = 'true';        Owner = 'T117b' },
    @{ Name = 'or_compound'; Body = "fn main() { let v = $orCompound; print(v); }"; Want = 'true';        Owner = 'T117b' },
    @{ Name = 'and_simple';  Body = "fn main() { let v = $andSimple; print(v); }";  Want = 'true';        Owner = 'T117b' },
    @{ Name = 'plus';        Body = "fn main() { let v = $plus; print(to_string_i64(v)); }"; Want = "$Terms"; Owner = 'T117b' },
    @{ Name = 'mul';         Body = "fn main() { let v = $mul; print(to_string_i64(v)); }";  Want = '1';            Owner = 'T117b' },
    @{ Name = 'eq_or';       Body = "fn main() { let v = $eqOr; print(v); }";       Want = 'true';        Owner = 'T117b' },
    @{ Name = 'unary';       Body = "fn main() { let v = $unary; print(v); }";      Want = $(if ($Terms % 2 -eq 0) { 'true' } else { 'false' }); Owner = 'T117d' },
    @{ Name = 'index';       Body = $indexShape; Want = '7'; Owner = 'T117e' },
    @{ Name = 'field';       Body = $fieldShape; Want = '7'; Owner = 'T117f' },
    @{ Name = 'mixed';       Body = $mixedShape; Want = '7'; Owner = 'T117ef' },
    @{ Name = 'nested60';    Body = "fn main() { let v = $nested; print(to_string_i64(v)); }"; Want = "$NestedDepth"; Owner = 'T117b' }
)

Write-Host "shape matrix: compiler=$CppCompiler terms=$Terms nested=$NestedDepth"
Write-Host ('{0,-12} {1,-10} {2,-7} {3,-8} {4,-9} {5}' -f 'shape','mode','owner','state','exit','stdout')
foreach ($shape in $shapes) {
    $path = Write-Source -Name "shape_$($shape.Name)" -Body $shape.Body
    $compiled = Invoke-Compile -Path $path -Prefix "shape_$($shape.Name)"
    $llOk = (Test-Path -LiteralPath $compiled.Ll)
    $compileState = if ($compiled.Exit -eq 0 -and $llOk) { 'PASS' } elseif ($compiled.Exit -eq $CrashExit) { 'CRASH' } else { 'FAIL' }
    $script:cells.Add([pscustomobject]@{
        Group = 'shape'; Name = $shape.Name; Mode = '--compile'; Owner = $shape.Owner
        Exit = $compiled.Exit; Output = $(if ($llOk) { 'ir written' } else { 'no ir' })
        Want = 'ir written'; State = $compileState
    })
    Write-Host ('{0,-12} {1,-10} {2,-7} {3,-8} {4,-9} {5}' -f $shape.Name,'--compile',$shape.Owner,$compileState,$compiled.Exit,$(if ($llOk) { 'ir written' } else { 'no ir' }))

    $ran = Invoke-Run -Path $path
    Add-Cell -Group 'shape' -Name $shape.Name -Mode '--run' -Owner $shape.Owner -ExitCode $ran.Exit -Output $ran.Output -Want $shape.Want
    Write-Host ('{0,-12} {1,-10} {2,-7} {3,-8} {4,-9} {5}' -f $shape.Name,'--run',$shape.Owner,($script:cells[-1].State),$ran.Exit,$ran.Output)
}

$b = @($script:cells | Where-Object { $_.Group -eq 'shape' -and $_.Owner -eq 'T117b' })
$d = @($script:cells | Where-Object { $_.Group -eq 'shape' -and $_.Owner -eq 'T117d' })
$e = @($script:cells | Where-Object { $_.Group -eq 'shape' -and $_.Owner -eq 'T117e' })
$f = @($script:cells | Where-Object { $_.Group -eq 'shape' -and $_.Owner -eq 'T117f' })
$m = @($script:cells | Where-Object { $_.Group -eq 'shape' -and $_.Owner -eq 'T117ef' })
$bPass = @($b | Where-Object State -eq 'PASS').Count
$dPass = @($d | Where-Object State -eq 'PASS').Count
$ePass = @($e | Where-Object State -eq 'PASS').Count
$fPass = @($f | Where-Object State -eq 'PASS').Count
$mPass = @($m | Where-Object State -eq 'PASS').Count
Write-Host "shape matrix: T117b binary $bPass/$($b.Count); T117d unary $dPass/$($d.Count); T117e index $ePass/$($e.Count); T117f field $fPass/$($f.Count); T117ef mixed $mPass/$($m.Count); total $($bPass+$dPass+$ePass+$fPass+$mPass)/$($script:cells.Count)"

# ------------------------------------------------- T117b long arithmetic criteria
Write-Host ''
Write-Host "long arithmetic: terms=$LongTerms"

function Check-Long {
    param([string]$Name, [string]$Body, [string]$Want, [string]$Note, [string]$Owner = 'T117b')
    $path = Write-Source -Name "long_$Name" -Body $Body
    $c = Invoke-Compile -Path $path -Prefix "long_$Name"
    $cState = if ($c.Exit -eq 0 -and (Test-Path -LiteralPath $c.Ll)) { 'PASS' } elseif ($c.Exit -eq $CrashExit) { 'CRASH' } else { 'FAIL' }
    Add-Extra -Name "$Name/compile" -Owner $Owner -ExitCode $c.Exit -Output $(if ($cState -eq 'PASS') { 'ir written' } else { 'no ir' }) -Want 'ir written' -Note $Note
    $r = Invoke-Run -Path $path
    Add-Extra -Name "$Name/run" -Owner $Owner -ExitCode $r.Exit -Output $r.Output -Want $Want -Note $Note
    Write-Host ('{0,-24} compile={1,-5} exit={2,-11} run={3,-5} exit={4,-11} got={5} want={6}' -f `
        $Name, $cState, $c.Exit, $script:extra[-1].State, $r.Exit, $r.Output, $Want)
}

$ones = 1..$LongTerms
$plusLong  = ($ones | ForEach-Object { '1' }) -join ' + '
$mulLong   = ($ones | ForEach-Object { '1' }) -join ' * '
$minusLong = "10" + (($ones | ForEach-Object { ' - 1' }) -join '')
$divLong   = "$LongTerms" + (($ones | ForEach-Object { ' / 1' }) -join '')
# 1200 % 7 = 3, then 3 % 7 = 3 for every later term.
$remLong   = "$LongTerms" + (($ones | ForEach-Object { ' % 7' }) -join '')

Check-Long -Name 'plus_1200' -Body "fn main() { print(to_string_i64($plusLong)); }" -Want "$LongTerms" -Note '+ chain'
Check-Long -Name 'mul_1200'  -Body "fn main() { print(to_string_i64($mulLong)); }"  -Want '1' -Note '* chain'
Check-Long -Name 'minus_1200' -Body "fn main() { print(to_string_i64($minusLong)); }" -Want "$($LongTerms * -1 + 10)" -Note '- chain, left associative'
Check-Long -Name 'div_1200'  -Body "fn main() { print(to_string_i64($divLong)); }"  -Want "$LongTerms" -Note '/ chain'
Check-Long -Name 'rem_1200'  -Body "fn main() { print(to_string_i64($remLong)); }"  -Want "$($LongTerms % 7)" -Note '% chain'

# Hand-nested '-' control. Deliberately at -NestedDepth, not -LongTerms: explicit
# left-nested parentheses are the RIGHT-recursion shape, which is a different
# recursion from the left-deep spine this task fixes and still overflows at 1200.
# At 60 it must answer identically to the flat chain of the same length, while the
# 1200-term flat chain above is checked against the arithmetic oracle -1190.
$nestedMinus = '10'
foreach ($i in (1..$NestedDepth)) { $nestedMinus = '(' + $nestedMinus + ' - 1)' }
Check-Long -Name "minus_hand_nested_$NestedDepth" -Body "fn main() { print(to_string_i64($nestedMinus)); }" -Want "$($NestedDepth * -1 + 10)" -Note 'hand-nested left-deep control, matched to flat chain of same length'
$flatNested = "10" + ((1..$NestedDepth | ForEach-Object { ' - 1' }) -join '')
Check-Long -Name "minus_flat_$NestedDepth" -Body "fn main() { print(to_string_i64($flatNested)); }" -Want "$($NestedDepth * -1 + 10)" -Note 'flat chain of same length; must equal the hand-nested control'

$plain3  = Write-Source -Name 'assoc_plain3' -Body 'fn main() { print(to_string_i64(10 - 1 - 1)); }'
$right3  = Write-Source -Name 'assoc_right3' -Body 'fn main() { print(to_string_i64(10 - (1 - 1))); }'
$p3 = Invoke-Run -Path $plain3
$r3 = Invoke-Run -Path $right3
Add-Extra -Name 'minus_plain_3' -Owner 'T117b' -ExitCode $p3.Exit -Output $p3.Output -Want '8' -Note 'negative control: left associative'
Add-Extra -Name 'minus_right_3' -Owner 'T117b' -ExitCode $r3.Exit -Output $r3.Output -Want '10' -Note 'negative control: right nested, must differ'
$assocSensitive = ($p3.Output -ne $r3.Output)
Write-Host ('{0,-24} plain={1} right={2} distinguishable={3}' -f 'assoc negative control',$p3.Output,$r3.Output,$assocSensitive)

# Mixed precedence: a+b*c = 7, (a+b)*c = 9. A flatten that swallowed the right
# subtree's '*' would print 9, so the expected value must be 7, not just "compiles".
$mixedUnit = '(a + b * c)'
$mixedLong = (1..$LongTerms | ForEach-Object { $mixedUnit }) -join ' + '
$mixedWant = $LongTerms * 7
Check-Long -Name 'mixed_precedence_1200' -Body "fn main() { let a = 1; let b = 2; let c = 3; print(to_string_i64($mixedLong)); }" -Want "$mixedWant" -Note 'a+b*c = 7; wrong fold would be 9'
$mix3 = Write-Source -Name 'mixed_unit' -Body 'fn main() { let a = 1; let b = 2; let c = 3; print(to_string_i64(a + b * c)); }'
$m3 = Invoke-Run -Path $mix3
Add-Extra -Name 'mixed_precedence_unit' -Owner 'T117b' -ExitCode $m3.Exit -Output $m3.Output -Want '7' -Note 'same-shape short control; wrong fold gives 9'
Write-Host ('{0,-24} got={1} want=7 (wrong fold would be 9)' -f 'mixed precedence unit',$m3.Output)

# ------------------------------------------------------------ T117d unary criteria
# The shape matrix already covers `!` x Terms in both modes at 500. A chain that
# only passes at 500 would have left the ceiling there, so the long criterion is
# x LongTerms (1200). Parity, `!!x` and the unary '-' chain are separate because
# one operator's spine cannot prove another operator's fold direction.
Write-Host ''
Write-Host "unary criteria: terms=$Terms long=$LongTerms"

$bangLong = ('!' * $LongTerms) + 'true'
$bangLongWant = if ($LongTerms % 2 -eq 0) { 'true' } else { 'false' }
Check-Long -Name "bang_$LongTerms" -Body "fn main() { let v = $bangLong; print(v); }" -Want $bangLongWant -Owner 'T117d' -Note 'unary ! spine at long length'

# Odd count is the negative control for an "even means unchanged" claim. Without
# it a fold that always printed the operand's value would pass everything above.
$oddTerms = $Terms + 1
$bangOdd = ('!' * $oddTerms) + 'true'
$bangOddWant = if ($oddTerms % 2 -eq 0) { 'true' } else { 'false' }
Check-Long -Name "bang_$oddTerms" -Body "fn main() { let v = $bangOdd; print(v); }" -Want $bangOddWant -Owner 'T117d' -Note 'odd count must differ from the even chain'

foreach ($literal in @('true', 'false')) {
    Check-Long -Name "bang_bang_$literal" -Body "fn main() { let x = $literal; print(!!x); }" -Want $literal -Owner 'T117d' -Note 'two negations restore the original value'
}

$minusChain = '-' * $Terms
$minusWant = if ($Terms % 2 -eq 0) { '7' } else { '-7' }
Check-Long -Name "minus_chain_$Terms" -Body "fn main() { let x = 7; let v = $minusChain x; print(to_string_i64(v)); }" -Want $minusWant -Owner 'T117d' -Note 'unary minus spine, even count returns x'

$minusOdd = '-' * $oddTerms
$minusOddWant = if ($oddTerms % 2 -eq 0) { '7' } else { '-7' }
Check-Long -Name "minus_chain_$oddTerms" -Body "fn main() { let x = 7; let v = $minusOdd x; print(to_string_i64(v)); }" -Want $minusOddWant -Owner 'T117d' -Note 'odd unary minus count must differ'

# ------------------------------------------------- T117e / T117f access criteria
# The shape matrix covers each access spine at -Terms in both modes. These are the
# long lengths and the criteria that a single number cannot express.
Write-Host ''
Write-Host "access criteria: terms=$Terms long=$LongTerms mixed=$MixedTerms"

$idxLongLines = New-Object System.Collections.Generic.List[string]
$idxLongLines.Add('fn main() {')
$idxLongLines.Add('    let a0 = 7;')
for ($i = 1; $i -le $LongTerms; $i++) { $idxLongLines.Add("    let a$i = [a$($i-1)];") }
$idxLongLines.Add("    let v = a$LongTerms$('[0]' * $LongTerms);")
$idxLongLines.Add('    print(to_string_i64(v));')
$idxLongLines.Add('}')
Check-Long -Name "index_$LongTerms" -Body ($idxLongLines -join "`n") -Want '7' -Owner 'T117e' -Note 'index spine at long length'

$fldLongLines = New-Object System.Collections.Generic.List[string]
$fldLongLines.Add('struct S0 { v: i32; }')
for ($i = 1; $i -le $LongTerms; $i++) { $fldLongLines.Add("struct S$i { f: S$($i-1); }") }
$fldLongLines.Add('fn main() {')
$fldLongLines.Add('    let s0: S0 = S0 { v: 7 };')
for ($i = 1; $i -le $LongTerms; $i++) { $fldLongLines.Add("    let s$i : S$i = S$i { f: s$($i-1) };") }
$fldLongLines.Add("    let v = s$LongTerms$('.f' * $LongTerms).v;")
$fldLongLines.Add('    print(to_string_i64(v));')
$fldLongLines.Add('}')
Check-Long -Name "field_$LongTerms" -Body ($fldLongLines -join "`n") -Want '7' -Owner 'T117f' -Note 'field spine at long length'

# The mixed shape is asserted against the PURE spines, not against a fixed number.
#
# Before the fix the pure spines broke at 83 and mixed at 81: mixed was the earliest
# because one spine crossed two node kinds and each kind paid its own frame. After a
# correct fix mixed must not be the earliest. This is the criterion that goes red for
# a half-fix (flatten IndexExpr only, or FieldAccessExpr only), which a bare
# "mixed passes at N" cell cannot detect. Both probes use the same binary, so the
# comparison is apples to apples.
function Measure-Ceiling {
    param([scriptblock]$Build, [string]$Want, [int]$Cap)
    $lo = 0
    $n = 1
    while ($n -le $Cap) {
        $src = & $Build $n
        $path = Write-Source -Name "ceil_$([guid]::NewGuid().ToString('N'))" -Body $src
        $r = Invoke-Run -Path $path
        if ($r.Exit -eq 0 -and $r.Output -eq $Want) { $lo = $n } else { break }
        $n = if ($n -ge 64) { $n + [math]::Ceiling($n / 2) } else { $n + 1 }
    }
    if ($n -gt $Cap) { return $Cap }
    $hi = [math]::Min($n, $Cap)
    while ($hi - $lo -gt 1) {
        $mid = [int](($lo + $hi) / 2)
        $src = & $Build $mid
        $path = Write-Source -Name "ceil_$([guid]::NewGuid().ToString('N'))" -Body $src
        $r = Invoke-Run -Path $path
        if ($r.Exit -eq 0 -and $r.Output -eq $Want) { $lo = $mid } else { $hi = $mid }
    }
    return $lo
}

$buildIndexCeil = { param($n) $l = New-Object System.Collections.Generic.List[string]; $l.Add('fn main() {'); $l.Add('    let a0 = 7;'); for ($i = 1; $i -le $n; $i++) { $l.Add("    let a$i = [a$($i-1)];") }; $l.Add("    let v = a$n$('[0]' * $n);"); $l.Add('    print(to_string_i64(v));'); $l.Add('}'); $l -join "`n" }
$buildFieldCeil = { param($n) $l = New-Object System.Collections.Generic.List[string]; $l.Add('struct S0 { v: i32; }'); for ($i = 1; $i -le $n; $i++) { $l.Add("struct S$i { f: S$($i-1); }") }; $l.Add('fn main() {'); $l.Add('    let s0: S0 = S0 { v: 7 };'); for ($i = 1; $i -le $n; $i++) { $l.Add("    let s$i : S$i = S$i { f: s$($i-1) };") }; $l.Add("    let v = s$n$('.f' * $n).v;"); $l.Add('    print(to_string_i64(v));'); $l.Add('}'); $l -join "`n" }
$buildMixedCeil = { param($n) $t = 'i32'; $v = '7'; for ($i = 0; $i -lt $n; $i++) { $t = "[$t; 1]"; $v = "[$v]" }; "struct Cell { a: $t; }`nfn main() {`n    let c: Cell = Cell { a: $v };`n    let v = c.a$('[0]' * $n);`n    print(to_string_i64(v));`n}" }

# Cap the pure spines at a length that finishes quickly; the claim is only about
# ORDER (mixed must not be the earliest), not about reaching a particular number.
$CeilCap = 600
$indexCeil = Measure-Ceiling -Build $buildIndexCeil -Want '7' -Cap $CeilCap
$fieldCeil = Measure-Ceiling -Build $buildFieldCeil -Want '7' -Cap $CeilCap
$mixedCeil = Measure-Ceiling -Build $buildMixedCeil -Want '7' -Cap $CeilCap
# The mixed criterion: `mixed >= 252` (its measured ceiling) AND `>= 81` (the measured
# pre-fix value).
#
# 252 is the parser ceiling FOR THIS SHAPE, not a limit of the access spine: mixed needs
# a nested array TYPE (`a: [[[…]]]`) plus an access chain, so it enters parseTypeName
# through two more doors than a bare literal does. The bare nested literal's parser
# ceiling is 254, and the two are NOT the same quantity - a matrix that equated them
# would read the 2-level gap as a regression. The gap itself is registered as T121
# (parser array-type recursion), outside this task.
#
# Do not "fix" a red here by lowering the number: the number was measured
# (`250 = 0`, `252 = 0`, `253 = crash`, `254 = crash`, `--debug-ast` dying at the same
# depths), and a gate that is quietly re-fitted to the observation stops being a gate.
$PreFixMixedCeiling = 81
$MixedFloor = 252
$mixedOk = ($mixedCeil -ge $PreFixMixedCeiling) -and ($mixedCeil -ge $MixedFloor)
Add-Check -Name 'mixed_ceiling' -Owner 'T117ef' -Passed $mixedOk -Observed "$mixedCeil" `
    -Want ">= $MixedFloor and >= $PreFixMixedCeiling (pre-fix)" `
    -Note "mixed ceiling $mixedCeil; pre-fix 81; pure spines $pureFloor (index $indexCeil, field $fieldCeil). 252 is mixed's PARSER ceiling (parseTypeName + access chain, two entries); the bare nested literal's parser ceiling is 254 - different quantities, gap registered as T121"
Write-Host ('{0,-24} index={1} field={2} mixed={3} (pre-fix 81, floor {4}=mixed parser ceiling; bare literal parser ceiling 254, T121) ok={5}' -f 'access ceiling', $indexCeil, $fieldCeil, $mixedCeil, $MixedFloor, $mixedOk)

# Negative control for the fold's EVALUATION ORDER.
#
# An access chain evaluates target first, then its index operand, innermost level
# first: `a[f(0)][f(1)][f(2)]` prints 0 1 2. A fold that collected every index up
# front and then walked the spine would produce the same VALUE and a different
# program. The first cell asserts the correct sequence; the second asserts that the
# reordered source produces a DIFFERENT sequence, so the first cell cannot pass for
# the trivial reason "the indices were constants and nothing was observable".
$orderProbe = @'
fn f(n: i64): i64 {
    print(to_string_i64(n));
    return 0;
}
fn main() {
    let a = [[[7]]];
    let v = a[f(0)][f(1)][f(2)];
    print(to_string_i64(v));
}
'@
$orderWrong = @'
fn f(n: i64): i64 {
    print(to_string_i64(n));
    return 0;
}
fn main() {
    let i0 = f(2);
    let i1 = f(1);
    let i2 = f(0);
    let a = [[[7]]];
    let v = a[i2][i1][i0];
    print(to_string_i64(v));
}
'@
$pOrder = Write-Source -Name 'order_probe' -Body $orderProbe
$pWrong = Write-Source -Name 'order_wrong' -Body $orderWrong
# Invoke-Run keeps only the LAST line, which is right for a single-value shape and
# wrong here: the sequence IS the evidence, so the full stdout is captured.
$orderRaw = & $CppCompiler $pOrder '--run' 2>&1 | Out-String
$orderExit = $LASTEXITCODE
$orderText = (($orderRaw -split "`r?`n") | Where-Object { $_ -ne '' } | ForEach-Object { $_.Trim() }) -join ' '
$wrongRaw = & $CppCompiler $pWrong '--run' 2>&1 | Out-String
$wrongExit = $LASTEXITCODE
$wrongText = (($wrongRaw -split "`r?`n") | Where-Object { $_ -ne '' } | ForEach-Object { $_.Trim() }) -join ' '
$orderOk = ($orderExit -eq 0 -and $orderText -eq '0 1 2 7')
# The control is green only when the reordered source prints EXACTLY the other order.
# "merely different" would also be satisfied by garbage, which would make the cell look
# discriminating for the wrong reason.
$wrongDiffers = ($wrongExit -eq 0 -and $wrongText -eq '2 1 0 7')
# Add-Extra scores a cell by "exit 0 and Output == Want", so a control whose Want is
# the prose "differs from ..." can never pass OR fail meaningfully. The control asserts
# the reordered source's exact sequence instead: that string is the wrong order, so the
# cell is green only when the reordered program really is distinguishable, and it goes
# red if the two programs ever print the same thing (which would make the order
# criterion vacuous).
Add-Extra -Name 'access_order' -Owner 'T117ef' -ExitCode $(if ($orderOk) { 0 } else { $orderExit }) -Output $orderText -Want '0 1 2 7' -Note 'target then index, innermost first'
Add-Check -Name 'access_order_control' -Owner 'T117ef' -Passed $wrongDiffers -Observed $wrongText `
    -Want 'a different sequence from access_order (2 1 0 7)' `
    -Note 'reordered source prints the other order, so the order criterion is not vacuous'
Write-Host ('{0,-24} got=[{1}] want=[0 1 2 7]  reordered=[{2}] distinguishes={3}' -f 'access evaluation order', $orderText, $wrongText, $wrongDiffers)

# Registered, not fixed here: mixed at -Terms is bounded by the PARSER's nested
# array-literal ceiling, which is upstream of every layer this task changes. The
# evidence is that --debug-ast - the stage that stops before sema - dies at the same
# depth. Recorded as a cell so the next reader does not re-diagnose it as a spine
# regression; it asserts the PARSER behaviour, so it is green when the parser is the
# bottom and red if that ever stops being true.
$mixed500Type = 'i32'
$mixed500Value = '7'
for ($i = 0; $i -lt $Terms; $i++) { $mixed500Type = "[$mixed500Type; 1]"; $mixed500Value = "[$mixed500Value]" }
$pMixed500 = Write-Source -Name 'mixed_500_parser' -Body "struct Cell { a: $mixed500Type; }`nfn main() {`n    let c: Cell = Cell { a: $mixed500Value };`n    let v = c.a$('[0]' * $Terms);`n    print(to_string_i64(v));`n}"
$null = & $CppCompiler $pMixed500 '--debug-ast' 2>&1
$astExit = $LASTEXITCODE
$null = & $CppCompiler $pMixed500 '--compile' '--emit-ir' '-o' (Join-Path $WorkDir 'mixed500.ll') 2>&1
$compileExit = $LASTEXITCODE
$parserIsBottom = ($astExit -eq $CrashExit) -and ($compileExit -eq $CrashExit)
Add-Check -Name 'mixed_500_parser_limit' -Owner 'T117ef' -Passed $parserIsBottom `
    -Observed "debug-ast=$astExit compile=$compileExit" -Want "both $CrashExit (parser is the bottom)" `
    -Note 'registered T121: nested array literal/type recursion in the parser; not an access-spine defect. Red if the parser stops being the bottom, which would mean the access spine became it again'
Write-Host ('{0,-24} --debug-ast={1} --compile={2}  (registered T121, not this task)' -f 'mixed at 500', $astExit, $compileExit)


$allExtra = $script:extra.ToArray()
$extraPass = @($allExtra | Where-Object State -eq 'PASS').Count
Write-Host ''
Write-Host "long criteria: $extraPass/$($allExtra.Count) cells pass (T117b + T117d)"
Write-Host "t117-shape-matrix workdir: $WorkDir"

if (-not $assocSensitive) {
    Write-Host 't117-shape-matrix: FAIL: the associativity negative controls agreed; the check is vacuous'
    exit 1
}
$failed = @($script:cells.ToArray() + $allExtra | Where-Object { $_.State -ne 'PASS' })
if ($failed.Count -gt 0) {
    Write-Host "t117-shape-matrix: FAIL: $($failed.Count) cells did not pass"
    foreach ($cell in $failed) {
        Write-Host ("  {0} state={1} owner={2} exit={3} got='{4}' want='{5}'" -f `
            $cell.Name, $cell.State, $cell.Owner, $cell.Exit, $cell.Output, $cell.Want)
    }
    exit 1
}
Write-Host "t117-shape-matrix: OK: all $($script:cells.Count) shape cells and all $($allExtra.Count) long/unary/access criteria pass"
exit 0
