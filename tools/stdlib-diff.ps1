# stdlib-diff.ps1 - every tests/stdlib case is compiled by all three engines.
#
# What each column actually asserts
# ---------------------------------
# The three columns do NOT assert the same thing, and the difference matters:
#
#   interp      runs the case (`--run`) and compares stdout against the case's
#               `.expected`. A real answer comparison.
#   cpp-llvm    compiles to IR (`--compile --emit-ir`) and asserts exit 0 plus a
#               well-formed module on disk. It never links and never runs.
#   self-llvm   same: `--emit-ir`, exit 0, module present. Never links, never runs.
#
# So this harness answers "does it compile, and does the interpreter print the
# expected text" - it does NOT answer "do the three engines agree on the answer".
# That question belongs to tools/difftest.ps1, whose Run-Cpp links the IR into an
# executable and runs it, then compares all three engines against each other.
#
# This distinction is load-bearing, not pedantry. During T4 the `to_string_char`
# defect produced perfectly legal IR - a headerless pointer - that compiled cleanly
# on both LLVM backends and exploded only at run time when `len` read `text-16`.
# Any "is the output correct" criterion attached to this harness would have gone
# green on a broken compiler. If you need output correctness, gate on difftest.
#
# The defect this file exists to stop repeating
# --------------------------------------------
# This harness passed `self.ll` - a *file name* - as the self compiler's output
# *prefix*. compiler/main_ll.miko writes `prefix + ".ll"`, so the IR landed in
# `self.ll.ll` while the assertion looked for `self.ll`, found nothing, and reported
# FAIL. The self column therefore reported FAIL for every case, always, whatever the
# compiler did: three healthy import cases were counted as P0-STD-004 defects and the
# task was scoped off a measurement that could not have been anything but red.
#
# The two engines disagree about what the last argument means, which is why one path
# served both and was wrong for one of them:
#
#   C++ compiler     <src> --compile --emit-ir -o <file>     a full file name
#   self compiler    --emit-ir <src> <prefix>                a prefix; .ll is appended
#
# Both are now driven through the same shape: give each engine a prefix, and ask for
# `prefix + '.ll'`. One convention, one assertion, no place for the two to drift.
#
# Case metadata (tests/stdlib/<name>.expected)
# --------------------------------------------
#   kind=pass | fail          pass: exit 0 and stdout matches. fail: exit != 0 with a
#                             diagnostic (a .reject-style case).
#   stdout=<text>             expected stdout for kind=pass.
#   backends=<a,b,c>          optional. Which engines this case makes a claim about.
#                             Omitted means all three. A case that declares a subset
#                             is not asserting anything about the engines it omits.
#
# `backends=` is how a documented capability boundary is stated, and it is not the
# same thing as a known defect:
#
#   a defect            something we intend to fix; it lives in tools/known-defects.psd1
#                       and must be deletable.
#   a capability gap    something we have decided not to support; it lives here, in the
#                       case metadata and in docs/STDLIB_API.md, and it must stay
#                       falsifiable.
#
# So an engine that a case did NOT declare must not pass. If it does, the case's
# statement about the world has expired and this harness reports UNEXPECTED-PASS and
# counts it as a failure. That is the difference between "we fixed the defect" and
# "our statement is now wrong": both deserve a red, for different reasons.
#
# Exit codes
# ----------
#   0    every case agrees
#   n>0  the number of cases that failed (real defects + unexpected passes)
#   78   a compiler this run was told to use is missing (ENV_UNREADY, not a defect)
#
# The shadow stdlib root
# ----------------------
# Adversarial fixtures have to be importable, and `imp_resolve` only ever searches
# `stdlib/<a/b>.miko` and `packages/<pkg>/...` relative to the working directory.
# Neither `stdlib/**` nor `packages/**` belongs to a test, so each run builds a shadow
# root - a fresh copy of the real stdlib with `tests/stdlib/fixtures/` laid on top -
# and runs both compilers with that as their working directory. Production resolution
# is untouched: it finds `stdlib/core/math.miko` where it always did, it is just a
# different tree.
#
# A copy is one edit away from being stale, so the copy is rebuilt every run, its
# source and file count are printed, and the source's fingerprint is compared with the
# copy's. If they differ the run refuses to report a verdict on a stale tree.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$CppCompiler = "",
    [string]$SelfCompiler = "",
    [string]$WorkDir = "",
    # Where the cases live. Defaulted rather than hardcoded so a test can drive this harness
    # with its own corpus - the point of that being a red test for the lane, which has to
    # show a real defect reaching CI as a failure. Substituting a corpus is a testability
    # need, not a feature: the default is the only path CI uses.
    [string]$CasesDir = "",
    [int]$TimeoutMs = 120000
)

$ErrorActionPreference = "Stop"
$root = (Resolve-Path $RepoRoot).Path

. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-compiler-find.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-workdir.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-outcome.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-ir.ps1')

$exeSuffix = Get-MikoExeSuffix
$workParent = if ($WorkDir) { $WorkDir } else { Join-Path $root 'out/stdlib-diff' }
$work = (New-HarnessWorkDir -RepoRoot $root -Name 'stdlib-diff' -Explicit $workParent).Path
# IR validation scratch. Test-MikoIr compiles each .ll with clang, so it needs somewhere to put
# the object file; that directory is created once and reused.
$script:scratchDir = Join-Path $work 'ir-validate'
New-Item -ItemType Directory -Force -Path $script:scratchDir | Out-Null
$script:root = $root
$logs = Join-Path $work 'logs'
$stage = Join-Path $work 'stage'
New-Item -ItemType Directory -Force -Path $logs, $stage | Out-Null

$casesDir = if ($CasesDir) { (Resolve-Path -LiteralPath $CasesDir).Path } else { Join-Path $root 'tests/stdlib' }
$fixturesDir = Join-Path $casesDir 'fixtures'

# --- shadow stdlib root ----------------------------------------------------
function New-ShadowRoot {
    param([string]$Destination, [string]$SourceStdlib, [string]$FixtureRoot)

    if (Test-Path $Destination) { Remove-Item $Destination -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null

    $sourceCount = 0
    if (Test-Path $SourceStdlib) {
        $copy = Join-Path $Destination 'stdlib'
        Copy-Item $SourceStdlib $copy -Recurse -Force
        $sourceCount = @(Get-ChildItem $copy -Recurse -File -Filter *.miko).Count
    }

    $fixtureCount = 0
    if (Test-Path $FixtureRoot) {
        # Fixtures land under stdlib/fixtures/<name>.miko so `import fixtures.<name>`
        # resolves through the ordinary dotted-to-path rule.
        $fixtureCopy = Join-Path $Destination 'stdlib/fixtures'
        New-Item -ItemType Directory -Force -Path $fixtureCopy | Out-Null
        foreach ($fixture in Get-ChildItem $FixtureRoot -File -Filter *.miko) {
            Copy-Item $fixture.FullName (Join-Path $fixtureCopy $fixture.Name) -Force
            $fixtureCount++
        }
    }

    return [pscustomobject]@{ StdlibFiles = $sourceCount; FixtureFiles = $fixtureCount }
}

# A stable fingerprint of a directory tree: relative path, length and content hash of
# every .miko, in sorted order. `-SkipDirectory` drops one top-level subtree, which is
# how the fixture overlay stays out of the "does this copy match its source" answer.
function Get-TreeFingerprint {
    param([string]$Path, [string]$SkipDirectory = '')
    if (-not (Test-Path $Path)) { return '' }
    $lines = @(foreach ($file in (Get-ChildItem $Path -Recurse -File -Filter *.miko | Sort-Object FullName)) {
            $relative = $file.FullName.Substring($Path.Length).TrimStart('\', '/') -replace '\\', '/'
            if ($SkipDirectory -and ($relative -eq $SkipDirectory -or $relative.StartsWith("$SkipDirectory/"))) {
                continue
            }
            $hash = (Get-FileHash $file.FullName -Algorithm SHA256).Hash.Substring(0, 16)
            "$relative|$($file.Length)|$hash"
        })
    if ($lines.Count -eq 0) { return '' }
    $joined = ($lines -join "`n")
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($joined)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    return (($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '')
}

$shadow = Join-Path $work 'root'
$realStdlib = Join-Path $root 'stdlib'
$copyStats = New-ShadowRoot -Destination $shadow -SourceStdlib $realStdlib -FixtureRoot $fixturesDir

# Same scope on both sides - the whole stdlib tree, with the fixture overlay excluded
# from the copy - so the two fingerprints answer one question: is this copy the source?
$sourcePrint = Get-TreeFingerprint -Path $realStdlib
$shadowPrint = Get-TreeFingerprint -Path (Join-Path $shadow 'stdlib') -SkipDirectory 'fixtures'

Write-Host ("stdlib-diff: shadow root {0}" -f $shadow)
Write-Host ("stdlib-diff: copied stdlib from {0} - {1} .miko file(s), {2} fixture(s)" -f `
        $realStdlib, $copyStats.StdlibFiles, $copyStats.FixtureFiles)
Write-Host ("stdlib-diff: source stdlib fingerprint {0}" -f $sourcePrint)
Write-Host ("stdlib-diff: shadow stdlib fingerprint {0}" -f $shadowPrint)

if ($sourcePrint -ne $shadowPrint) {
    Write-Host "stdlib-diff: FAIL the shadow root is not a faithful copy of the real stdlib - refusing to report a verdict measured against a stale tree"
    exit 1
}
Write-Host "stdlib-diff: shadow stdlib matches its source"

# --- compilers -------------------------------------------------------------
function Resolve-Compiler([string]$explicit, [string[]]$candidates, [string]$label) {
    if ($explicit) {
        if (Test-Path -LiteralPath $explicit -PathType Leaf) { return (Resolve-Path -LiteralPath $explicit).Path }
        throw "ENV_UNREADY: $label was requested but not found: $explicit"
    }
    foreach ($candidate in $candidates) {
        # -PathType Leaf: `dist/miko` also names a directory on a machine that built
        # with no suffix, so a plain Test-Path would accept one as an executable.
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return (Resolve-Path -LiteralPath $candidate).Path }
    }
    throw "ENV_UNREADY: $label was not found"
}

try {
    # One shared candidate list and a kind check, not a private list that can miss a
    # layout. T81: every private copy of this list omitted build/Release, so a VS-only
    # tree fell through to dist/ and the C++ column was silently the self-hosted
    # compiler. A wrong-kind compiler is now a refusal rather than a number.
    $cppResult = Resolve-MikoCompiler -RepoRoot $root -Kind cpp `
        -Explicit $CppCompiler -ExeSuffix $exeSuffix -Caller 'stdlib-diff:cpp' -MissingIsEnvGap
    if (-not $cppResult) { throw 'ENV_UNREADY: C++ compiler was not found' }
    $cpp = $cppResult.Path

    $selfResult = Resolve-MikoCompiler -RepoRoot $root -Kind self `
        -Explicit $SelfCompiler -ExeSuffix $exeSuffix -Caller 'stdlib-diff:self' -MissingIsEnvGap
    if (-not $selfResult) { throw 'ENV_UNREADY: self-hosted compiler was not found' }
    $self = $selfResult.Path
} catch {
    Write-Host "ENV_UNREADY(78): $($_.Exception.Message)"
    exit 78
}

# --- capture ---------------------------------------------------------------
function Normalize([string]$text) {
    if ($null -eq $text) { return "" }
    $text = $text -replace "`r`n", "`n"
    return $text.TrimEnd("`n", "`r")
}

function Invoke-Captured([string]$exe, [string[]]$arguments, [string]$stdoutPath, [string]$stderrPath, [string]$workingDirectory) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    # Both engines run inside the shadow root: that is the only reason an adversarial
    # fixture is importable without writing into the real stdlib.
    $psi.WorkingDirectory = $workingDirectory
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    foreach ($argument in $arguments) { [void]$psi.ArgumentList.Add($argument) }
    $process = [System.Diagnostics.Process]::Start($psi)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMs)) {
        try { $process.Kill($true) } catch { }
        $stdoutTask.GetAwaiter().GetResult() | Set-Content $stdoutPath -Encoding utf8
        $stderrTask.GetAwaiter().GetResult() | Set-Content $stderrPath -Encoding utf8
        return [pscustomobject]@{ ExitCode = -1; Stdout = ""; Stderr = "timeout"; TimedOut = $true }
    }
    $process.WaitForExit()
    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $stdout | Set-Content $stdoutPath -Encoding utf8
    $stderr | Set-Content $stderrPath -Encoding utf8
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Stdout = (Normalize $stdout); Stderr = (Normalize $stderr); TimedOut = $false }
}

function Read-Expectation([string]$path) {
    $kind = ""
    $stdout = ""
    $backends = @()
    $symbols = @()
    $absent = @()
    $irPolicy = "valid"
    foreach ($line in (Get-Content $path)) {
        if ($line -like "kind=*") { $kind = $line.Substring(5).Trim() }
        if ($line -like "stdout=*") { $stdout = $line.Substring(7) }
        if ($line -like "symbols=*") {
            $symbols = @($line.Substring(8).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        if ($line -like "absent=*") {
            $absent = @($line.Substring(7).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        if ($line -like "backends=*") {
            $backends = @($line.Substring(9).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        # `ir=` was written in one case's .expected and read by nothing, so it was decoration: the
        # case said its IR was not validated and the harness never looked at the declaration. It is
        # parsed now, and the only accepted value states the case *expects* invalid IR.
        if ($line -like "ir=*") { $irPolicy = $line.Substring(3).Trim() }
    }
    if ($kind -notin @("pass", "fail")) { throw "invalid expectation kind in $path" }
    if ($backends.Count -eq 0) { $backends = @('interp', 'cpp-llvm', 'self-llvm') }
    foreach ($backend in $backends) {
        if ($backend -notin @('interp', 'cpp-llvm', 'self-llvm')) {
            throw "unknown backend '$backend' in $path (expected interp, cpp-llvm, self-llvm)"
        }
    }
    if ($irPolicy -notin @("valid", "unvalidated")) {
        throw "invalid ir= in $path (expected valid or unvalidated)"
    }
    return [pscustomobject]@{ Kind = $kind; Stdout = $stdout; Backends = $backends; Symbols = $symbols; Absent = $absent; IrPolicy = $irPolicy }
}

# `symbols=` / `absent=` assert what the module splicing actually kept, by reading the
# emitted IR. Without them "the module is spliced at function granularity" is only a
# claim about code nobody checks: the three import cases prove the unit compiles, not
# that the right functions were selected.
function Get-DefinedSymbols([string]$irPath) {
    if (-not (Test-Path -LiteralPath $irPath)) { return @() }
    return @(Select-String -Path $irPath -Pattern '^define\s+[^@]*@([A-Za-z_][\w]*)\s*\(' |
            ForEach-Object { $_.Matches[0].Groups[1].Value })
}

function Test-BackendUnavailable([string]$stderr) {
    if ($stderr -match '(?im)--compile requires LLVM support') { return $true }
    if ($stderr -match '(?im)LLVM support is (disabled|not enabled|unavailable)') { return $true }
    if ($stderr -match '(?im)LLVM backend is (disabled|not enabled|unavailable)') { return $true }
    return $false
}

# The IR path is `prefix + '.ll'` for BOTH engines. That is the whole repair: one
# convention instead of two, so "the compiler wrote it" and "the harness looked for
# it" cannot disagree.
function Test-IrProduced([string]$prefix) {
    return (Test-Path -LiteralPath "$prefix.ll" -PathType Leaf)
}

function Get-BackendStatus($result, [bool]$expectedPass, [string]$irPrefix, [bool]$classifyUnavailable) {
    if ($classifyUnavailable -and (Test-BackendUnavailable $result.Stderr)) { return "ENV_UNREADY" }
    if ($expectedPass) {
        if ($result.ExitCode -ne 0 -or -not (Test-IrProduced $irPrefix)) { return "FAIL" }

        # Exit 0 plus a file on disk used to be the whole verdict, and that is a fail-open: the
        # self backend writes IR for symbols it never defines and still reports success. Measured
        # on this tree, with an undefined symbol:
        #
        #     miko --emit-ir d_utf8_api.miko d2   ->  success, exit 0
        #     clang -c d2.ll                      ->  error: use of undefined value '@s__is_valid_utf8'
        #
        # So the compiler said yes about IR that does not compile, and this column said PASS.
        # Validating the IR is what closes it - through the same Test-MikoIr that ircheck.ps1 and
        # difftest.ps1 use, because a second implementation of "is this IR valid" would eventually
        # disagree with the first and there would be no way to tell which was wrong.
        # A case may declare `ir=unvalidated`, meaning it deliberately exercises IR that does not
        # compile - prune_failopen feeds the compiler a call to a symbol that exists nowhere,
        # which is how the fail-open behaviour gets recorded. Such a case must not be failed for
        # producing exactly what it is testing. But it must not be invisible either: the status is
        # its own value, counted in the summary, so "IR that does not compile went past this
        # column" is a number somebody can read. Before this, the declaration was unread and the
        # case reported a plain PASS, which is the fail-open hiding inside the harness that exists
        # to find it.
        if ($script:irPolicy -eq 'unvalidated') { return "IR_UNVALIDATED" }

        $irState = Test-MikoIr -Ir "$irPrefix.ll" -ScratchDir $script:scratchDir -WorkingDirectory $script:root
        if ($irState.State -eq 'ENV_UNREADY') { return "ENV_UNREADY" }
        if ($irState.State -eq 'INVALID') {
            # Its own status, not a plain FAIL. "exited 0 but the IR is invalid" is the signature of
            # fail-open, and it has to be countable on its own: folded into FAIL it would look like
            # an ordinary defect, and the whole point is that this engine claims success.
            $script:irInvalidDetail = "$($irState.Kind): $($irState.Detail)"
            return "IR_INVALID"
        }
        return "PASS"
    }
    if ($result.ExitCode -ne 0 -and $result.Stderr -ne "") { return "PASS" }
    return "FAIL"
}

$cases = @(Get-ChildItem $casesDir -Filter "*.miko" -File | Sort-Object Name)
if ($cases.Count -eq 0) { Write-Host "FAIL: no stdlib cases"; exit 1 }

$realDefects = 0
$environmentUnready = 0
$unexpectedPass = 0
# Its own counter: "the engine exited 0 and the IR does not compile" is the fail-open signature.
$irInvalidCount = 0
# Cases that declare ir=unvalidated and did skip validation. Counted so the number is visible.
$irUnvalidatedCount = 0
$rows = @()

foreach ($case in $cases) {
    $expect = Read-Expectation ([IO.Path]::ChangeExtension($case.FullName, ".expected"))
    # The per-case declaration Get-BackendStatus needs. Script scope because that function does
    # not take it as a parameter and threading it through four call sites would invite one of
    # them to be missed.
    $script:irPolicy = $expect.IrPolicy
    $name = $case.BaseName
    # The case source is staged *inside* the shadow root. The C++ front end resolves an
    # import by walking up from the importing file's own path looking for a `stdlib`
    # directory (src/main.cpp:407 `findStdlibRoot`), so staging it anywhere else makes
    # it read the real stdlib while the self compiler reads the shadow - two engines,
    # two different module trees, one comparison. Staging inside the shadow root puts
    # all three engines on the same tree.
    $source = Join-Path $shadow ($name + ".miko")
    Copy-Item $case.FullName $source -Force
    $caseLog = Join-Path $logs $name
    New-Item -ItemType Directory -Force -Path $caseLog | Out-Null

    $observed = [ordered]@{}

    # --- interpreter -------------------------------------------------------
    $interp = Invoke-Captured $cpp @("--run", $source) (Join-Path $caseLog "interp.stdout") (Join-Path $caseLog "interp.stderr") $shadow
    $interpStatus = if ($expect.Kind -eq "pass") {
        if ($interp.ExitCode -eq 0 -and $interp.Stdout -eq $expect.Stdout) { "PASS" } else { "FAIL" }
    } else {
        if ($interp.ExitCode -ne 0 -and $interp.Stderr -ne "") { "PASS" } else { "FAIL" }
    }
    $observed["interp"] = $interpStatus

    # --- C++ compiler IR ---------------------------------------------------
    # -o takes a full file name. The prefix handed to the assertion still carries no
    # extension, so both engines reach Test-IrProduced the same way.
    $cppPrefix = Join-Path $caseLog "cpp"
    $cppResult = Invoke-Captured $cpp @($source, "--compile", "--emit-ir", "-o", "$cppPrefix.ll") `
        (Join-Path $caseLog "cpp.stdout") (Join-Path $caseLog "cpp.stderr") $shadow
    $observed["cpp-llvm"] = Get-BackendStatus $cppResult ($expect.Kind -eq "pass") $cppPrefix $true

    # --- self-hosted compiler IR ------------------------------------------
    # --emit-ir takes a prefix and appends '.ll' itself. Passing 'self.ll' here is the
    # bug this file was fixed for: it produced self.ll.ll while the assertion looked
    # for self.ll, so this column could never be anything but FAIL.
    $selfPrefix = Join-Path $caseLog "self"
    $selfResult = Invoke-Captured $self @("--emit-ir", $source, $selfPrefix) `
        (Join-Path $caseLog "self.stdout") (Join-Path $caseLog "self.stderr") $shadow
    $observed["self-llvm"] = Get-BackendStatus $selfResult ($expect.Kind -eq "pass") $selfPrefix $true

    # --- aggregate ---------------------------------------------------------
    # A declared backend must agree. An engine the case does not speak for must NOT
    # agree: if it passes, this case's statement about what each engine can do has
    # expired, which is a different failure than a defect.
    $declared = $expect.Backends
    $failing = @()
    $unexpected = @()
    $unready = @()
    $irInvalid = @()
    $irUnvalidated = @()
    foreach ($backend in @('interp', 'cpp-llvm', 'self-llvm')) {
        $status = $observed[$backend]
        if ($declared -contains $backend) {
            if ($status -eq "FAIL") { $failing += $backend }
            elseif ($status -eq "IR_INVALID") { $irInvalid += $backend }
            elseif ($status -eq "IR_UNVALIDATED") { $irUnvalidated += $backend }
            elseif ($status -eq "ENV_UNREADY") { $unready += $backend }
        } else {
            # Not declared: PASS is the surprise. ENV_UNREADY is not, because an engine
            # that could not run tells us nothing either way.
            if ($status -eq "PASS") { $unexpected += $backend }
        }
    }

    # "exited 0 but the IR is invalid" is checked before a plain FAIL, because it is the more
    # specific fact: the engine claimed success. Counted under its own name so the number is
    # visible on its own - folded into FAIL it would read as an ordinary defect, and the property
    # worth knowing is that this engine says yes to IR that cannot be compiled.
    if ($irUnvalidated.Count -gt 0) { $irUnvalidatedCount++ }
    if ($irInvalid.Count -gt 0) {
        $status = "IR_INVALID"
        $irInvalidCount++
    } elseif ($failing.Count -gt 0) {
        $status = "FAIL"
        $realDefects++
    } elseif ($unexpected.Count -gt 0) {
        $status = "UNEXPECTED-PASS"
        $unexpectedPass++
    } elseif ($unready.Count -gt 0) {
        $status = "ENV_UNREADY"
        $environmentUnready++
    } else {
        $status = "PASS"
    }

    # --- splicing assertions ----------------------------------------------
    # Read the self-hosted IR and check which module functions it actually defines.
    # A missing `symbols=` entry means a call would be an undefined symbol; an `absent=`
    # entry that is present means the closure kept something it should have pruned.
    $symbolNote = ''
    if ($expect.Symbols.Count -gt 0 -or $expect.Absent.Count -gt 0) {
        $defined = Get-DefinedSymbols "$selfPrefix.ll"
        $missing = @($expect.Symbols | Where-Object { $defined -notcontains $_ })
        $unexpectedlyKept = @($expect.Absent | Where-Object { $defined -contains $_ })
        if ($missing.Count -gt 0) {
            $symbolNote = "splicing is missing $($missing -join ',')"
            if ($status -eq 'PASS') { $status = 'FAIL'; $realDefects++ }
        }
        if ($unexpectedlyKept.Count -gt 0) {
            $symbolNote = "$($symbolNote) kept $($unexpectedlyKept -join ',') which it should have pruned"
            if ($status -eq 'PASS') { $status = 'FAIL'; $realDefects++ }
        }
        if (-not $symbolNote) {
            $symbolNote = " {0} symbol(s) as declared" -f ($expect.Symbols.Count + $expect.Absent.Count)
        }
    }

    $rows += [pscustomobject]@{
        Case     = $name
        Expected = $expect.Kind
        Declared = ($declared -join ',')
        Interp   = $observed['interp']
        CppLLVM  = $observed['cpp-llvm']
        SelfLLVM = $observed['self-llvm']
        Status   = $status
    }
    if ($symbolNote -and $status -ne 'PASS') {
        Write-Host ("stdlib-diff: {0}: {1}" -f $name, $symbolNote)
    }
}

$rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host

# What each column means, printed next to the numbers so the table cannot be read as
# three equivalent checks. One line per column, stated as the assertion it is.
Write-Host 'stdlib-diff: column criteria:'
Write-Host 'stdlib-diff:   interp    = ran the case and its stdout equals .expected'
Write-Host 'stdlib-diff:   cpp-llvm  = compiled to IR with exit 0, and the IR validates'
Write-Host 'stdlib-diff:   self-llvm = compiled to IR with exit 0, and the IR validates'
Write-Host 'stdlib-diff: output equality across all three engines is difftest''s job, not this harness''s.' -ForegroundColor DarkGray

$passed = @($rows | Where-Object { $_.Status -eq 'PASS' }).Count
Write-Host ("stdlib-diff: pass={0}/{1} real-defects={2} unexpected-pass={3} environment-unready={4} ir-invalid={5} ir-unvalidated={6}" -f `
        $passed, $rows.Count, $realDefects, $unexpectedPass, $environmentUnready, $irInvalidCount, $irUnvalidatedCount)
foreach ($row in ($rows | Where-Object { $_.Status -eq 'UNEXPECTED-PASS' })) {
    Write-Host ("stdlib-diff: UNEXPECTED-PASS {0} - it passed on an engine its .expected does not declare, so the capability statement is out of date" -f $row.Case)
}
foreach ($row in ($rows | Where-Object { $_.Status -eq 'IR_INVALID' })) {
    Write-Host ("stdlib-diff: IR-INVALID {0} - an engine exited 0 and wrote IR that does not compile; that is fail-open, not a pass" -f $row.Case)
}

# ir-invalid counts as a real defect, not as an environment problem: the engine ran, claimed
# success, and produced something unusable. Nothing was missing from the environment.
$total = $realDefects + $unexpectedPass + $irInvalidCount
if ($total -gt 0) { exit $total }
if ($environmentUnready -gt 0) { exit 78 }
exit 0

