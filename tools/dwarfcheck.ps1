# dwarfcheck.ps1 - checks that compiled programs carry DWARF line information.
#
# The type checker, the GC and DWARF were all added without a test that fails when
# they stop working, and DWARF is the easiest of the three to lose silently: the
# metadata travels in the emitted IR, so a mistake there shows up as correct IR for
# a program that runs fine and simply has no debug info. Nothing in difftest would
# notice, because difftest compares stdout.
#
# What this asserts, on a two-function program:
#   1. the IR carries a DICompileUnit and per-function DISubprogram entries
#   2. the linked executable has .debug_line and .debug_info sections
#   3. the line table names the source file and maps code back to real lines of it
#
# The third check is the one that matters. .debug_* sections alone prove nothing:
# the mingw CRT ships its own, so a binary with no miko metadata still has them.
#
# Exit codes
# ----------
# This harness used to skip the artifact assertions when it could not find
# llvm-dwarfdump and still exit 0. That is the same lie as a test that reports
# "Skipped" and returns success: the step looks green while having checked less than
# it claims. The rule here is that unchecked is never green.
#
#   0    every assertion this invocation was asked to make was made, and held
#   1    an assertion failed - that is a defect in the compiler
#   78   nothing could be checked because the environment is not ready (EX_CONFIG):
#        no usable toolchain, no llvm-dwarfdump, or a dwarfdump whose major version
#        does not match the clang that produced the artifact
#
# -IROnly is the one deliberate reduction, and it is a *request*, not a fallback:
# it stops after the IR group because the caller knows the platform's linker cannot
# carry debug info into the executable. The release job links with clang's own
# linker and checks everything; the Windows gate asks for -IROnly explicitly. The
# tier actually checked is printed either way, so a log can be read afterwards
# without guessing which one ran.
#
# Why the tool is searched rather than assumed
# --------------------------------------------
# A first version consulted only PATH and concluded the tool was absent while two
# copies sat on the same machine. "Not found" without "and here is where I looked"
# sends the reader to install something they already have. The search order and the
# version check live in tools/lib/miko-env.ps1 (Resolve-MikoDwarfDump), and every
# location examined is printed when nothing usable turns up.
#
# The version check is not decoration: a dwarfdump from a different LLVM major than
# the clang that emitted the artifact can read it and return a confident wrong
# answer, so a mismatch is refused rather than reported as a result.

param(
    [string]$RepoRoot = ".",
    [string]$Compiler = "",
    [string]$DwarfDump = "",
    [string]$Objdump = "",
    [ValidateSet('auto', 'require', 'off')][string]$EnvMode = 'auto',
    [switch]$IROnly
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-outcome.ps1')
$RepoRoot = (Resolve-Path $RepoRoot).Path
# No .exe literal: the artifact has no suffix on Unix.
if ($Compiler -eq "") { $Compiler = Join-Path $RepoRoot "dist/miko$((Get-MikoExeSuffix))" }

# --- environment ------------------------------------------------------------
# Resolved here rather than left to the caller. The harness spawns the compiler,
# which spawns clang through system(): a run without the SDK in place and with the
# inherited TMP fails inside clang with "unable to make temporary file: permission
# denied", which used to surface as exit 1 - an environment gap reported as a code
# error. A gate whose correctness depends on the caller remembering to wrap it in a
# developer shell is not a gate.
# -IROnly emits IR and stops: no clang, no linker, no C runtime are involved in
# anything the mode asserts. The positive control proves the full lineage, which
# is exactly the machinery this mode does not use - and demanding it here made
# the Windows verify jobs report NO_LINKER (exit 78) on a check that never links.
$envParams = @{ RepoRoot = $RepoRoot; Mode = $EnvMode; SelfCompiler = $Compiler }
if ($IROnly) { $envParams.SkipControl = $true }
$envState = Get-MikoEnv @envParams
if ($envState.Mode -ne 'Ready') {
    Write-MikoEnvReport -Env $envState -Prefix 'dwarf-check'
    Write-Host "dwarf-check: ENV_UNREADY: nothing was checked, so this is not a pass (exit 78)"
    exit 78
}

# Private per-invocation scratch (tools/lib/miko-workdir.ps1): the fixed out/dwarf-check
# was recursively deleted at startup, so two concurrent runs destroyed each other's
# sources and object files.
. (Join-Path $PSScriptRoot 'lib/miko-workdir.ps1')
$work = (New-HarnessWorkDir -RepoRoot $RepoRoot -Name 'dwarfcheck').Path

$src = Join-Path $work "linecheck.miko"
@'
fn add(a: i64, b: i64): i64 {
    let c: i64 = a + b;
    return c;
}

fn is_kw(n: string): bool {
    return n == "fn" || n == "let";
}

fn main() {
    let x: i64 = 2;
    let y: i64 = 3;
    let z: i64 = add(x, y);
    print(z);
    print(is_kw("fn"));
}
'@ | Set-Content -Path $src -Encoding ascii

$failures = [System.Collections.Generic.List[string]]::new()
$prefix = Join-Path $work "linecheck"

# Names of functions whose `define` carries !dbg while the body carries none.
#
# Kept as a function so it can be run over a synthetic sample as well as over the
# compiler's output: a check that is only ever exercised on whatever the compiler
# happens to emit today cannot show that it would notice the shape coming back.
function Get-ZeroLocationFunctions {
    param([string]$Ir)
    $zeroLoc = [System.Collections.Generic.List[string]]::new()
    $fnName = $null
    $fnHasDbg = $false
    $fnBodyDbg = 0
    foreach ($line in ($Ir -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -match '^define\b') {
            $fnName = if ($t -match '@([A-Za-z0-9_.$]+)\(') { $Matches[1] } else { '<unnamed>' }
            $fnHasDbg = $t -match '!dbg !\d+'
            $fnBodyDbg = 0
            continue
        }
        if ($null -eq $fnName) { continue }
        if ($t -eq '}') {
            if ($fnHasDbg -and $fnBodyDbg -eq 0) { $zeroLoc.Add($fnName) }
            $fnName = $null
            continue
        }
        if ($t -match '!dbg !\d+') { $fnBodyDbg++ }
    }
    return , $zeroLoc
}

# Negative control for the zero-location assertion, run on every invocation.
#
# The sample is IR written here, not IR the compiler produced, so it does not depend on
# which shapes the current sources happen to have. That independence is the point: the
# defect disappeared from the self-hosted build once source growth made those functions
# single-statement, and a check whose only evidence is "the current output passes" cannot
# distinguish a compiler that is right from one that stopped producing the shape.
#
# Two functions, both shapes that must be caught:
#   shape_a - the body calls an inlinable function and holds no location
#   shape_b - the body holds no call at all (getelementptr + ret), so the call-based
#             assertion above cannot see it
# and one that must not be caught: a body with a location.
$synthetic = @'
define i1 @shape_a(ptr %n)  !dbg !10 {
    %t1 = call i32 @callee(ptr %n)
    ret i1 true
}
define ptr @shape_b()  !dbg !11 {
    %t2 = getelementptr inbounds [4 x i8], ptr null, i64 0, i64 0
    ret ptr %t2
}
define i1 @ok_fn(ptr %n)  !dbg !12 {
    %t3 = icmp eq ptr %n, null, !dbg !13
    ret i1 %t3, !dbg !13
}
'@
$syntheticZero = Get-ZeroLocationFunctions -Ir $synthetic
foreach ($want in @('shape_a', 'shape_b')) {
    if ($syntheticZero -notcontains $want) {
        $failures.Add("the zero-location assertion did not fire on its own negative sample ($want): it cannot be trusted on compiler output")
    }
}
if ($syntheticZero -contains 'ok_fn') {
    $failures.Add("the zero-location assertion fired on a function that does carry a location: it over-reports")
}

# With -IROnly the compile stops at the IR, so no linker and no C runtime are
# involved: the assertions there are about what the compiler emits, and linking
# would only add ways for the run to fail over something that is not being checked.
$compileArgs = if ($IROnly) { @('--emit-ir', $src, $prefix) } else { @($src, $prefix) }
$emit = Invoke-MikoCaptured -Exe $Compiler -Arguments $compileArgs -WorkingDirectory $RepoRoot `
    -TimeoutMs 180000 -EnvInjection $envState.Env -EnvUnset $envState.EnvUnset

if ($emit.ExitCode -ne 0) {
    $detail = (($emit.Stderr + "`n" + $emit.Stdout) | Out-String).Trim()
    $envKind = Get-MikoEnvFailureKind $detail
    if ($envKind) {
        # The compiler could not run for an environmental reason. Reporting this as
        # "compile FAILED" would name the code as the culprit.
        Write-Host "dwarf-check: ENV_UNREADY($envKind): the compiler could not link its own output"
        Write-Host $detail
        Write-Host "dwarf-check: nothing was checked, so this is not a pass (exit 78)"
        exit 78
    }
    Write-Host "dwarf-check: compile FAILED"
    Write-Host $detail
    exit 1
}

$ll = "$prefix.ll"
# The output name carries no extension on Unix: the compiler appends .exe only on
# Windows. Assuming .exe made this report "no executable written" on all four
# Linux and macOS release jobs, where the binary was there under the plain name.
$exe = "$prefix"
if (Test-Path "$prefix.exe") { $exe = "$prefix.exe" }
if (-not (Test-Path $ll)) { $failures.Add("no IR written") }
if (-not $IROnly -and -not (Test-Path $exe)) { $failures.Add("no executable written") }

if ((Test-Path $ll)) {
    $ir = Get-Content $ll -Raw
    if ($ir -notmatch "!DICompileUnit") { $failures.Add("IR has no DICompileUnit") }
    if ($ir -notmatch "!DISubprogram") { $failures.Add("IR has no DISubprogram") }
    if ($ir -notmatch "!DILocation") { $failures.Add("IR has no DILocation") }
    if ($ir -match ";@miko") { $failures.Add("IR still holds source markers") }
    # A !dbg pointing at an undefined node makes clang reject the module outright,
    # which is exactly how a mistake here first showed up.
    $declared = @{}
    foreach ($m in [regex]::Matches($ir, "(?m)^!(\d+) = ")) { $declared[$m.Groups[1].Value] = $true }
    foreach ($m in [regex]::Matches($ir, "!dbg !(\d+)")) {
        if (-not $declared.ContainsKey($m.Groups[1].Value)) {
            $failures.Add("!dbg points at undefined metadata !$($m.Groups[1].Value)")
            break
        }
    }

    # Every call inside a `define` that carries !dbg must carry one too, or LLVM
    # discards the compile unit instead of the call. The symptom is not local: the
    # executable keeps .debug_* from the C runtime, gets an empty line table for the
    # language being compiled, and names no subprogram of it. That is what the
    # Windows package shipped, and every check here passed because none of them
    # looked at this and no Windows job ran them anyway.
    #
    # The assertion is on the IR rather than on the artifact because it does not need
    # a linker, so it holds equally on a machine that cannot link for the target.
    $inDbgFn = $false
    $lineNo = 0
    foreach ($line in ($ir -split "`r?`n")) {
        $lineNo++
        $t = $line.Trim()
        if ($t -match '^define\b') {
            $inDbgFn = $t -match '!dbg !\d+'
            continue
        }
        if ($inDbgFn -and $t -eq '}') { $inDbgFn = $false; continue }
        if (-not $inDbgFn) { continue }
        if ($t -match '(^|\s)call\s' -and $t -notmatch '!dbg !\d+') {
            $failures.Add("IR line ${lineNo}: call without !dbg inside a function that has one - $t")
            if ($failures.Count -ge 4) { break }
        }
    }

    # The assertion above needs a call to see the defect, so a function whose body has
    # no location AND no call passes it: of the 62 such functions the self-hosted
    # build used to emit, 21 held no call at all (type__type_string is a getelementptr
    # and a ret). The property is on the function, not on the call: a `define` that
    # advertises a location must have at least one in its body.
    #
    # A header !dbg tells clang the whole body is under debug information, and it then
    # requires a location on every inlinable call in it. A body with none makes clang
    # discard the compile unit instead of the call - and a body consisting of a single
    # statement is exactly that shape, because its only marker is emitted after the
    # instructions it describes. That is why the self-hosted compiler shipped with no
    # debug information of its own while every check here was green: the fixture's
    # functions happened to have several statements each.
    $zeroLoc = Get-ZeroLocationFunctions -Ir $ir
    if ($zeroLoc.Count -gt 0) {
        $shown = ($zeroLoc | Select-Object -First 5) -join ', '
        $more = if ($zeroLoc.Count -gt 5) { " (+$($zeroLoc.Count - 5) more)" } else { '' }
        $failures.Add("$($zeroLoc.Count) function(s) whose define carries !dbg but whose body carries none: $shown$more")
    }
}
# Where debug info has to survive depends on what the platform's linker does with
# it, and that was measured rather than assumed:
#
#   ELF (Linux)                 .debug_* sections survive into the executable
#   COFF linked by llvm-mingw   survive
#   COFF linked by the MSVC one do not, and neither does CodeView
#   Mach-O (macOS)              __debug_* reaches the object, ld64 drops it from the
#                               linked image - the object carries "linecheck.miko",
#                               the executable does not, with or without -g
#
# So the assertion follows the artifact that can hold it: the IR always, the object
# on Mach-O, the executable everywhere else. Checking something the platform throws
# away would fail for a reason that says nothing about the compiler.

function Test-DebugNames {
    param([string]$Path)
    $info = & $DwarfDump --debug-info $Path 2>&1 | Out-String
    $line = & $DwarfDump --debug-line $Path 2>&1 | Out-String
    return @{ Named = (($info -match "linecheck\.miko") -or ($line -match "linecheck\.miko")); Info = $info; Line = $line }
}

if ($IROnly) {
    # Not a skip: the caller asked for this tier. Said out loud so a log records
    # which grade of check ran.
    $script:dwarfTier = "requested tier: IR only (-IROnly) - artifact assertions were not requested"
} else {
    # The expected major comes from the clang that links the artifact, which is the
    # authority on which LLVM is in use here.
    $expectedMajor = 0
    if ($envState.LinkScriptClang -and $envState.LinkScriptClang.ClangVersion -match '(?i)clang version\s+(\d+)') {
        $expectedMajor = [int]$Matches[1]
    }

    $dump = Resolve-MikoDwarfDump -RepoRoot $RepoRoot -Explicit $DwarfDump -ExpectedMajor $expectedMajor

    # A configured source that does not resolve is reported before anything else. It is
    # a broken statement of intent, and continuing with a different tool would hide it:
    # pinning one build is exactly why -DwarfDump exists, so a moved or mistyped path
    # has to be the loudest thing in the output instead of something the search quietly
    # works around.
    if ($dump.ConfigErrors.Count -gt 0) {
        foreach ($configError in $dump.ConfigErrors) {
            Write-Host ("dwarf-check: ENV_UNREADY(DWARFDUMP_CONFIG): " + $configError)
        }
        if ($dump.Path) {
            Write-Host ("dwarf-check: the automatic search would have used {0} (LLVM {1})." -f $dump.Path, $dump.Version)
            Write-Host "dwarf-check: it was not used, because it is not what was asked for. This is a"
            Write-Host "dwarf-check: configuration error, not a missing tool: fix the path above, or"
            Write-Host "dwarf-check: drop the setting and let the search choose."
        }
        Write-Host "dwarf-check: searched these locations:"
        foreach ($line in $dump.Searched) { Write-Host ("dwarf-check:   - " + $line) }
        Write-Host "dwarf-check: artifact assertions were NOT made, so this is not a pass (exit 78)"
        exit 78
    }

    if (-not $dump.Path) {
        Write-Host "dwarf-check: ENV_UNREADY(NO_DWARFDUMP): no usable llvm-dwarfdump was found"
        Write-Host "dwarf-check: searched these locations:"
        foreach ($line in $dump.Searched) { Write-Host ("dwarf-check:   - " + $line) }
        Write-Host "dwarf-check: the artifact assertions need it to read the debug info; install LLVM 22.x" `
            "or pass -DwarfDump <path>, or set MIKO_DWARFDUMP"
        Write-Host "dwarf-check: artifact assertions were NOT made, so this is not a pass (exit 78)"
        exit 78
    }
    if ($dump.Mismatch) {
        Write-Host ("dwarf-check: ENV_UNREADY(DWARFDUMP_VERSION): {0} is LLVM {1} but the artifact is produced by clang {2}.x" -f `
                $dump.Path, $dump.Version, $expectedMajor)
        Write-Host "dwarf-check: a dwarfdump from another major can read this artifact and report the wrong thing," `
            "so it is refused rather than trusted"
        # If the automatic search would have found a matching one, say where: the
        # answer the reader needs is usually one path away, not "install LLVM".
        $alternative = $dump.Candidates | Where-Object { $_.Major -eq $expectedMajor } | Select-Object -First 1
        if ($alternative) {
            Write-Host ("dwarf-check: an LLVM {0}.x build is available at {1}; pass it as -DwarfDump to use it" -f `
                    $expectedMajor, $alternative.Path)
        } else {
            Write-Host ("dwarf-check: point at an LLVM {0}.x build (-DwarfDump <path> or MIKO_DWARFDUMP); searched:" -f $expectedMajor)
        }
        foreach ($line in $dump.Searched) { Write-Host ("dwarf-check:   - " + $line) }
        Write-Host "dwarf-check: artifact assertions were NOT made, so this is not a pass (exit 78)"
        exit 78
    }
    if ($dump.Major -eq 0) {
        # Unreadable version is not a pass either: the check exists to compare, and
        # "probably fine" is the class of reasoning this file was fixed to remove.
        Write-Host ("dwarf-check: ENV_UNREADY(DWARFDUMP_VERSION): could not read a version from {0}" -f $dump.Path)
        Write-Host "dwarf-check: cannot confirm it matches the clang that produced the artifact (exit 78)"
        exit 78
    }
    $DwarfDump = $dump.Path
    $script:dwarfTool = ("artifact assertions read by {0} (LLVM {1}, via {2})" -f $dump.Path, $dump.Version, $dump.Via)

    $target = $exe
    $what = "the executable"
    if ($IsMacOS) {
        # Compile the same IR to an object with the same driver the link step uses.
        $obj = "$prefix.o"
        $cc = $env:MIKO_CC
        if ([string]::IsNullOrEmpty($cc)) { $cc = "clang" }
        & $cc -c -O2 -g -w -Wno-override-module "$ll" -o $obj 2>&1 | Out-Null
        if (Test-Path $obj) { $target = $obj; $what = "the object file (ld64 drops DWARF from the linked image)" }
    }

    if (-not (Test-Path $target)) {
        $failures.Add("nothing to read debug info from: $target is missing")
    } else {
        $r = Test-DebugNames -Path $target
        if (-not $r.Named) {
            # Say what the debug info does contain. "does not name linecheck.miko" is
            # true of a binary with no debug info at all and of one whose compile unit
            # is present under another name, and those need different fixes.
            $cunames = @()
            foreach ($m in [regex]::Matches($r.Info, '(?m)^\s*DW_AT_name\s+\("([^"]*)"\)')) {
                if ($cunames -notcontains $m.Groups[1].Value) { $cunames += $m.Groups[1].Value }
            }
            if ($cunames.Count -gt 0) {
                Write-Host ("dwarf-check: names in the debug info: " + (($cunames | Select-Object -First 6) -join ", "))
            } else {
                Write-Host "dwarf-check: the debug info holds no names at all"
            }
            Write-Host ("dwarf-check: dwarfdump reported " + $r.Info.Length + " bytes of --debug-info for " + (Split-Path $target -Leaf))
            $failures.Add("the debug info in $what does not name linecheck.miko")
        } else {
            # The file name is the decisive part: an artifact carrying only the
            # runtime's debug info has "linecheck.miko" nowhere in it.
            #
            # The line count is softer on purpose. -O2 folds assignments away and
            # their locations with them, and how much it folds differs by target, so
            # asking for a particular line or for many of them would fail for reasons
            # that have nothing to do with the compiler. Two distinct lines means the
            # table maps code, not just a file name.
            $seen = @{}
            foreach ($m in [regex]::Matches($r.Line, "(?m)^\s*0x[0-9a-fA-F]+\s+(\d+)\s")) {
                $n = [int]$m.Groups[1].Value
                if ($n -gt 0) { $seen[$n] = $true }
            }
            if ($seen.Count -lt 2) {
                $failures.Add("line table maps code to $($seen.Count) source line(s); expected at least 2")
            } else {
                $script:dwarfWhere = $what
                $script:dwarfLines = $seen.Count
            }
        }
    }
}

if ($failures.Count -gt 0) {
    Write-Host "dwarf-check: FAILED"
    foreach ($f in $failures) { Write-Host ("  - " + $f) }
    exit 1
}

Write-Host "dwarf-check: IR carries compile unit, subprograms and locations"
if ($IROnly) {
    Write-Host ("dwarf-check: " + $script:dwarfTier)
} else {
    Write-Host ("dwarf-check: compile unit, subprograms and line maps present in " + $script:dwarfWhere +
        " (" + $script:dwarfLines + " distinct source lines)")
    Write-Host ("dwarf-check: " + $script:dwarfTool)
}
exit 0
