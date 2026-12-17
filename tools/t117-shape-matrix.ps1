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

$shapes = @(
    @{ Name = 'or_simple';   Body = "fn main() { let v = $orSimple; print(v); }";   Want = 'true';        Owner = 'T117b' },
    @{ Name = 'or_compound'; Body = "fn main() { let v = $orCompound; print(v); }"; Want = 'true';        Owner = 'T117b' },
    @{ Name = 'and_simple';  Body = "fn main() { let v = $andSimple; print(v); }";  Want = 'true';        Owner = 'T117b' },
    @{ Name = 'plus';        Body = "fn main() { let v = $plus; print(to_string_i64(v)); }"; Want = "$Terms"; Owner = 'T117b' },
    @{ Name = 'mul';         Body = "fn main() { let v = $mul; print(to_string_i64(v)); }";  Want = '1';            Owner = 'T117b' },
    @{ Name = 'eq_or';       Body = "fn main() { let v = $eqOr; print(v); }";       Want = 'true';        Owner = 'T117b' },
    @{ Name = 'unary';       Body = "fn main() { let v = $unary; print(v); }";      Want = $(if ($Terms % 2 -eq 0) { 'true' } else { 'false' }); Owner = 'T117d' },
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
$bPass = @($b | Where-Object State -eq 'PASS').Count
$dPass = @($d | Where-Object State -eq 'PASS').Count
Write-Host "shape matrix: T117b binary shapes $bPass/$($b.Count); T117d unary $dPass/$($d.Count); total $($bPass+$dPass)/$($script:cells.Count)"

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

# ---------------------------------------------------------------------- summary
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
Write-Host 't117-shape-matrix: OK: all 16 shape cells and all long/unary criteria pass'
exit 0
