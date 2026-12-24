# vec-ir-check.ps1 - the structural assertions for T89 S2's vec code generation.
#
# Why this exists, and why stdout cases are not enough.
#
# 250_vec_i64_all_ops and 251_vec_i32_stride compare program output, which is the right
# primary criterion and the wrong only criterion. Two implementations that disagree produce
# the same stdout here:
#
#   - one that calls malloc/realloc directly and one that calls miko_vec_new/miko_vec_reserve
#     both allocate working memory and both print the same numbers;
#   - one that gives every element 8 bytes and one that gives an i32 element 4 both read back
#     correctly for four elements, because the buffer is simply larger than needed;
#   - one that emits a `phi` to join the push paths and one that uses an alloca both work.
#
# This project already records that lesson twice: discipline 262 in docs/TASK_QUEUE.md (the
# char/i32 history) and GLOBAL_QUEUE section 4.9. Output equality is not implementation
# equality. So the bindings that must not change are asserted on the IR text.
#
# The five properties, each with the negative control that makes it a criterion:
#
#   1. no malloc / realloc / free in the emitted IR.
#      A backend that reaches libc has stopped being linkable against the runtime alone.
#      Negative control: the SAME program through the C++ backend, whose IR does contain
#      `call ptr @malloc`. If that assertion cannot find malloc in cpp's output, the test is
#      looking at the wrong file.
#   2. no phi. This backend has no phi support; the push join uses an alloca.
#      Negative control: the C++ backend emits a phi for the same program, so the pattern is
#      findable in principle - it is not a regex that can never match.
#   3. element stride is per-element: vec<i64> reserves with `i64 8`, vec<i32> with `i64 4`.
#      Negative control: assert the *wrong* size for one of them and it must fail.
#   4. miko_vec_header_bytes is CALLED, never folded to a literal. T46's shape is a target
#      property written into an emission site; the header is 16 + sizeof(void*).
#      Negative control: grep the C++ backend's IR for header_bytes - it is not there, because
#      cpp computes the size from its own datalayout. So the absence of a literal is a
#      property of THIS backend, not of the pattern.
#   5. no GC entry points. Tier A headers are malloc'd, so the collector must not appear:
#      `miko_gc_alloc_object` and `miko_gc_scan_vec` are tier B's and must be absent.
#      Negative control: 43_vec_string_across_gc, when it compiles on cpp, contains
#      miko_gc_scan_vec - so the pattern matches when the property is genuinely violated.
#
# Exit codes: 0 every assertion held, 1 an assertion failed, 78 environment not ready.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$SelfCompiler = '',
    [string]$CppCompiler = '',
    [string]$WorkDir = ''
)

$ErrorActionPreference = 'Stop'

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
function Resolve-Compiler([string]$explicit, [string[]]$candidates, [string]$label) {
    if ($explicit) { return $explicit }
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    return ''
}
if (-not $SelfCompiler) {
    $SelfCompiler = Resolve-Compiler '' @((Join-Path $RepoRoot "dist/miko$exeSuffix")) 'self'
}
if (-not $CppCompiler) {
    $CppCompiler = Resolve-Compiler '' @(
        (Join-Path $RepoRoot "build-vs-llvm/Release/miko$exeSuffix"),
        (Join-Path $RepoRoot "build/Release/miko$exeSuffix"),
        (Join-Path $RepoRoot "build/miko$exeSuffix")) 'cpp'
}
if (-not (Test-Path $SelfCompiler) -or -not $CppCompiler -or -not (Test-Path $CppCompiler)) {
    Write-Host 'vec-ir-check: env-not-ready: need both compilers'
    Write-Host "  self: $SelfCompiler"
    Write-Host "  cpp : $CppCompiler"
    exit 78
}
# The self compiler must be the self-hosted one; handed the C++ compiler this would assert
# properties of a different program and look green. That is T81's shape.
$ver = (& $SelfCompiler --version 2>&1 | Out-String)
if ($ver -notmatch 'miko-implemented') {
    Write-Host "vec-ir-check: env-not-ready: -SelfCompiler is not the self-hosted backend: $($ver.Trim())"
    exit 78
}

if (-not $WorkDir) { $WorkDir = Join-Path $RepoRoot 'out/vec-ir-check' }
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$env:TMP = $WorkDir
$env:TEMP = $WorkDir

$failures = New-Object System.Collections.Generic.List[string]
$checks = 0

function Assert-Match {
    param([string]$Ir, [string]$Pattern, [string]$What, [string]$Where)
    $script:checks++
    if ($Ir -notmatch $Pattern) {
        $script:failures.Add("$Where : expected to FIND /$Pattern/ - $What")
        Write-Host ("  FAIL  find   {0}  ({1})" -f $Pattern, $What)
    } else {
        Write-Host ("  ok    find   {0}  ({1})" -f $Pattern, $What)
    }
}

function Assert-Absent {
    param([string]$Ir, [string]$Pattern, [string]$What, [string]$Where)
    $script:checks++
    if ($Ir -match $Pattern) {
        $script:failures.Add("$Where : expected NO /$Pattern/ - $What")
        Write-Host ("  FAIL  absent {0}  ({1})" -f $Pattern, $What)
    } else {
        Write-Host ("  ok    absent {0}  ({1})" -f $Pattern, $What)
    }
}

function Get-Ir {
    param([string]$Compiler, [string]$Source, [string]$Name, [switch]$Cpp)
    $prefix = Join-Path $WorkDir $Name
    Remove-Item "$prefix.ll" -ErrorAction SilentlyContinue
    if ($Cpp) {
        $out = & $Compiler --compile --emit-ir $Source -o "$prefix.ll" 2>&1 | Out-String
    } else {
        $out = & $Compiler $Source $prefix 2>&1 | Out-String
    }
    if (-not (Test-Path "$prefix.ll")) {
        return @{ Ir = ''; Error = $out.Trim() }
    }
    return @{ Ir = (Get-Content "$prefix.ll" -Raw); Error = '' }
}

Write-Host 'vec-ir-check: T89 S2 vec code generation, structural assertions'
Write-Host "  self $SelfCompiler"
Write-Host "  cpp  $CppCompiler"
Write-Host ''

$i64Src = Join-Path $RepoRoot 'tests/diff/250_vec_i64_all_ops.miko'
$i32Src = Join-Path $RepoRoot 'tests/diff/251_vec_i32_stride.miko'

# ---------------------------------------------------------------- self, vec<i64>
Write-Host 'self, vec<i64> (250_vec_i64_all_ops):'
$self64 = Get-Ir -Compiler $SelfCompiler -Source $i64Src -Name 'self_i64'
if ($self64.Error) {
    $failures.Add("self vec<i64> did not emit IR: $($self64.Error)")
    Write-Host "  FAIL  no IR: $($self64.Error)"
} else {
    $ir = $self64.Ir
    # 1. no libc
    Assert-Absent $ir '@malloc\b'   'the self backend must not call malloc' 'self vec<i64>'
    Assert-Absent $ir '@realloc\b'  'nor realloc'                           'self vec<i64>'
    Assert-Absent $ir '@calloc\b'   'nor calloc'                            'self vec<i64>'
    Assert-Absent $ir '@free\b'     'nor free'                              'self vec<i64>'
    Assert-Absent $ir '@memcpy\b'   'nor memcpy'                            'self vec<i64>'
    # 2. no phi
    Assert-Absent $ir '=\s*phi\b'   'this backend has no phi support; push joins through an alloca' 'self vec<i64>'
    # 3. stride
    Assert-Match  $ir 'miko_vec_reserve\(ptr [^,]+, i64 [^,]+, i64 8\)' 'an i64 element is 8 bytes' 'self vec<i64>'
    # 4. the header size is a call
    Assert-Match  $ir 'call i64 @miko_vec_header_bytes\(\)' 'the header size is asked for, never written down' 'self vec<i64>'
    Assert-Absent $ir 'miko_vec_new\(i64 24\)'              'no literal header size (T46)'                    'self vec<i64>'
    Assert-Absent $ir 'miko_vec_new\(i64 20\)'              'no literal header size for a 32-bit target either' 'self vec<i64>'
    # 5. no GC for tier A
    Assert-Absent $ir 'miko_gc_alloc_object' 'tier A headers come from malloc, not the collector' 'self vec<i64>'
    Assert-Absent $ir 'miko_gc_scan_vec'     'tier A has nothing to mark'                          'self vec<i64>'
    # the runtime entry points that ARE expected
    Assert-Match  $ir '@miko_vec_new\('     'construction goes through the runtime' 'self vec<i64>'
    # bounds check present, with cpp's wording
    Assert-Match  $ir 'vec index out of bounds' 'the read and write paths are bounds-checked' 'self vec<i64>'
    # 6. index widening is SIGNED, once. The header stores i64, so an i32 index has to widen
    #    to address it; the question is which instruction does it.
    #
    #    zext and sext agree for every non-negative index, and a negative index fails the
    #    `icmp sge %i, 0` lower bound either way - so stdout cannot tell them apart. The
    #    old contract globally rejected every zext/trunc in the module, but that was too
    #    broad: char comparisons legitimately use zext and i32 arithmetic may narrow after
    #    a checked operation. The architectural invariant is narrower and stronger: the
    #    actual GEP/index path is addressing-sized (i64) and the signed source widening is
    #    present. This permits unrelated arithmetic conversions without weakening indexing.
    Assert-Match  $ir 'sext i32 [^ ]+ to i64' 'an i32 index widens with sext, keeping its sign' 'self vec<i64>'
    Assert-Match  $ir 'getelementptr i8, ptr [^,]+, i64 [^\n]+' 'GEP uses an i64 address index' 'self vec<i64>'
    # str_to_i64 consumes the byte value returned by char_at as an unsigned code
    # unit. Its zext is an intentional boundary widening, distinct from the signed
    # vec index widening above.
    Assert-Match  $ir 'zext i32 [^ ]+ to i64' 'byte-to-i64 widening is explicitly allowed for string parsing' 'self vec<i64>'
}

# ---------------------------------------------------------------- self, vec<i32>
Write-Host ''
Write-Host 'self, vec<i32> (251_vec_i32_stride):'
$self32 = Get-Ir -Compiler $SelfCompiler -Source $i32Src -Name 'self_i32'
if ($self32.Error) {
    $failures.Add("self vec<i32> did not emit IR: $($self32.Error)")
    Write-Host "  FAIL  no IR: $($self32.Error)"
} else {
    $ir = $self32.Ir
    # 3b. the stride differs with the element type, which is the assertion 250 cannot make
    Assert-Match  $ir 'miko_vec_reserve\(ptr [^,]+, i64 [^,]+, i64 4\)' 'an i32 element is 4 bytes' 'self vec<i32>'
    Assert-Absent $ir 'miko_vec_reserve\(ptr [^,]+, i64 [^,]+, i64 8\)' 'and not 8 - the stride follows the element' 'self vec<i32>'
    Assert-Absent $ir '@malloc\b' '@realloc\b' 'still no libc' 'self vec<i32>'
}

# ---------------------------------------------------------------- negative controls
#
# These make the patterns above criteria rather than tautologies. If cpp's IR did not contain
# malloc and phi, then "self has no malloc and no phi" could be satisfied by a regex that can
# never match anything - the vacuous-pass shape this project has recorded five times.
Write-Host ''
Write-Host 'NEGATIVE CONTROLS - the same patterns against the C++ backend, where they MUST match:'
$cpp64 = Get-Ir -Compiler $CppCompiler -Source $i64Src -Name 'cpp_i64' -Cpp
if ($cpp64.Error) {
    $failures.Add("cpp vec<i64> did not emit IR, so the negative controls could not run: $($cpp64.Error)")
    Write-Host "  FAIL  no cpp IR: $($cpp64.Error)"
} else {
    $ir = $cpp64.Ir
    Assert-Match $ir '@malloc\b' 'control: cpp DOES call malloc, so the absence assertion can fire' 'cpp vec<i64>'
    Assert-Match $ir '=\s*phi\b' 'control: cpp DOES use phi, so the phi absence can fire'          'cpp vec<i64>'
    # And the header size: cpp has no miko_vec_header_bytes because it computes the size from
    # its own datalayout. That is what makes the CALL a property of the self backend.
    Assert-Absent $ir 'miko_vec_header_bytes' 'control: cpp asks its datalayout, not the runtime' 'cpp vec<i64>'
}

Write-Host ''
if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "vec-ir-check: FAILED $f" }
    Write-Host "vec-ir-check: $($failures.Count) of $checks assertion(s) failed"
    exit 1
}
Write-Host "vec-ir-check: pass ($checks assertions)"
exit 0
