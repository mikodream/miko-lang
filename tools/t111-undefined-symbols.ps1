# t111-undefined-symbols.ps1 - T111: every module-local symbol that is CALLED must be
# defined or declared in the same IR module.
#
# Why this exists as a tool rather than a one-liner.
#
# The first attempt at T111 in this project counted with a plain regex over `@name(`
# and reported one undefined symbol on a module that has none:
#
#     miko_globals_init
#
# It is not a call. It is the text of a string literal in compiler/codegen_ll.miko
# (`"call void @miko_globals_init()"`), which the emitter writes into the IR as a
# STRING when a program has globals. Any `@name(` sweep matches it. A criterion that
# reports a phantom defect is worse than no criterion: the first real defect gets
# dismissed as the known noise, and the tool is switched off instead of read.
#
# So this tool counts only real CALL INSTRUCTIONS, on the model of T94 section 1.1 -
# ask the artifact, not a pattern that happens to look right:
#
#   * a call site is a line whose first token is `call` and which names an operand
#     beginning with `@`; the named operand is the callee. String literals never
#     start with `call` at the beginning of a line, and are never counted.
#   * `define` / `declare` are matched only at the start of a line.
#   * an operand that is an indirect call (`call void %f(...)`) names no symbol and
#     contributes nothing, which is correct: it cannot be an undefined symbol.
#
# Scope: "module-local". A program calls libc (printf, malloc, exit) and libm
# (sqrt, floor) through `declare`, which IS present, so those resolve here. The
# interesting failures are the ones this backend is supposed to have defined or
# declared itself, so the reported set is additionally broken down by prefix:
# `miko*` (runtime surface) and `program__*` (user program functions).
#
# Exit codes: 0 no undefined module-local symbol, 1 undefined symbols found,
#             78 environment not ready.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$SelfCompiler = '',
    [string]$Ir = '',
    [string]$WorkDir = '',
    # Show every module-local symbol and its resolution, not just the failures.
    [switch]$Verbose_,
    [switch]$List
)

$ErrorActionPreference = 'Stop'

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }

if (-not $Ir) {
    if (-not $SelfCompiler) {
        $SelfCompiler = Join-Path $RepoRoot "dist/miko$exeSuffix"
    }
    if (-not (Test-Path $SelfCompiler)) {
        Write-Host "t111: env-not-ready: no self compiler at $SelfCompiler"
        exit 78
    }
    # The self compiler must be the self-hosted one. Handed the C++ compiler this
    # would assert properties of a different program and look green - T81's shape.
    $ver = (& $SelfCompiler --version 2>&1 | Out-String)
    if ($ver -notmatch 'miko-implemented') {
        Write-Host "t111: env-not-ready: -SelfCompiler is not the self-hosted backend: $($ver.Trim())"
        exit 78
    }
    if (-not $WorkDir) { $WorkDir = Join-Path $RepoRoot 'out/t111' }
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
    # `--self <prefix>` writes <prefix>.ll. Passing a path with a .ll suffix would
    # make it write <path>.ll.ll, so the prefix is the basename and the produced
    # file is looked up explicitly.
    $prefix = Join-Path $WorkDir 'self'
    $Ir = "$prefix.ll"
    Push-Location $RepoRoot
    try {
        $env:TMP = $WorkDir
        $env:TEMP = $WorkDir
        $out = (& $SelfCompiler --self $prefix 2>&1 | Out-String)
        if ($LASTEXITCODE -ne 0) {
            Write-Host "t111: env-not-ready: --self failed"
            Write-Host $out
            exit 78
        }
    } finally {
        Pop-Location
    }
    if (-not (Test-Path $Ir)) {
        Write-Host "t111: env-not-ready: --self produced no IR at $Ir"
        exit 78
    }
}

$text = Get-Content $Ir -Raw

# --- what the module provides -------------------------------------------------
# `define` and `declare` only count at the start of a line. An `@name(` inside a
# string literal is not a definition; requiring the line to begin with the keyword
# is what excludes it.

$provided = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($m in [regex]::Matches($text, '(?m)^\s*(?:define|declare)\s+[^@\n]*?@([\w.$]+)\s*\(')) {
    [void]$provided.Add($m.Groups[1].Value)
}

# --- what the module calls ----------------------------------------------------
# A call instruction. The callee must be a direct `@name` operand appearing after
# the `call` keyword on that line. `call void %f()` (indirect) matches nothing.

$callSites = [regex]::Matches($text, '(?m)^\s*(?:%[\w.$]+\s*=\s*)?call\s+[^@\n]*?@([\w.$]+)\s*\(')
$called = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($m in $callSites) { [void]$called.Add($m.Groups[1].Value) }

# Module-local = the prefixes this backend owns. libc/libm arrive by `declare` and
# are not this criterion's subject; a symbol with no declaration at all is still
# reported by llvm-as, which is the second opinion. This tool's job is the gap
# between "called" and "provided" for the symbols the module is responsible for.
function Test-ModuleLocal([string]$name) {
    return ($name -match '^miko[._]') -or ($name -match '^program__')
}

$moduleLocal = @($called | Where-Object { Test-ModuleLocal $_ } | Sort-Object)
$undefined = @($moduleLocal | Where-Object { -not $provided.Contains($_) })

if ($List -or $Verbose_) {
    Write-Host "t111: IR = $Ir"
    Write-Host ("t111: provided (define+declare) = {0}" -f $provided.Count)
    Write-Host ("t111: call instructions       = {0}" -f $callSites.Count)
    Write-Host ("t111: distinct callees        = {0}" -f $called.Count)
    Write-Host ("t111: module-local callees    = {0}" -f $moduleLocal.Count)
    foreach ($n in $moduleLocal) {
        $state = if ($provided.Contains($n)) { 'ok  ' } else { 'UNDEFINED' }
        Write-Host ("  {0}  {1}" -f $state, $n)
    }
}

if ($undefined.Count -gt 0) {
    Write-Host ("t111: FAILED - {0} module-local symbol(s) called but neither defined nor declared:" -f $undefined.Count)
    foreach ($n in $undefined) { Write-Host "  $n" }
    exit 1
}

Write-Host ("t111: ok - {0} module-local call(s) resolve, 0 undefined ({1} call instructions, {2} provided)" -f `
    $moduleLocal.Count, $callSites.Count, $provided.Count)
exit 0
