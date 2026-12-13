[CmdletBinding()]
param(
    [string]$RepoRoot = ".",
    [string]$CppCompiler = "",
    [string]$SelfCompiler = ""
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path $RepoRoot).Path
. (Join-Path $PSScriptRoot 'lib/miko-workdir.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-compiler-find.ps1')
# Private per-invocation scratch. The old fixed out/type-matrix was recursively deleted
# on startup, which under concurrent runs removed another run's sources mid-compile.
$work = (New-HarnessWorkDir -RepoRoot $root -Name 'type-matrix').Path

# Two compilers, and which one is which is the entire point of this harness.
#
# T81: the candidate list used to be a private copy that omitted
# `build/Release/miko[.exe]` - the layout a Visual Studio build produces. On a
# VS-only tree every candidate missed and the C++ column fell through to
# `dist/miko[.exe]`, the self-hosted compiler. The harness then compared the
# self-hosted front end against itself, reported 0/16 with
# `decision=True position=False` (decisions all matched because it was the same
# compiler; positions missing because that compiler does not emit them), and the
# attribution pointed at the code under test.
#
# Both are now resolved through one shared helper that knows every layout and, more
# importantly, checks what the binary *is* rather than trusting where it was found.
# A wrong-kind compiler is a refusal here, not a number.
$cppInfo = Resolve-MikoCompiler -RepoRoot $root -Kind cpp `
    -Explicit $CppCompiler -ExeSuffix (Get-MikoExeSuffix) -Caller 'type-matrix' `
    -RequireFlags @('--emit-ir')
$CppCompiler = $cppInfo.Path

$selfInfo = Resolve-MikoCompiler -RepoRoot $root -Kind self `
    -Explicit $SelfCompiler -ExeSuffix (Get-MikoExeSuffix) -Caller 'type-matrix:self'
$SelfCompiler = $selfInfo.Path

# Belt and braces: the two columns must not be the same binary. If they are, the
# comparison is a tautology and would report perfect agreement.
if ($CppCompiler -eq $SelfCompiler) {
    throw "type-matrix: both columns resolved to the same binary ($CppCompiler); this would compare a compiler against itself"
}

# The sixteen diagnostic inputs come from static15.ps1, which writes them without
# running a compiler when its output is redirected. That is still true, and this file
# still calls it once for exactly that reason.
#
# It used to be described here as "the single source for the fifteen diagnostic
# inputs", and that sentence is no longer complete. T78 found a class the sixteen
# never covered: every "type mismatch" case above is string-into-number
# (03/04/05/10 all write a `"s"` where a number is declared), so numeric-to-numeric
# mismatches - which is what i64 -> i32 narrowing is - had no case at all. The
# matrix stayed green while `dist/miko.exe` accepted programs the other two engines
# refused.
#
# The rule that closes it lives below in $extraCases rather than in static15.ps1 for
# one reason: the subject is this matrix's own coverage gap, and static15's name and
# count ("16") would become wrong the moment a seventeenth case moved in there. Two
# sources is a worse arrangement than one, so the price is paid explicitly in the
# self-check further down: the two sets must not overlap, and every extra case must
# declare what it expects. A second contract is only dangerous while nobody is
# watching it; this one is watched.
& pwsh -NoProfile -File (Join-Path $root 'tools/static15.ps1') $root -Compiler $SelfCompiler *> (Join-Path $work 'static15.log')
if ($LASTEXITCODE -ne 0) { throw 'type-matrix: static15 case generation or self check failed' }

# Cases this matrix owns, beyond the sixteen static15 generates.
#
# `Expect` is required and is what makes the case able to go red. Without it the loop
# below only asks "do the two engines agree", and two engines that agree on the wrong
# answer pass - which is exactly how the narrowing gap survived sixteen green rules.
# A case that can only confirm what is already correct proves nothing.
$extraCases = [ordered]@{
    '17_i64_to_i32_narrowing' = @{
        Expect = 'reject'
        Source = @(
            'fn main() {',
            '    let a: i64 = 1;',
            '    let b: i32 = a;',
            '    print(b);',
            '}'
        )
    }
}

$extraDir = Join-Path $work 'extra'
New-Item -ItemType Directory -Force -Path $extraDir | Out-Null
foreach ($name in $extraCases.Keys) {
    Set-Content -Path (Join-Path $extraDir "$name.miko") -Value $extraCases[$name].Source -Encoding ascii
}

# ---- self-check: two sources must not drift apart without anyone noticing -------
#
# This is the condition Lead attached to allowing a second case source. Three
# separate failures are possible and each is checked, because a self-check that only
# looks one way leaves the other two open:
#
#   A. the same case name in both sets        -> the two definitions would shadow each
#                                                other and whichever loaded last wins
#   B. an extra case with no Expect           -> it can only ever confirm agreement,
#                                                so it cannot go red (the defect that
#                                                made the sixteen green while T78 lived)
#   C. an extra case that declares Expect but
#      is not actually exercised               -> a case that exists on paper only
$static15Names = @(Get-ChildItem (Join-Path $root 'out/static15') -Filter '*.miko' -ErrorAction SilentlyContinue |
                   ForEach-Object { $_.BaseName })
$extraNames = @($extraCases.Keys)
$selfCheckFailures = @()

foreach ($n in $extraNames) {
    if ($static15Names -contains $n) { $selfCheckFailures += "$n : name exists in BOTH static15 and the extra table" }
}
foreach ($n in $extraNames) {
    if (-not $extraCases[$n].ContainsKey('Expect')) { $selfCheckFailures += "$n : extra case has no Expect, so it cannot go red" }
    elseif ($extraCases[$n].Expect -notin @('reject', 'accept')) { $selfCheckFailures += "$n : Expect must be 'reject' or 'accept', got '$($extraCases[$n].Expect)'" }
    if (-not (Test-Path (Join-Path $extraDir "$n.miko"))) { $selfCheckFailures += "$n : declared but not written to disk" }
}
if ($static15Names.Count -eq 0) { $selfCheckFailures += 'static15 produced no cases, so the overlap check is vacuous' }

if ($selfCheckFailures.Count -gt 0) {
    Write-Host 'type-matrix: self-check RED - the two case sources have drifted:' -ForegroundColor Red
    foreach ($f in $selfCheckFailures) { Write-Host "  - $f" -ForegroundColor Red }
    exit 1
}
Write-Host ("type-matrix: self-check ok ({0} from static15, {1} extra, no overlap, every extra case declares Expect)" -f `
            $static15Names.Count, $extraNames.Count)

function Invoke-Captured([string]$exe, [string[]]$arguments, [string]$name) {
    $stdout = Join-Path $work "$name.out"
    $stderr = Join-Path $work "$name.err"
    $process = Start-Process -FilePath $exe -ArgumentList $arguments -WorkingDirectory $root -NoNewWindow -PassThru -Wait -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Output = ((Get-Content $stdout -Raw -ErrorAction SilentlyContinue) + "")
        Error = ((Get-Content $stderr -Raw -ErrorAction SilentlyContinue) + "")
    }
}

$rows = @()
$failures = @()
$casesDir = Join-Path $root 'out/static15'

# Both sources, flattened into one list. static15's cases all expect rejection - they
# are diagnostic inputs by construction - while an extra case states its own
# expectation, which is what lets it fail for the right reason.
$allCases = @()
foreach ($source in (Get-ChildItem $casesDir -Filter '*.miko' | Sort-Object Name)) {
    $allCases += [pscustomobject]@{ Name = $source.BaseName; Path = $source.FullName; Expect = 'reject' }
}
foreach ($name in ($extraCases.Keys | Sort-Object)) {
    $allCases += [pscustomobject]@{
        Name   = $name
        Path   = (Join-Path $extraDir "$name.miko")
        Expect = $extraCases[$name].Expect
    }
}

foreach ($case in $allCases) {
    $name = $case.Name
    $selfIr = Join-Path $work "$name.self.ll"
    $cppIr  = Join-Path $work "$name.cpp.ll"
    # Clear last run's artifacts first: a stale .ll from a previous case would make
    # "was IR written" answer a question about the wrong invocation.
    Remove-Item $selfIr, $cppIr -ErrorAction SilentlyContinue

    $self = Invoke-Captured $SelfCompiler @($case.Path, (Join-Path $work "$name.self")) "$name.self"
    $cpp = Invoke-Captured $CppCompiler @($case.Path, '--compile', '--emit-ir', '-o', $cppIr) "$name.cpp"

    # "Rejected the source" is NOT "exited non-zero". The self-hosted compiler also
    # exits non-zero when linking fails - `stdio.h` missing in a shell without the
    # Visual Studio environment is the everyday example - and that is an environment
    # failure, not a verdict on the program. The two are distinguishable: a refusal
    # stops before emitting IR, so no .ll is written; a link failure leaves the .ll
    # behind because the IR was produced and only the link step fell over.
    #
    # The gate already learned this once: tools/difftest.ps1 grew an ENV_UNREADY
    # outcome for exactly this reason, after scoring every non-zero exit as "the
    # compiler rejected the source".
    $selfWroteIr = Test-Path $selfIr
    $cppWroteIr = Test-Path $cppIr
    $selfReject = ($self.ExitCode -ne 0) -and (-not $selfWroteIr)
    $cppReject = ($cpp.ExitCode -ne 0) -and (-not $cppWroteIr)
    $selfEnvFail = ($self.ExitCode -ne 0) -and $selfWroteIr
    $cppEnvFail = ($cpp.ExitCode -ne 0) -and $cppWroteIr

    $selfText = $self.Output + $self.Error
    $cppText = $cpp.Output + $cpp.Error
    $selfHasPosition = $selfText -match ' --> .*:\d+:\d+'
    $cppHasPosition = $cppText -match '\.miko:\d+:\d+'
    $hasPosition = (-not $selfReject -or $selfHasPosition) -and (-not $cppReject -or $cppHasPosition)

    # The case's own expectation decides what "pass" means. Agreement alone is not
    # enough: both engines accepting a program that should be refused is agreement,
    # and that is precisely how T78 stayed invisible through sixteen green rules.
    $matchedExpectation = if ($case.Expect -eq 'reject') {
        $selfReject -and $cppReject
    } else {
        (-not $selfReject) -and (-not $cppReject)
    }

    $status = if ($matchedExpectation -and $hasPosition) { 'pass' } else { 'FAIL' }
    if ($status -eq 'FAIL') {
        $why = @()
        if (-not $matchedExpectation) {
            $why += "expected=$($case.Expect) self=$(if($selfReject){'reject'}else{'accept'}) cpp=$(if($cppReject){'reject'}else{'accept'})"
        }
        if (-not $hasPosition) { $why += 'no-position' }
        if ($selfEnvFail) { $why += 'self-envfail(wrote IR, non-zero exit)' }
        if ($cppEnvFail) { $why += 'cpp-envfail(wrote IR, non-zero exit)' }
        $failures += "$name $($why -join ' ')"
    }
    $rows += [pscustomobject]@{
        Rule     = $name
        Expect   = $case.Expect
        Self     = if ($selfReject) { 'reject' } else { 'accept' }
        Cpp      = if ($cppReject) { 'reject' } else { 'accept' }
        Position = if ($hasPosition) { 'yes' } else { 'no' }
        Status   = $status
    }
}
$rows | Format-Table -AutoSize | Out-String | Write-Host
Write-Host "type-matrix: $($rows.Count - $failures.Count) / $($rows.Count) rules meet their expectation and carry positions"
if ($failures.Count -gt 0) {
    Write-Host ('  failures: ' + ($failures -join ', '))
    exit 1
}
exit 0
