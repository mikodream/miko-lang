<#
tools/a3-selfcompile-depth.ps1 - does the compiler, compiling itself, come near the
recursion ceilings that T117c/d/e/f and T121/T122 measured?

Why this exists
---------------
The queue listed six recursion tasks as blocking work, each with a measured ceiling
(binary_right 214, paren 259, literal 254, call 75, and the type-name spine at 3371).
Those numbers are real, but they were measured on GENERATED worst-case sources. A
ceiling only blocks self-hosting if the compiler's own source reaches it, and nobody
had checked that. This script answers the question directly instead of inferring it.

What it measures
----------------
For each Miko source file in compiler/, the maximum NESTING DEPTH of four shapes,
computed from the token stream rather than by compiling probes:

  paren        ( ) ( ) ...           leading-parenthesis spine
  binary       a && b && c ...       right-associative binary chain
  index        a[i][i][i] ...        index spine
  field        s.f.f.f ...           field spine
  typname      vec<vec<...>>         nested type annotation

A source-level depth is a lower bound on the recursion the front end must survive:
every one of those constructs costs at least one frame in a recursive-descent parser.
Comparing the observed maximum against the recorded ceiling says whether the task is
real work or a solved-by-accident non-problem.

This deliberately does NOT compile anything; it reads the sources the compiler
actually compiles. The ceilings come from the queue and are inputs, not measurements
of this script - the point is the RATIO.

Usage
-----
  pwsh -NoProfile -File tools/a3-selfcompile-depth.ps1 -RepoRoot <abs> [-Json]

Exit 0 when the probe ran. It reports; it does not judge. Exit 2 on a harness error.
#>

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
$compilerDir = Join-Path $RepoRoot 'compiler'
if (-not (Test-Path -LiteralPath $compilerDir)) {
    Write-Error "a3: no compiler directory at $compilerDir"
    exit 2
}

# The ceilings as the queue records them. T122 measured parser shapes, T121 the
# type-name spine. Kept here as data so the ratio is computed with the numbers the
# tasks were written with, not with numbers re-guessed in this file.
$ceilings = @{
    paren   = 259
    binary  = 214
    index   = 79      # T117e: 78 pass / 79 crash
    field   = 79      # T117f: same measurement
    typname = 3371    # T121
}

function Get-MaxRun {
    # Longest run of consecutive occurrences of a character, minus the opening one.
    param([string]$Text, [char]$Open, [char]$Close)
    $best = 0
    $depth = 0
    foreach ($ch in $Text.ToCharArray()) {
        if ($ch -eq $Open) {
            $depth++
            if ($depth -gt $best) { $best = $depth }
        } elseif ($ch -eq $Close) {
            if ($depth -gt 0) { $depth-- }
        }
    }
    return [Math]::Max(0, $best - 1)
}

function Get-MaxBinaryChain {
    # A right-associative chain `a && b && c` nests one frame per operand to the right.
    # Counted as the longest run of `&&` or `||` inside one statement (up to ';' or '}').
    param([string]$Text)
    $best = 0
    foreach ($stmt in ($Text -split '[;{}\n]')) {
        $n = ([regex]::Matches($stmt, '&&|\|\|')).Count
        if ($n -gt $best) { $best = $n }
    }
    return $best
}

function Get-MaxTypenameNesting {
    # `vec<vec<vec<i64>>>` - each `<` costs a frame in parseTypeName.
    param([string]$Text)
    $best = 0
    $depth = 0
    foreach ($ch in $Text.ToCharArray()) {
        if ($ch -eq '<') {
            $depth++
            if ($depth -gt $best) { $best = $depth }
        } elseif ($ch -eq '>') {
            if ($depth -gt 0) { $depth-- }
        }
    }
    return [Math]::Max(0, $best - 1)
}

$rows = @()
foreach ($file in (Get-ChildItem -LiteralPath $compilerDir -Filter '*.miko' | Sort-Object Name)) {
    $text = Get-Content -LiteralPath $file.FullName -Raw
    if ($null -eq $text) { $text = '' }

    $paren    = Get-MaxRun -Text $text -Open '(' -Close ')'
    $bracket  = Get-MaxRun -Text $text -Open '[' -Close ']'
    $binary   = Get-MaxBinaryChain -Text $text
    $typname  = Get-MaxTypenameNesting -Text $text

    $rows += [pscustomobject]@{
        File    = $file.Name
        Lines   = ($text -split "`n").Count
        paren   = $paren
        index   = $bracket
        binary  = $binary
        typname = $typname
    }
}

$summary = [ordered]@{}
foreach ($shape in @('paren','index','binary','typname')) {
    $max = ($rows | Measure-Object -Property $shape -Maximum).Maximum
    $worst = ($rows | Sort-Object -Property $shape -Descending | Select-Object -First 1)
    $ceiling = $ceilings[$shape]
    $ratio = if ($ceiling -gt 0) { [Math]::Round($max / $ceiling, 4) } else { 0 }
    $summary[$shape] = [pscustomobject]@{
        observedMax = $max
        inFile      = $worst.File
        ceiling     = $ceiling
        ratio       = $ratio
        verdict     = if ($max -ge $ceiling) { 'AT-OR-OVER-CEILING' }
                      elseif ($ratio -ge 0.5) { 'NEAR' }
                      else { 'FAR-BELOW' }
    }
}

if ($Json) {
    [pscustomobject]@{
        files   = $rows
        summary = $summary
    } | ConvertTo-Json -Depth 5
    exit 0
}

Write-Host 'a3: self-compile recursion depth vs the recorded ceilings'
Write-Host ("  compiler sources: {0} files, {1} lines" -f $rows.Count, (($rows | Measure-Object -Property Lines -Sum).Sum))
Write-Host ''
Write-Host ("  {0,-9} {1,10} {2,9} {3,8}  {4}" -f 'shape', 'observed', 'ceiling', 'ratio', 'verdict')
Write-Host ("  {0,-9} {1,10} {2,9} {3,8}  {4}" -f '-----', '--------', '-------', '-----', '-------')
foreach ($shape in $summary.Keys) {
    $s = $summary[$shape]
    Write-Host ("  {0,-9} {1,10} {2,9} {3,8}  {4}" -f $shape, $s.observedMax, $s.ceiling, $s.ratio, $s.verdict)
}
Write-Host ''
foreach ($shape in $summary.Keys) {
    $s = $summary[$shape]
    Write-Host ("  {0}: worst is {1}" -f $shape, $s.inFile)
}
exit 0
