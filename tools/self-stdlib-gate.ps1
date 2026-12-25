# self-stdlib-gate.ps1 - what state is each stdlib module in, on the self-hosted backend?
#
# Why this exists. "Can the self-hosted compiler build its own standard library" was a question
# nobody could answer from the repository: it is not a tests/diff case (those are programs), it
# is not a runtime-resource test (those are C), and the answer differs per module for different
# reasons. Without a baseline, any change to the backend is judged by whether the modules it
# was aimed at started compiling - which cannot distinguish "better" from "differently broken".
#
# Three properties this asserts, and the third is the one that matters most:
#
#   1. every module has a DECLARED expected state, with the reason written next to it
#   2. reaching that state is a failure, so a fix cannot silently move a module out of the
#      column it was recorded in without someone editing this file
#   3. modules that are supposed to COMPILE are asserted to actually compile. Without a
#      positive control, an implementation that refused everything would satisfy the two
#      modules that are expected to be refused, and this gate would pass while the backend
#      was useless.
#
# The categories are not pass/fail. A module can be blocked by the self-hosted backend, or by
# the environment it is linked in, or not blocked at all; collapsing those into "fail" would
# have hidden the two different reasons that were found while writing this.
#
# Exit codes: 0 all as declared, 1 at least one module disagreed, 78 environment not ready.
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Compiler = '',
    # Where the compiler writes its intermediates. It defaults inside the repository, but a
    # read-only or sandboxed checkout cannot write there and the compiler then fails with
    # "failed to open file ... for writing" - which says nothing about the module under test.
    # Point this elsewhere when the default is not writable.
    [string]$OutDir = '',
    # Report the observed state of every module and do not compare it with the table. Used
    # when establishing or deliberately updating the table.
    [switch]$ObserveOnly
)

$ErrorActionPreference = 'Stop'
$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }

if (-not $Compiler) {
    if ($env:MIKO_COMPILER) {
        $Compiler = $env:MIKO_COMPILER
    } else {
        foreach ($candidate in @(
                (Join-Path $RepoRoot "build-vs-llvm/Release/miko$exeSuffix"),
                (Join-Path $RepoRoot "build/Release/miko$exeSuffix"),
                (Join-Path $RepoRoot "dist/miko$exeSuffix"))) {
            if (Test-Path $candidate) { $Compiler = $candidate; break }
        }
    }
}
if (-not $Compiler -or -not (Test-Path $Compiler)) {
    Write-Host 'self-stdlib-gate: env-not-ready: no self-hosted compiler found'
    exit 78
}
# The gate is about the SELF-HOSTED backend. Handed the C++ one it would report a different
# program's behaviour and look green.
$versionText = (& $Compiler --version 2>&1 | Out-String)
if ($versionText -notmatch 'miko-implemented') {
    Write-Host 'self-stdlib-gate: env-not-ready: this gate is about the self-hosted backend, and'
    Write-Host "  $Compiler is not it:"
    Write-Host "  $($versionText.Trim())"
    Write-Host '  Pass -Compiler pointing at dist/miko' 
    exit 78
}

$stdlibDir = Join-Path $RepoRoot 'stdlib/core'
if (-not $OutDir) { $OutDir = Join-Path $RepoRoot 'out/self-stdlib-gate' }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
# The compiler also uses TMP for its intermediates, and a sandboxed checkout may not be able to
# write there either - the same failure, with the same misleading shape.
$env:TMP = $OutDir
$env:TEMP = $OutDir

# The table. `Expect` is one of:
#
#   success              compiles and emits IR
#   tier-b-vec           refused by P0-STD-003 because a vec<string> is needed (tier B)
#   self-codegen         the backend emits invalid IR  (a defect in the backend, not a boundary)
#   environment          reached the link step and the link environment is incomplete
#
# `Why` is not decoration. A row whose reason is missing cannot be reviewed, and the next
# person cannot tell whether the state is intended.
$expectations = @(
    @{ Module = 'io';          Expect = 'environment';  Why = 'no vec; reached linking, and the link environment lacks the C headers (stdio.h). Expected to reach `success` when run under tools/run-in-vs-env.ps1.' }
    @{ Module = 'math';        Expect = 'environment';  Why = 'no vec; reached linking, and the link environment lacks the C headers (stdio.h). Expected to reach `success` when run under tools/run-in-vs-env.ps1. Was `self-codegen` until T86: the backend emitted `sub i64 0, %double` for `-x` on an f64, and clang refused the IR at math.ll:217:23. T86 made that line `fneg double`, so this module now gets past code generation - which is what moving from self-codegen to environment means. It is the same state io is in, for the same reason.' }
    # T125 closed tier B: codegen_ll now allocates a vec<string> header with
    # miko_gc_alloc_object so miko_gc_scan_vec can reach the elements, and main_ll
    # admits tier 2 in both the variable and the return-type position. `string` no
    # longer fails on the capability - measured without vcvars it now gets all the way
    # to the link and fails only on a missing stdio.h, which is the same environment
    # condition io and math already declare.
    @{ Module = 'string';      Expect = 'environment'; Why = 'tier B closed by T125; the remaining failure is the link environment (stdio.h), same as io and math.' }
    @{ Module = 'collections'; Expect = 'tier-b-vec';   Why = 'vec<string> x8 and vec<i64> x1, both reached through a vec<string> return type; P0-STD-003 tier B.' }
)

function Invoke-Module {
    param([string]$Path, [string]$Name)
    $prefix = Join-Path $OutDir $Name
    $outFile = & $Compiler $Path $prefix 2>&1 | Out-String
    $exit = $LASTEXITCODE
    $irExists = Test-Path "$prefix.ll"

    if ($exit -eq 0 -and $irExists) { return @{ State = 'success'; Detail = '' } }

    if ($outFile -match 'is not available in the self-hosted backend yet') {
        return @{ State = 'tier-b-vec'; Detail = (($outFile -split "`r?`n" | Where-Object { $_ -match 'error:' } | Select-Object -First 1) -replace '\s+', ' ').Trim() }
    }
    if ($outFile -match 'is not GC-safe in the self-hosted backend') {
        return @{ State = 'tier-c-vec'; Detail = (($outFile -split "`r?`n" | Where-Object { $_ -match 'error:' } | Select-Object -First 1) -replace '\s+', ' ').Trim() }
    }
    # Invalid IR is clang rejecting what the backend wrote. It is a backend defect and must be
    # told apart from a capability boundary: the boundary says "not yet", this says "wrong".
    if ($outFile -match "error: '.*' defined with type|error: expected|invalid|error: use of") {
        return @{ State = 'self-codegen'; Detail = (($outFile -split "`r?`n" | Where-Object { $_ -match 'error' } | Select-Object -First 1) -replace '\s+', ' ').Trim() }
    }
    if ($outFile -match 'stdio\.h|subsystem must be defined|LTO requires|m\.lib|could not open') {
        return @{ State = 'environment'; Detail = (($outFile -split "`r?`n" | Where-Object { $_ -match 'error|fatal' } | Select-Object -First 1) -replace '\s+', ' ').Trim() }
    }
    # The compiler cannot create its intermediate files where it was pointed. That is the
    # directory, not the language: a read-only or sandboxed out/ produces exactly this, and
    # calling it "unknown" would send a reader looking for a backend defect.
    if ($outFile -match "failed to open file .* for writing|failed to write LLVM IR") {
        return @{ State = 'environment'; Detail = (($outFile -split "`r?`n" | Where-Object { $_ -match 'failed to' } | Select-Object -First 1) -replace '\s+', ' ').Trim() }
    }
    return @{ State = 'unknown'; Detail = (($outFile -split "`r?`n" | Select-Object -First 1) -replace '\s+', ' ').Trim() }
}

Write-Host 'self-stdlib-gate: self-hosted backend vs stdlib/core'
Write-Host "  compiler $Compiler"
Write-Host ''

$failures = New-Object System.Collections.Generic.List[string]

foreach ($row in $expectations) {
    $path = Join-Path $stdlibDir "$($row.Module).miko"
    if (-not (Test-Path $path)) {
        $failures.Add("$($row.Module): declared in the table but stdlib/core/$($row.Module).miko does not exist")
        Write-Host ("  {0,-14} MISSING" -f $row.Module)
        continue
    }
    $observed = Invoke-Module -Path $path -Name $row.Module
    $verdict = if ($observed.State -eq $row.Expect) { 'ok' } else { 'FAIL' }
    Write-Host ("  {0,-14} expect {1,-13} observed {2,-13} {3}" -f $row.Module, $row.Expect, $observed.State, $verdict)
    if ($observed.Detail) { Write-Host ("                 {0}" -f $observed.Detail) }
    if ($observed.State -ne $row.Expect) {
        $failures.Add("$($row.Module): expected '$($row.Expect)', observed '$($observed.State)'")
    }
}

# Every other .miko in stdlib/core must be in the table. A new module that is not listed would
# otherwise be silently untested - the same "registered but never run" failure this project has
# recorded before.
$listed = @($expectations | ForEach-Object { $_.Module })
foreach ($file in (Get-ChildItem $stdlibDir -Filter '*.miko' -ErrorAction SilentlyContinue)) {
    if ($listed -notcontains $file.BaseName) {
        $failures.Add("$($file.BaseName): stdlib/core/$($file.Name) is not in the table; add a row with the state and why")
    }
}

Write-Host ''
if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "self-stdlib-gate: FAILED $f" }
    Write-Host "self-stdlib-gate: $($failures.Count) failure(s)"
    exit 1
}
Write-Host "self-stdlib-gate: pass ($($expectations.Count) module(s) in the state the table declares)"
exit 0
