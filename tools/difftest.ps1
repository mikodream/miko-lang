<#
difftest.ps1 - differential test harness for miko.

Every case in tests/diff/ (plus examples/*_error.miko) is executed by every backend
that can execute it, and each backend's answer is compared against the case's
hand-written .expected file. A backend that crashes, refuses to compile, or prints
something else is a failure.

The point of the harness is not "the output did not change since yesterday". It is
"all backends agree with the spec, today". Golden snapshots cannot detect two
implementations that disagree; this can.

Layout:
  tests/diff/<name>.miko        program
  tests/diff/<name>.expected    exact expected stdout
  tests/diff/<name>.reject      (optional, empty file) program must be REJECTED at
                                compile time: the front end must refuse it
  tests/diff/<name>.error       (optional, empty file) program must FAIL at run time:
                                it must compile, then die with a diagnostic on stderr
                                and the expected stdout, never a silent wrong value
  examples/*_error.miko         negative cases by naming convention

Marker files are empty, and they are authoritative. A marker overrides the `_error`
naming convention instead of combining with it:

  .reject present               -> compile-time rejection case
  .error present                -> runtime-failure case
  neither, name ends in _error  -> compile-time rejection case (the convention)
  both present                  -> the case is misconfigured; the run stops

That precedence is what keeps `examples/vec_index_error.miko` honest: the naming
convention classifies it as a rejection, but the program is an out-of-bounds index
that the interpreter and the C++ backend compile and only then fail on. Its `.error`
marker says so, and the marker wins.

Backends:
  interp  the C++ tree-walk interpreter        (<cpp> --run)
  cpp     the C++ LLVM backend                 (--emit-ir, then clang -c + link)
  self    the self-hosted compiler             (miko <src> <prefix>)

Three states, and only three (tools/lib/miko-outcome.ps1):

  PASS         the backend behaved as the case demands.
  FAIL         the compiler or the language is wrong. Kinds: REJECT, ACCEPTED,
               IR_INVALID, LINK, NO_BINARY, DIFF, RUN, SILENT, NOMSG, TIMEOUT.
  ENV_UNREADY  the harness could not put the backend in a position to answer.
               Kinds: NO_SDK, NO_TMP, NO_CLANG, NO_LINKER, NO_LLVM, NO_COMPILER.

An environment gap is never a verdict about the code. That distinction is the whole
point of this file. The harness used to score any non-zero exit from the
self-hosted compiler as "the compiler rejected the source", so on a machine without
a linkable toolchain every negative case passed because the *link* failed, and every
positive case failed for the same reason. Both numbers were artefacts of the
machine, not statements about the compiler.

The rule that replaces it, for the two compiler backends:

  exit != 0 and no IR written   -> the front end rejected the source
  exit != 0 and IR written      -> the front end ACCEPTED it; the failure came
                                   later, so it is not evidence of a rejection
  exit == 0                     -> accepted

"IR written" is read from the file system rather than from the exit status, because
the compiler writes <prefix>.ll and prints "success" without validating it.

Every artifact a compiler emits is also validated independently with clang -c
(tools/lib/miko-ir.ps1): exit 0 does not mean the module is legal LLVM, and the
harness must not take the compiler's word for it.

What a `.error` case does NOT assert, and the trap that follows from it:

  A `.error` case passes when the backend exits non-zero, its stdout matches the
  .expected file, and stderr is non-empty (Classify-Backend, `$MustFail`). The text
  of stderr is never compared. So the case asserts "this program failed and said
  something", not "it failed for this reason".

  That is deliberate and it is enough for the cases it was built for: a case every
  engine must reject is a claim about behaviour, not about wording, and pinning
  diagnostic text would make every message improvement a test failure.

  It is not enough to express "only some engines should fail". A weaker engine can
  satisfy the case for the wrong reason and be scored as agreeing with the others.
  Measured: 41_gc_stat_unknown_key declares [backends=cpp-llvm,self-llvm] because
  `gc_stat` is native-only, yet the interpreter - which rejects *every* gc_stat call -
  failed on it too, with a message about a function that does not exist. stderr was
  non-empty, stdout matched, so interp "passed" a case that says nothing about interp.
  The run reported UNEXPECTED-PASS and was right to: the declaration claimed a
  boundary that the evidence did not show.

  The rule for writing such a case: make the boundary observable on stdout, because
  stdout is the only channel this harness compares. Print a fact that only an engine
  that got as far as the feature could print, and let the weaker engine never reach
  it. The fix applied to the case above was a preceding `print(gc_stat("collections")
  >= 0)` - a native engine prints `true`; the interpreter dies before that line, so
  its stdout cannot match, and it now reports DIFF rather than a false agreement.

  Relabelling the case to include the weak engine would also have silenced the
  warning, and would have been wrong: it would record a boundary as absent when it
  is real. When UNEXPECTED-PASS fires, the declaration and the evidence disagree -
  decide which one is lying before changing either.

Cases listed in tools/known-defects.psd1 are reported as "known" instead of
failing, and *only* when the failure kind matches the ledger. A ledgered case that
starts passing raises STALE-LEDGER and counts as a failure, so the ledger cannot
quietly become permanent.

Exit codes (see tools/lib/miko-outcome.ps1):
  0    everything passed, or only ledgered known defects were reported
  1..N N cases failed for real; a real defect outranks an unready environment
  78   nothing failed, but at least one backend could not run (EX_CONFIG)
#>

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$CppCompiler = "",
    [string]$SelfCompiler = "",
    [string]$Filter = "",
    [string]$WorkDir = "",
    [int]$TimeoutMs = 60000,
    [ValidateSet('auto', 'require', 'off')][string]$EnvMode = 'auto',
    [string]$Vcvars = "",
    [string]$KnownDefects = "",
    [switch]$NoKnownDefects,
    [switch]$KeepArtifacts,
    [switch]$ShowDetail,
    [switch]$Json,
    [string]$Trace = "",
    [switch]$Help
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot 'lib/miko-outcome.ps1')

. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-compiler-find.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-ir.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-workdir.ps1')

if ($Help) {
    Write-Host 'difftest.ps1 - run every case through every backend and compare.'
    Write-Host ''
    Write-Host '  -CppCompiler <path>    C++ compiler (default: build-vs-llvm/Release, build)'
    Write-Host '  -SelfCompiler <path>   self-hosted compiler (default: dist)'
    Write-Host '  -Filter <pattern>      only cases whose name matches'
    Write-Host '  -EnvMode auto|require|off'
    Write-Host '                         auto    enter vcvars64 / create a writable TMP (default)'
    Write-Host '                         require diagnose only, never bootstrap (CI)'
    Write-Host '                         off     strip INCLUDE/LIB/TMP to reproduce "no environment"'
    Write-Host '  -Vcvars <path>         vcvars64.bat to use instead of auto-discovery'
    Write-Host '  -KnownDefects <path>   xfail ledger (default: tools/known-defects.psd1)'
    Write-Host '  -NoKnownDefects        ignore the ledger; report every failure'
    Write-Host '  -KeepArtifacts         keep the work directory'
    Write-Host '  -ShowDetail            print the reason behind every non-passing cell'
    Write-Host '  -Json                  machine-readable summary'
    Write-Host '  -Trace <path>          append a step trace'
    Write-Host ''
    Write-Host 'case expectations (marker files are empty and authoritative):'
    Write-Host '  <name>.reject   the front end must refuse the program at compile time'
    Write-Host '  <name>.error    the program must compile, then fail at run time with a'
    Write-Host '                  diagnostic on stderr and the expected stdout'
    Write-Host '  a marker overrides the `_error` name convention; declaring both is an error'
    Write-MikoExitContract
    exit 0
}

$script:RepoRoot = (Resolve-Path $RepoRoot).Path
$script:Trace = $Trace
$script:TimeoutMs = $TimeoutMs
$script:ShowDetail = [bool]$ShowDetail
$script:exeSuffix = Get-MikoExeSuffix

function Write-Trace([string]$text) {
    if ($script:Trace) { Add-Content -Path $script:Trace -Value $text }
}

# ---------------------------------------------------------------- environment
# A missing compiler, a missing clang or an unusable TMP is an environment fact.
# It is reported as such and exits 78. These used to be `throw`s, which turned an
# environment gap into a script exception that reads like a harness bug (condition 1).

$problems = New-Object System.Collections.Generic.List[object]
$envState = $null

$cpp = Resolve-MikoCompiler -RepoRoot $script:RepoRoot -Kind cpp `
    -Explicit $CppCompiler -ExeSuffix $script:exeSuffix -Caller 'difftest:cpp' -MissingIsEnvGap
if ($cpp) { $cpp = $cpp.Path }
$self = Resolve-MikoCompiler -RepoRoot $script:RepoRoot -Kind self `
    -Explicit $SelfCompiler -ExeSuffix $script:exeSuffix -Caller 'difftest:self' -MissingIsEnvGap
if ($self) { $self = $self.Path }
if (-not $cpp) {
    $problems.Add([pscustomobject]@{
        Code    = 'NO_COMPILER'
        Message = 'the C++ compiler was not found (tried build-vs-llvm/Release, build/Release, build-vs-llvm/bin, build-vs-llvm, build, dist)'
        Fix     = 'cmake -S . -B build-vs-llvm -DMIKO_ENABLE_LLVM=ON && cmake --build build-vs-llvm --config Release --target miko'
    })
}
if (-not $self) {
    $problems.Add([pscustomobject]@{
        Code    = 'NO_COMPILER'
        Message = "the self-hosted compiler was not found (dist/miko$($script:exeSuffix))"
        Fix     = 'pwsh -NoProfile -File tools/rebuild-stage0.ps1'
    })
}

if ($problems.Count -eq 0) {
    $envState = Get-MikoEnv -RepoRoot $script:RepoRoot -Mode $EnvMode -Vcvars $Vcvars -SelfCompiler $self
    foreach ($problem in $envState.Problems) { $problems.Add($problem) }
}

$runtimeSrc = Join-Path $script:RepoRoot 'runtime/miko_runtime.c'
if (-not (Test-Path $runtimeSrc)) {
    $problems.Add([pscustomobject]@{
        Code = 'NO_RUNTIME'; Message = 'runtime/miko_runtime.c is missing'
        Fix  = 'git checkout -- runtime/miko_runtime.c'
    })
}

# The harness links the C++ backend's object itself. gcc is what the gate has always
# used; clang is an acceptable substitute where gcc is not installed.
$linker = Get-Command gcc -ErrorAction SilentlyContinue
if (-not $linker) { $linker = Get-Command clang -ErrorAction SilentlyContinue }
if (-not $linker) {
    $problems.Add([pscustomobject]@{
        Code = 'NO_LINKER'; Message = 'neither gcc nor clang is on PATH (needed to link emitted IR)'
        Fix  = 'apt-get install gcc   (or)   install LLVM and put its bin directory on PATH'
    })
}

if ($problems.Count -gt 0) {
    # Evidence is context for the diagnosis; each problem is printed exactly once
    # below, together with the one command that fixes it. Printing both the report
    # and the problem list duplicated every fix line.
    if ($envState) {
        foreach ($line in $envState.Evidence) { Write-Host ("difftest: env: {0}" -f $line) -ForegroundColor DarkGray }
    }
    foreach ($problem in $problems) {
        Write-Host ("difftest: ENV_UNREADY({0}): {1}" -f $problem.Code, $problem.Message) -ForegroundColor Yellow
        Write-Host ("difftest:   fix: {0}" -f $problem.Fix) -ForegroundColor Yellow
    }
    Write-Host "difftest: 0 pass, 0 known, 0 fail, 0 stale-ledger, 1 env-unready"
    if ($Json) {
        [pscustomobject]@{
            pass = 0; known = 0; fail = 0; envUnready = 1
            problems = @($problems | ForEach-Object { [pscustomobject]@{ code = $_.Code; fix = $_.Fix } })
        } | ConvertTo-Json -Depth 3 -Compress
    }
    exit $script:MikoExitEnvUnready
}

$script:cpp = $cpp
$script:self = $self
$script:clang = (Get-Command clang -ErrorAction SilentlyContinue).Source
$script:linkerPath = $linker.Source
$script:envInject = $envState.Env
$script:envUnset = $envState.EnvUnset

# Every invocation gets its own scratch directory (tools/lib/miko-workdir.ps1). The old
# fixed out/difftest, cleared on startup, made two concurrent runs delete each other's
# artifacts and read each other's compiler stdout - which surfaced as
# `FAILED 09_escapes [self] DIFF: want [ABC 3] got [success]` on a tree that passed in
# isolation. Deleting only what we created is the invariant; there is no shared state
# left to lock.
$workDirInfo = New-HarnessWorkDir -RepoRoot $script:RepoRoot -Name 'difftest' -Explicit $WorkDir -Keep:$KeepArtifacts
$script:WorkDir = $workDirInfo.Path
$script:IrScratch = Join-Path $script:WorkDir 'ircheck'
New-Item -ItemType Directory -Force -Path $script:IrScratch | Out-Null

Write-Host ("difftest: cpp={0}" -f $script:cpp)
Write-Host ("difftest: self={0}" -f $script:self)
Write-Host ("difftest: ir validator={0} (clang -c; llvm-as not required)" -f $script:clang)
$linkClang = $envState.LinkScriptClang
if ($linkClang.Clang) {
    Write-Host ("difftest: link script clang={0} via {1} (version not checked; see T8)" -f $linkClang.Clang, $linkClang.ClangVia) -ForegroundColor DarkGray
}
foreach ($line in $envState.Evidence) { Write-Host ("difftest: env: {0}" -f $line) -ForegroundColor DarkGray }

# ---------------------------------------------------------------- utilities

function Normalize([string]$text) {
    if ($null -eq $text -or $text -eq "") { return "" }
    $text = $text -replace "`r`n", "`n"
    $lines = $text -split "`n"
    # $lines[0..($n-2)] with n=1 is $lines[0..-1], which PowerShell reads as
    # "element 0 through the last element" - the same one-element array. The
    # loop then never shrinks and spins forever. Empty output hits this on the
    # first backend that fails, which is exactly when the harness is needed.
    while ($lines.Count -gt 0 -and $lines[-1].Trim() -eq "") {
        if ($lines.Count -eq 1) { return "" }
        $lines = $lines[0..($lines.Count - 2)]
    }
    return ($lines -join "`n")
}

function Invoke-Captured([string]$exe, [string[]]$argv, [string]$stdinFile = "") {
    Write-Trace ("    run " + (Split-Path -Leaf $exe) + " " + ($argv -join " "))
    $result = Invoke-MikoCaptured -Exe $exe -Arguments $argv -WorkingDirectory $script:RepoRoot `
        -StdinFile $stdinFile -TimeoutMs $script:TimeoutMs `
        -EnvInjection $script:envInject -EnvUnset $script:envUnset
    Write-Trace ("    exit=" + $result.ExitCode + " timeout=" + $result.TimedOut)
    return $result
}

function New-Observation {
    return [pscustomobject]@{
        ExitCode        = 0
        Stdout          = ''
        Stderr          = ''
        TimedOut        = $false
        StartFailed     = $false
        IrWritten       = $false
        IrState         = 'None'
        IrKind          = ''
        IrDetail        = ''
        BinaryExists    = $false
        Run             = $null
        Detail          = ''
        # The interpreter compiles and runs in one process: its exit status alone
        # cannot say which phase failed, so the phase is decided from the diagnostic
        # shape and recorded here (see Run-Interp).
        RunsProgram     = $false
        FrontEndRejected = $false
    }
}

# ---------------------------------------------------------------- backends
# Each returns an observation. Classification happens once below, so that all three
# backends are judged by one set of rules rather than three.

function Run-Interp($src) {
    $obs = New-Observation
    $r = Invoke-Captured $script:cpp @("--run", $src)
    $obs.ExitCode = $r.ExitCode
    $obs.Stdout = Normalize $r.Stdout
    $obs.Stderr = Normalize $r.Stderr
    $obs.TimedOut = $r.TimedOut
    $obs.StartFailed = $r.StartFailed
    $obs.RunsProgram = $true

    # `--run` compiles and executes in one process, so a non-zero exit means either
    # "rejected at compile time" or "failed at run time", and the two demand opposite
    # verdicts on a negative case. The diagnostics separate them: a front-end
    # rejection carries a source position, a runtime failure does not. Measured:
    #   --run mode            error: <path>:<line>:<col>: duplicate import alias 'core'
    #   --compile mode        error: ... \n  --> <path>:<line>:<col>
    #   runtime failure       error: vec index out of bounds
    $obs.FrontEndRejected = ($r.ExitCode -ne 0) -and ($obs.Stderr -match '(?:-->\s|:\d+:\d+\b)')
    return $obs
}

function Run-Cpp($name, $src) {
    $obs = New-Observation
    $ll = Join-Path $script:WorkDir "$name.cpp.ll"
    $exe = Join-Path $script:WorkDir ($name + ".cpp" + $script:exeSuffix)
    Remove-Item $ll, $exe -ErrorAction SilentlyContinue

    $r = Invoke-Captured $script:cpp @($src, "--compile", "--emit-ir", "-o", $ll)
    $obs.ExitCode = $r.ExitCode
    $obs.Stdout = Normalize $r.Stdout
    $obs.Stderr = Normalize $r.Stderr
    $obs.TimedOut = $r.TimedOut
    $obs.StartFailed = $r.StartFailed
    $obs.IrWritten = Test-Path $ll
    if (-not $obs.IrWritten) { return $obs }

    $ir = Test-MikoIr -Ir $ll -Clang $script:clang -ScratchDir $script:IrScratch `
        -WorkingDirectory $script:RepoRoot -TimeoutMs $script:TimeoutMs `
        -EnvInjection $script:envInject -EnvUnset $script:envUnset
    $obs.IrState = $ir.State
    $obs.IrKind = $ir.Kind
    $obs.IrDetail = $ir.Detail
    if ($ir.State -ne 'VALID') {
        # Whatever clang says about this module is a verdict on the module: the
        # environment already passed the control probe before any case ran.
        $obs.ExitCode = 1
        return $obs
    }

    # -lm is not decoration: sqrt/floor/ceil/round lower to libm calls, glibc keeps
    # them in a separate library, and without it this link fails on Linux while
    # succeeding on Windows (ucrt has them in the default import libraries). That
    # asymmetry is how 17_floats came back as "C++ backend rejects" on the first
    # real Linux run. MinGW accepts the flag and ignores it.
    $link = Invoke-Captured $script:linkerPath @($ir.ObjectPath, $script:runtimeSrc, "-o", $exe, "-lm")
    if ($link.ExitCode -ne 0) {
        $obs.ExitCode = 1
        $obs.Stderr = Normalize ($obs.Stderr + "`n" + $link.Stderr)
        $obs.Detail = 'link failed: ' + (Normalize $link.Stderr)
        return $obs
    }
    $obs.BinaryExists = Test-Path $exe
    if (-not $obs.BinaryExists) { return $obs }
    $obs.Run = Invoke-Captured $exe @()
    return $obs
}

function Run-Self($name, $src) {
    $obs = New-Observation
    $prefix = Join-Path $script:WorkDir "$name.self"
    $binary = $prefix + $script:exeSuffix

    # Condition 2: Run-Cpp always removed its artefacts and Run-Self never did, so a
    # binary left behind by an earlier run could be read as this run's output. Clear
    # everything the compiler is known to write for this prefix.
    foreach ($ext in @('.ll', '.ast', '.sema', $script:exeSuffix)) {
        Remove-Item ($prefix + $ext) -ErrorAction SilentlyContinue
    }

    $r = Invoke-Captured $script:self @($src, $prefix)
    $obs.ExitCode = $r.ExitCode
    $obs.Stdout = Normalize $r.Stdout
    $obs.Stderr = Normalize $r.Stderr
    $obs.TimedOut = $r.TimedOut
    $obs.StartFailed = $r.StartFailed
    $obs.IrWritten = Test-Path ($prefix + '.ll')
    $obs.Detail = Normalize ($r.Stdout + " " + $r.Stderr)
    if (-not $obs.IrWritten) { return $obs }

    $ir = Test-MikoIr -Ir ($prefix + '.ll') -Clang $script:clang -ScratchDir $script:IrScratch `
        -WorkingDirectory $script:RepoRoot -TimeoutMs $script:TimeoutMs `
        -EnvInjection $script:envInject -EnvUnset $script:envUnset
    $obs.IrState = $ir.State
    $obs.IrKind = $ir.Kind
    $obs.IrDetail = $ir.Detail

    $obs.BinaryExists = Test-Path $binary
    if ($obs.ExitCode -eq 0 -and $obs.BinaryExists) {
        $obs.Run = Invoke-Captured $binary @()
    }
    return $obs
}

# ---------------------------------------------------------------- classification

function Classify-Backend {
    <#
    .SYNOPSIS
    Turn one observation into PASS / FAIL / ENV_UNREADY.

    The order of these tests is the design. Environment evidence is checked before
    compiler verdicts, so a broken toolchain is never scored as a broken language -
    with one exception: when the compiler wrote IR and an independent validator
    rejected that IR, the code is wrong no matter what the environment was doing
    (condition 8: IR_INVALID is never filed as ENV_UNREADY).
    #>
    param($Obs, [bool]$IsReject, [bool]$MustFail, [string]$Expected)

    if ($Obs.StartFailed) {
        return New-MikoOutcome -State 'ENV_UNREADY' -Kind 'NO_COMPILER' -Detail $Obs.Stderr
    }
    if ($Obs.TimedOut) {
        return New-MikoOutcome -State 'FAIL' -Kind 'TIMEOUT' -Detail ("exceeded {0} ms" -f $script:TimeoutMs)
    }

    # A backend that runs the program in its own process (the interpreter) has to be
    # judged by phase, because one exit status covers two phases. Reading it as a
    # rejection is how a runtime error came to satisfy a "must be rejected" case.
    if ($Obs.RunsProgram) {
        if ($Obs.ExitCode -ne 0) {
            $envKind = Get-MikoEnvFailureKind $Obs.Stderr
            if ($envKind) {
                return New-MikoOutcome -State 'ENV_UNREADY' -Kind $envKind -Detail $Obs.Detail
            }
            if ($Obs.FrontEndRejected) {
                if ($IsReject) {
                    if ($Obs.Stderr) { return New-MikoOutcome -State 'PASS' -Kind 'reject' }
                    return New-MikoOutcome -State 'FAIL' -Kind 'SILENT' -Detail 'refused the case without a diagnostic'
                }
                return New-MikoOutcome -State 'FAIL' -Kind 'REJECT' -Detail $Obs.Stderr
            }
            # Ran, then failed: the case compiled. That is the opposite of a rejection.
            if ($IsReject) {
                return New-MikoOutcome -State 'FAIL' -Kind 'ACCEPTED' -Detail ("failed at run time, not at compile time: " + $Obs.Stderr)
            }
            if ($MustFail) {
                if ($Obs.Stdout -ne $Expected) {
                    return New-MikoOutcome -State 'FAIL' -Kind 'DIFF' -Detail ("want [$Expected] got [$($Obs.Stdout)]")
                }
                if (-not $Obs.Stderr) {
                    return New-MikoOutcome -State 'FAIL' -Kind 'NOMSG' -Detail 'failed without a message on stderr'
                }
                return New-MikoOutcome -State 'PASS' -Kind 'fail'
            }
            return New-MikoOutcome -State 'FAIL' -Kind 'RUN' -Detail ("exit=$($Obs.ExitCode) [$($Obs.Stderr)]")
        }
        if ($IsReject) {
            return New-MikoOutcome -State 'FAIL' -Kind 'ACCEPTED' -Detail 'exited 0 on a case that must be rejected'
        }
        if ($MustFail) {
            return New-MikoOutcome -State 'FAIL' -Kind 'SILENT' -Detail ("expected a diagnosable failure, got exit 0 and [$($Obs.Stdout)]")
        }
        if ($Obs.Stdout -ne $Expected) {
            return New-MikoOutcome -State 'FAIL' -Kind 'DIFF' -Detail ("want [$Expected] got [$($Obs.Stdout)]")
        }
        return New-MikoOutcome -State 'PASS'
    }

    if ($Obs.ExitCode -ne 0) {
        $envKind = Get-MikoEnvFailureKind ($Obs.Stderr + "`n" + $Obs.Stdout)
        if ($envKind) {
            if ($Obs.IrWritten -and $Obs.IrState -eq 'INVALID') {
                if ($IsReject) { return New-MikoOutcome -State 'FAIL' -Kind 'ACCEPTED' -Detail $Obs.IrDetail }
                return New-MikoOutcome -State 'FAIL' -Kind 'IR_INVALID' -Detail $Obs.IrDetail
            }
            return New-MikoOutcome -State 'ENV_UNREADY' -Kind $envKind -Detail $Obs.Detail
        }

        if (-not $Obs.IrWritten) {
            # Nothing was emitted: the front end refused the source.
            if ($IsReject) {
                if ($Obs.Stderr) { return New-MikoOutcome -State 'PASS' -Kind 'reject' }
                return New-MikoOutcome -State 'FAIL' -Kind 'SILENT' -Detail 'refused the case without a diagnostic'
            }
            return New-MikoOutcome -State 'FAIL' -Kind 'REJECT' -Detail $Obs.Stderr
        }

        # IR exists, so the front end accepted the source and the failure came later.
        if ($IsReject) {
            # This is the case the old harness got wrong: a negative fixture whose
            # link failed was scored as a rejection. It is an acceptance.
            $detail = if ($Obs.IrDetail) { $Obs.IrDetail } else { $Obs.Detail }
            return New-MikoOutcome -State 'FAIL' -Kind 'ACCEPTED' -Detail $detail
        }
        switch ($Obs.IrState) {
            'INVALID' { return New-MikoOutcome -State 'FAIL' -Kind 'IR_INVALID' -Detail $Obs.IrDetail }
            'ENV_UNREADY' { return New-MikoOutcome -State 'ENV_UNREADY' -Kind $Obs.IrKind -Detail $Obs.IrDetail }
            default {
                $detail = if ($Obs.Detail) { $Obs.Detail } else { $Obs.Stderr }
                return New-MikoOutcome -State 'FAIL' -Kind 'LINK' -Detail $detail
            }
        }
    }

    # Exit 0: the source was accepted.
    if ($IsReject) {
        return New-MikoOutcome -State 'FAIL' -Kind 'ACCEPTED' -Detail 'exited 0 on a case that must be rejected'
    }

    # The interpreter runs the program itself; the compilers produce a binary to run.
    $program = if ($null -ne $Obs.Run) { $Obs.Run } else { $Obs }
    if ($null -eq $Obs.Run -and $Obs.IrWritten -and -not $Obs.BinaryExists) {
        return New-MikoOutcome -State 'FAIL' -Kind 'NO_BINARY' -Detail 'no executable was produced'
    }
    if ($program.TimedOut) {
        return New-MikoOutcome -State 'FAIL' -Kind 'TIMEOUT' -Detail ("the program exceeded {0} ms" -f $script:TimeoutMs)
    }

    $stdout = Normalize $program.Stdout
    $stderr = Normalize $program.Stderr

    if ($MustFail) {
        if ($program.ExitCode -eq 0) {
            return New-MikoOutcome -State 'FAIL' -Kind 'SILENT' -Detail ("expected a diagnosable failure, got exit 0 and [$stdout]")
        }
        if ($stdout -ne $Expected) {
            return New-MikoOutcome -State 'FAIL' -Kind 'DIFF' -Detail ("want [$Expected] got [$stdout]")
        }
        if (-not $stderr) {
            return New-MikoOutcome -State 'FAIL' -Kind 'NOMSG' -Detail 'failed without a message on stderr'
        }
        return New-MikoOutcome -State 'PASS' -Kind 'fail'
    }

    if ($program.ExitCode -ne 0) {
        return New-MikoOutcome -State 'FAIL' -Kind 'RUN' -Detail ("exit=$($program.ExitCode) [$stderr]")
    }
    if ($stdout -ne $Expected) {
        return New-MikoOutcome -State 'FAIL' -Kind 'DIFF' -Detail ("want [$Expected] got [$stdout]")
    }
    return New-MikoOutcome -State 'PASS'
}

# ---------------------------------------------------------------- ledger

$ledger = @{}
if (-not $NoKnownDefects) {
    if (-not $KnownDefects) { $KnownDefects = Join-Path $PSScriptRoot 'known-defects.psd1' }
    if (Test-Path $KnownDefects) {
        $ledger = Import-PowerShellDataFile -Path $KnownDefects
        Write-Host ("difftest: known-defect ledger={0} ({1} entries)" -f $KnownDefects, $ledger.Count) -ForegroundColor DarkGray
    }
}
$ledgerUsed = @{}

# ---------------------------------------------------------------- main loop

$cases = @()
$testDir = Join-Path $script:RepoRoot 'tests/diff'
if (Test-Path $testDir) { $cases += Get-ChildItem $testDir -Filter *.miko }
# examples/*_error.miko are rejection tests by naming convention. They used to be run
# by hand only, which is how some of them came to be silently accepted by the
# self-hosted compiler: nothing in the gate ever asked.
$exampleDir = Join-Path $script:RepoRoot 'examples'
if (Test-Path $exampleDir) { $cases += Get-ChildItem $exampleDir -Filter '*_error.miko' }
$cases = $cases | Sort-Object Name
if ($Filter) { $cases = $cases | Where-Object { $_.BaseName -like $Filter } }
if (-not $cases) {
    Write-Host 'difftest: no cases in tests/diff or examples'
    exit 1
}

$rows = @()
$failCount = 0
$knownCount = 0
$envCount = 0
# Set by any case that declares [backends=...] as a subset; drives the legend line so
# that an `n/a` cell explains itself instead of looking like a missing result.
$script:declaredSubsets = $false
$script:noBackendsHeader = New-Object System.Collections.Generic.List[string]
$failureNotes = New-Object System.Collections.Generic.List[string]
$staleNotes = New-Object System.Collections.Generic.List[string]
# A stale entry means the ledger is out of date, not that the program is wrong. Counted separately:
# folding it into fail teaches people that some fails are not code, and after that the counter means
# nothing. The exit code stays non-zero - an out-of-date ledger must still stop the gate - but the
# message must not borrow the vocabulary of a defect.
$staleCount = 0
$backends = @('interp', 'cpp', 'self')

# Engine identifiers are written in one vocabulary wherever a human reads them -
# interp, cpp-llvm, self-llvm - and that vocabulary is shared with tests/stdlib and
# docs/STDLIB_API.md. Internally the harness uses short keys, so the mapping lives here.
#
# Tolerant on input, canonical on output: `cpp` and `self` are accepted as aliases
# because this file used them first, but anything the harness *prints* uses the
# canonical name. Two harnesses spelling the same engine differently is exactly the
# drift that later reads as a disagreement about engines rather than about spelling.
$backendFromDeclared = @{
    'interp'    = 'interp'
    'cpp-llvm'  = 'cpp'
    'cpp'       = 'cpp'
    'self-llvm' = 'self'
    'self'      = 'self'
}
$canonicalBackend = @{ 'interp' = 'interp'; 'cpp' = 'cpp-llvm'; 'self' = 'self-llvm' }
$canonicalBackendList = 'interp, cpp-llvm, self-llvm'

# Per-backend environment circuit breaker. If a backend cannot run, it cannot run for
# any case, and 45 identical ENV_UNREADY cells would bury that in noise.
$backendEnv = @{}
foreach ($backend in $backends) {
    $backendEnv[$backend] = [pscustomobject]@{ Kind = ''; Run = 0; Dead = $false }
}

foreach ($case in $cases) {
    $name = $case.BaseName
    $src = $case.FullName
    $expPath = [IO.Path]::ChangeExtension($src, '.expected')
    # Markers are empty files and they are authoritative. The naming convention is
    # only a default, so a marker overrides it rather than combining with it: without
    # that, examples/vec_index_error.miko would be both "must be rejected" (by name)
    # and "must fail at run time" (by marker), and whichever test ran first would
    # silently decide the verdict.
    $hasRejectMarker = Test-Path ([IO.Path]::ChangeExtension($src, '.reject'))
    $hasErrorMarker = Test-Path ([IO.Path]::ChangeExtension($src, '.error'))
    if ($hasRejectMarker -and $hasErrorMarker) {
        Write-Host ("difftest: FAILED {0} declares both .reject and .error; exactly one expectation is allowed" -f $name) -ForegroundColor Red
        exit 1
    }
    if ($hasRejectMarker) { $isReject = $true; $mustFail = $false }
    elseif ($hasErrorMarker) { $isReject = $false; $mustFail = $true }
    else { $isReject = ($name -like '*_error'); $mustFail = $false }

    # Metadata lines at the top of a .expected file declare what the case claims.
    # The format matches tests/stdlib/*.expected so the two harnesses read the same
    # vocabulary:
    #
    #   [backends=interp,cpp]   which engines this case makes a claim about.
    #                           Omitted means all three.
    #
    # `backends=` states a documented capability boundary, and it is deliberately not
    # the same mechanism as the known-defect ledger:
    #
    #   a defect    something we intend to fix. It lives in tools/known-defects.psd1,
    #               names an owner and a task, and MUST be deletable.
    #   a boundary  something we have decided not to build. The self-hosted backend has
    #               no vec<T> lowering by decision, so it is not on a path to being
    #               fixed and must never appear in a defect ledger - an entry that can
    #               never be cleared is a permanent exemption wearing a defect's clothes.
    #
    # Omitting a backend is not a free pass, though: if the omitted engine nonetheless
    # satisfies the case, that means the boundary moved and nobody said so. That is
    # UNEXPECTED-PASS and it fails the run, so a declaration cannot quietly outlive its
    # reason the way a stale ledger entry would.
    $expected = ''
    $declaredBackends = $backends
    # Whether the case stated its engines, as opposed to inheriting them. The two are the same
    # judgement here and must not be the same record: a case that omits [backends=...] is judged on all
    # three by default, and if that happens to be what it meant, correct behaviour covers a missing
    # declaration. Measured: case 80 had no header line at all and nothing noticed, because the default
    # value was exactly the value it would have declared.
    $backendsDeclared = $false
    if (Test-Path $expPath) {
        $body = New-Object System.Collections.Generic.List[string]
        foreach ($line in (Get-Content $expPath)) {
            if ($line -match '^\s*\[([A-Za-z][A-Za-z0-9_-]*)\s*=\s*(.*)\]\s*$') {
                $metaKey = $Matches[1]
                $metaValue = $Matches[2].Trim()
                switch ($metaKey) {
                    'backends' {
                        $rawDeclared = @($metaValue.Split(',') |
                                ForEach-Object { $_.Trim() } |
                                Where-Object { $_ })
                        $mapped = New-Object System.Collections.Generic.List[string]
                        foreach ($token in $rawDeclared) {
                            $lookup = $token.ToLowerInvariant()
                            if (-not $backendFromDeclared.ContainsKey($lookup)) {
                                Write-Host ("difftest: FAILED {0} declares backends={1}; '{2}' is not an engine. Use {3}." -f `
                                        $name, $metaValue, $token, $canonicalBackendList) -ForegroundColor Red
                                exit 1
                            }
                            $mapped.Add($backendFromDeclared[$lookup])
                        }
                        $declaredBackends = @($mapped | Select-Object -Unique)
                        $backendsDeclared = $true
                    }
                    default {
                        # A misspelt key would otherwise be silently absorbed and the
                        # declaration would not take effect. No difftest expectation
                        # contains a bracketed line, so anything shaped like one is a
                        # mistake worth stopping for.
                        Write-Host ("difftest: FAILED {0} has an unknown expectation key '{1}' in {2}" -f $name, $metaKey, $expPath) -ForegroundColor Red
                        exit 1
                    }
                }
                continue
            }
            $body.Add($line)
        }
        $expected = Normalize (($body -join "`n"))
    }
    if (-not $declaredBackends -or $declaredBackends.Count -eq 0) { $declaredBackends = $backends }
    if (-not $backendsDeclared) { $script:noBackendsHeader.Add($name) }
    if ($declaredBackends.Count -ne $backends.Count) { $script:declaredSubsets = $true }

    $verdicts = [ordered]@{}
    $unexpectedPass = @()
    foreach ($backend in $backends) {
        $state = $backendEnv[$backend]
        if ($state.Dead) {
            $verdicts[$backend] = New-MikoOutcome -State 'ENV_UNREADY' -Kind $state.Kind `
                -Detail 'backend marked unavailable earlier in this run'
        } else {
            Write-Trace "$name $backend"
            switch ($backend) {
                'interp' { $obs = Run-Interp $src }
                'cpp' { $obs = Run-Cpp $name $src }
                'self' { $obs = Run-Self $name $src }
            }
            $verdict = Classify-Backend -Obs $obs -IsReject $isReject -MustFail $mustFail -Expected $expected
            $verdicts[$backend] = $verdict

            if ($verdict.State -eq 'ENV_UNREADY') {
                if ($state.Kind -ne $verdict.Kind) { $state.Kind = $verdict.Kind; $state.Run = 1 }
                else { $state.Run++ }
                if ($state.Run -ge 3) {
                    $state.Dead = $true
                    Write-Host ("difftest: {0} is unusable ({1}); skipping it for the remaining cases" -f $backend, $verdict.Kind) -ForegroundColor Yellow
                }
            } else {
                $state.Run = 0
            }

            # An engine this case makes no claim about. Its failure is the capability
            # boundary being stated, not evidence of a defect; its *success* means the
            # boundary no longer exists and the declaration is out of date.
            if ($declaredBackends -notcontains $backend -and $verdict.State -eq 'PASS') {
                $unexpectedPass += $backend
            }

            if ($verdict.State -ne 'PASS' -and $script:ShowDetail) {
                Write-Host ("    [{0}] {1} {2}: {3}" -f $backend, $verdict.State, $verdict.Kind, $verdict.Detail) -ForegroundColor DarkGray
            }
            # A negative case that passes is only evidence if you can read what the
            # rejection actually said. Quoting the first diagnostic line is a fact;
            # judging whether that diagnostic is the "right" one is not something the
            # harness can know, so it does not try.
            if ($verdict.State -eq 'PASS' -and $verdict.Kind -eq 'reject' -and $script:ShowDetail) {
                $firstLine = ($obs.Stderr -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
                Write-Host ("    [{0}] rejected: {1}" -f $backend, $firstLine) -ForegroundColor DarkGray
            }
        }
    }
    Write-Trace "$name done"

    # --- ledger: a failure is "known" only when it is the failure the ledger names
    $entry = $ledger[$name]
    $unknownFailures = @()
    $knownFailures = @()
    $kindDrift = @()
    foreach ($backend in $backends) {
        if ($verdicts[$backend].State -ne 'FAIL') { continue }
        # Failures on an engine the case does not claim are the stated capability
        # boundary, not new information. They are neither failures nor known defects.
        if ($declaredBackends -notcontains $backend) { continue }
        if ($entry -and ($entry.Backend -contains $backend)) {
            $expectedKind = $($_e=$entry; $k=@($_e.Kind); $b=@($_e.Backend); if ($k.Count -le 1) { $k[0] } else { $ix=[array]::IndexOf($b,$backend); if ($ix -ge 0 -and $ix -lt $k.Count) { $k[$ix] } else { $k[0] } })
            if ($expectedKind -eq '*' -or $expectedKind -eq $verdicts[$backend].Kind) {
                $knownFailures += $backend
                $ledgerUsed["$name|$backend"] = $true
            } else {
                $kindDrift += ("{0}: ledger expects {1}, got {2}" -f $backend, $kindExpr, $verdicts[$backend].Kind)
            }
        } else {
            $unknownFailures += $backend
        }
    }

    # --- ledger: an entry whose case now passes is a stale expectation
    #
    # Keyed by CASE NAME + BACKEND, not by case name. The per-name boolean that used
    # to sit here made a half-fixed defect invisible: one engine still failing set
    # the flag for the whole case, and the scan below never ran for any engine, so an
    # engine that had been repaired never raised STALE-LEDGER, was never counted, and
    # was never mentioned again. 64 and 78 sat with a stale `self` half for exactly
    # this reason, and T55's own S2 step walked straight into it - 67 and 87 became
    # correct on interp while the ledger still claimed interp, and the run reported
    # "0 stale-ledger".
    #
    # That is the same shape as this repo's other instrument failures: silence that
    # cannot be told apart from success. A ledger entry is a claim about ONE engine's
    # behaviour, so it has to be checked one engine at a time.
    if ($entry) {
        foreach ($lb in @($entry.Backend)) {
            $entryVerdict = $verdicts[$lb]
            if (-not $entryVerdict) { continue }
            if ($ledgerUsed.ContainsKey("$name|$lb")) { continue }
            if ($entryVerdict.State -eq 'PASS') {
                $staleNotes.Add(("{0}: ledgered as known {1} on {2} but it now passes - remove it from the entry" -f $name, $entry.Kind, $lb))
            }
        }
    }

    $envUnreadyBackends = @($declaredBackends | Where-Object { $verdicts[$_].State -eq 'ENV_UNREADY' })

    $status = 'pass'
    if ($unknownFailures.Count -gt 0 -or $kindDrift.Count -gt 0 -or $unexpectedPass.Count -gt 0) {
        $status = 'FAIL'
        $failCount++
        foreach ($backend in $unknownFailures) {
            $failureNotes.Add(("{0} [{1}] {2}: {3}" -f $name, $backend, $verdicts[$backend].Kind, $verdicts[$backend].Detail))
        }
        foreach ($drift in $kindDrift) { $failureNotes.Add(("{0} [{1}]" -f $name, $drift)) }
        foreach ($backend in $unexpectedPass) {
            $failureNotes.Add(("{0} [{1}] UNEXPECTED-PASS: the case declares backends={2}, so it makes no claim about {1}, but {1} satisfies it - the capability boundary has moved and the declaration is out of date" -f `
                        $name, $canonicalBackend[$backend], (($declaredBackends | ForEach-Object { $canonicalBackend[$_] }) -join ',')))
        }
    } elseif ($knownFailures.Count -gt 0) {
        $status = 'known'
        $knownCount++
    } elseif ($envUnreadyBackends.Count -gt 0) {
        $status = 'env'
        $envCount++
    }

    $cells = @()
    foreach ($backend in $backends) {
        if ($declaredBackends -notcontains $backend) {
            # Not "skipped" and not "passed": the case states no claim about this
            # engine. n/a is the honest cell, and UNEXPECTED-PASS above is what stops
            # it from being a hiding place.
            $cells += 'n/a'
            continue
        }
        # -Known:<bool>, not -Known <bool>: a [switch] is true whenever it appears,
        # so passing $false positionally still marks the cell as a known defect.
        $cells += Format-MikoStateCell -Outcome $verdicts[$backend] -Known:($knownFailures -contains $backend)
    }

    $rows += [pscustomobject]@{
        Case   = $name
        Interp = $cells[0]
        Cpp    = $cells[1]
        Self   = $cells[2]
        Status = $status
    }
}

foreach ($note in $staleNotes) {
    $staleCount++
    $failureNotes.Add('STALE-LEDGER ' + $note)
}

$rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host

if ($script:declaredSubsets) {
    Write-Host 'difftest: n/a = the case declares [backends=...] and makes no claim about that engine; it is not a skip and not a pass. An engine that satisfies a case it is omitted from raises UNEXPECTED-PASS.' -ForegroundColor DarkGray
    Write-Host ("difftest: engine names are {0} (cpp and self are accepted as aliases in a declaration)" -f $canonicalBackendList) -ForegroundColor DarkGray
}
if ($script:noBackendsHeader.Count -gt 0) {
    Write-Host ("difftest: WARNING: {0} case(s) omit [backends=...]; defaulting to all engines is deprecated: {1}" -f $script:noBackendsHeader.Count, ($script:noBackendsHeader -join ', ')) -ForegroundColor Yellow
}

$passCount = @($rows | Where-Object { $_.Status -eq 'pass' }).Count
Write-Host ("difftest: {0} pass, {1} known, {2} fail, {3} stale-ledger, {4} env-unready  ({5} cases)" -f `
    $passCount, $knownCount, $failCount, $staleCount, $envCount, $rows.Count)

# --- identity of what was measured.
#
# identity must never be able to take the result down with it.
#
# That is not a style preference about output order, it is the failure-isolation layer. The first
# version of this block was placed *before* the summary line and used a path variable that was still
# null at that point; Split-Path threw under $ErrorActionPreference='Stop', and difftest printed no
# summary at all. The result did not say "I do not know what I measured" - the result ceased to exist,
# and a run that had actually completed became indistinguishable from one that crashed.
#
# So: printed after the summary, computed by a library that returns 'unknown' instead of throwing, and
# with the summary already on the wire before any of it runs.
#
# Why the line exists at all: a verdict is only valid for the artifact it ran on. The commit is
# captured at configure time and `cmake --build` never refreshes it (measured, T34), so a binary can
# be many commits behind HEAD while BUILDINFO and --version agree with each other perfectly. Both
# deriving from the same CMake variable, they are equal whether or not both are stale - which is why
# the comparison is against HEAD here, and not against each other.
try {
    $identityLib = Join-Path $script:RepoRoot 'tools/lib/miko-identity.ps1'
    if (Test-Path -LiteralPath $identityLib) {
        . $identityLib
        $headOverride = $env:MIKO_DIFFTEST_HEAD_OVERRIDE
        # Test seam: lets tools/difftest-identity-test.ps1 point the identity computation at a path
        # that cannot be read, so the try/catch below is exercised. Without a seam, the failure path
        # is unreachable on any working machine, and "the diagnostic cannot take the result down with
        # it" would be a claim read off the source instead of a measured property.
        $idExe = if ($env:MIKO_DIFFTEST_IDENTITY_EXE) { $env:MIKO_DIFFTEST_IDENTITY_EXE } else { $cpp }
        $idLine = Get-MikoIdentityLine -CppExe $idExe -RepoRoot $script:RepoRoot `
            -BuildInfoPath (Join-Path $script:RepoRoot 'build-vs-llvm/BUILDINFO') `
            -SelfExe $self -IrValidator $script:clang -HeadOverride $headOverride
        # The count is only meaningful when the binary's own commit is known. Reporting "behind HEAD by 2"
# beside "commit: unknown" would be two answers to one question, and the confident-looking one would
# win. This was caught by the injected-failure case, which is why that case is the main assertion.
$behindCommit = Get-MikoCommitFromVersion -Exe $idExe
$behind = if ($behindCommit -eq 'unknown') { $null } else { Get-MikoBehindCount -RepoRoot $script:RepoRoot -Commit $behindCommit }
        if ($null -ne $behind -and $behind -gt 0) {
            # Staleness is not one condition. If the commits between the binary and HEAD only touched
            # test registration and docs, every reading here is still valid for the compiler's
            # behaviour; if they touched sources or the build, the readings describe a tree that no
            # longer exists. Reporting only the count would force a choice between rebuilding for six
            # minutes after every commit and learning to ignore the warning - and the second is worse.
            # Two dependency sets, because this harness measures more than one thing and the claim gets
            # quoted. src/ and include/ decide what miko.exe does; runtime/ decides what the compiled
            # program does; compiler/.miko decides the bootstrap path; tests/ decides the expectations.
            # A runtime/ change leaves the driver's identity untouched while making every
            # runtime-dependent reading stale, so one number would be narrower than the sentence it
            # appears in.
            $forDriver = Get-MikoArtifactRelevantCount -RepoRoot $script:RepoRoot -FromCommit $behindCommit
            $forReadings = Get-MikoReadingRelevantCount -RepoRoot $script:RepoRoot -FromCommit $behindCommit
            if ($null -ne $forDriver -and $null -ne $forReadings) {
                $driverVerdict = if ($forDriver -eq 0) { 'driver describes the product' } else { 'driver is older than the sources' }
                $readingVerdict = if ($forReadings -eq 0) { 'readings still valid' } else { 'readings describe an older tree' }
                $idLine = $idLine + (" [behind HEAD by {0} commit(s) . artifact-relevant: driver {1} file(s) - {2}; readings {3} file(s) - {4}]" -f $behind, $forDriver, $driverVerdict, $forReadings, $readingVerdict)
            } else {
                $idLine = $idLine + (" [behind HEAD by {0} commit(s) . artifact-relevant: unknown]" -f $behind)
            }
        }
        Write-Host ("difftest: identity: {0}" -f $idLine) -ForegroundColor DarkGray
    } else {
        Write-Host "difftest: identity: unknown (no tools/lib/miko-identity.ps1)" -ForegroundColor DarkGray
    }
} catch {
    # A diagnostic that fails must say so and leave the result alone.
    Write-Host ("difftest: identity: unknown ({0})" -f $_.Exception.Message) -ForegroundColor DarkGray
}
if ($knownCount -gt 0) {
    Write-Host 'difftest: "known" cells are logged defects (tools/known-defects.psd1), not passes: they do not make this run green, and a ledgered case that starts passing fails the run.' -ForegroundColor Yellow
}
foreach ($note in $failureNotes) { Write-Host ("difftest: FAILED {0}" -f $note) -ForegroundColor Red }
if ($envCount -gt 0) {
    foreach ($backend in $backends) {
        $state = $backendEnv[$backend]
        if ($state.Kind) { Write-Host ("difftest: {0}: ENV_UNREADY({1})" -f $backend, $state.Kind) -ForegroundColor Yellow }
    }
    foreach ($problem in $envState.Problems) {
        Write-Host ("difftest:   fix: {0}" -f $problem.Fix) -ForegroundColor Yellow
    }
}

if ($Json) {
    [pscustomobject]@{
        pass       = $passCount
        known      = $knownCount
        fail       = $failCount
        envUnready = $envCount
        cases      = $rows.Count
        failures   = @($failureNotes)
    } | ConvertTo-Json -Depth 3 -Compress
}

Complete-HarnessWorkDir -WorkDir $workDirInfo -Keep:$KeepArtifacts

# Stale entries still fail the run: an out-of-date ledger must stop the gate. They are counted apart
# so that the message is not in the vocabulary of a defect, not so that they stop mattering.
exit (Get-MikoRunExitCode -FailCount ($failCount + $staleCount) -EnvUnreadyCount $envCount)

