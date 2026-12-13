# tools/compiler-find-test.ps1 - the test about the compiler resolver.
#
# T81's shape: six harnesses each had their own list of places to look for a
# compiler, every list omitted the Visual Studio layout, and on a VS-only tree the
# search fell through to the self-hosted binary. type-matrix then compared that
# compiler against itself and reported 0/16 with everything but the position
# matching - a number that looks like a result and is not one.
#
# The fix is one shared candidate list plus an identity check. This script asserts
# the check can actually fire, because a guard nobody has seen fail is not known to
# work. It uses the two real binaries this repository produces, so no fixture is
# needed.
#
# Exit codes: 0 the resolver behaves, 1 it does not, 78 no compiler to test against.
#
#   pwsh -NoProfile -File tools/compiler-find-test.ps1 -RepoRoot .
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'compiler-find-test.ps1 - assert the compiler resolver refuses the wrong kind.'
    Write-Host 'Exit codes: 0 behaves, 1 does not, 78 no compiler to test against.'
    exit 0
}

. (Join-Path $PSScriptRoot 'lib/miko-compiler-find.ps1')

$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
$failures = New-Object System.Collections.Generic.List[string]

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        $problem = & $Body
        if ($problem) {
            $failures.Add("$Name : $problem")
            Write-Host ("  FAIL  {0}: {1}" -f $Name, $problem)
        } else {
            Write-Host ("  ok    {0}" -f $Name)
        }
    } catch {
        $failures.Add("$Name threw: $($_.Exception.Message)")
        Write-Host ("  FAIL  {0}: threw: {1}" -f $Name, ($_.Exception.Message -split "`n")[0])
    }
}

# ---------------------------------------------------------------- fixtures
$cpp = Resolve-MikoCompiler -RepoRoot $RepoRoot -Kind cpp -ExeSuffix $exeSuffix -Caller 'compiler-find-test' -MissingIsEnvGap
$self = Resolve-MikoCompiler -RepoRoot $RepoRoot -Kind self -ExeSuffix $exeSuffix -Caller 'compiler-find-test' -MissingIsEnvGap

if (-not $cpp -or -not $self) {
    Write-Host 'compiler-find-test: ENV_UNREADY: need both a C++ and a self-hosted compiler to run these controls'
    Write-Host '  build them first:'
    Write-Host '    cmake --build build --config Release --target miko'
    Write-Host '    pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot .'
    exit 78
}

Write-Host ''
Write-Host 'compiler-find-test: identity and refusal controls'
Write-Host ''

# ---------------------------------------------------------------- identity
Test-Case 'kind(cpp) identifies the C++ build' {
    $kind = Get-MikoCompilerKind -Compiler $cpp.Path
    if ($kind -ne 'cpp') { return "expected 'cpp', got '$kind' for $($cpp.Path)" }
    return ''
}

Test-Case 'kind(self) identifies the self-hosted build' {
    $kind = Get-MikoCompilerKind -Compiler $self.Path
    if ($kind -ne 'self') { return "expected 'self', got '$kind' for $($self.Path)" }
    return ''
}

# ---------------------------------------------------------------- refusal (the T81 guard)
Test-Case 'asking for cpp and being handed self is refused' {
    try {
        $null = Resolve-MikoCompiler -RepoRoot $RepoRoot -Kind cpp -Explicit $self.Path -ExeSuffix $exeSuffix -Caller 'control'
        return 'the resolver accepted the self-hosted compiler where the C++ one was required'
    } catch {
        if ($_.Exception.Message -notmatch 'REFUSING') { return "refused, but not with the REFUSING wording: $($_.Exception.Message)" }
        return ''
    }
}

Test-Case 'asking for self and being handed cpp is refused' {
    try {
        $null = Resolve-MikoCompiler -RepoRoot $RepoRoot -Kind self -Explicit $cpp.Path -ExeSuffix $exeSuffix -Caller 'control'
        return 'the resolver accepted the C++ compiler where the self-hosted one was required'
    } catch {
        if ($_.Exception.Message -notmatch 'REFUSING') { return "refused, but not with the REFUSING wording: $($_.Exception.Message)" }
        return ''
    }
}

# ---------------------------------------------------------------- positive controls
Test-Case 'kind=cpp resolves to a cpp binary' {
    if ($cpp.Kind -ne 'cpp') { return "resolved kind is '$($cpp.Kind)'" }
    return ''
}

Test-Case 'kind=self resolves to a self binary' {
    if ($self.Kind -ne 'self') { return "resolved kind is '$($self.Kind)'" }
    return ''
}

Test-Case 'the two columns are different binaries' {
    if ($cpp.Path -eq $self.Path) { return "both resolved to $($cpp.Path)" }
    return ''
}

# ---------------------------------------------------------------- the layout that was missing
# The specific regression: build/Release must be in the candidate list. Asserting on
# the list rather than on a filesystem state keeps this test independent of which
# directory happens to exist on the machine.
Test-Case 'build/Release is in the candidate list' {
    $candidates = Get-MikoCompilerCandidates -RepoRoot $RepoRoot -ExeSuffix $exeSuffix -Kind cpp
    $expected = Join-Path $RepoRoot "build/Release/miko$exeSuffix"
    if ($candidates -notcontains $expected) {
        return "the Visual Studio layout is missing from the list: $expected"
    }
    return ''
}

Test-Case 'build-vs-llvm/Release is in the candidate list' {
    $candidates = Get-MikoCompilerCandidates -RepoRoot $RepoRoot -ExeSuffix $exeSuffix -Kind cpp
    $expected = Join-Path $RepoRoot "build-vs-llvm/Release/miko$exeSuffix"
    if ($candidates -notcontains $expected) {
        return "the CI layout is missing from the list: $expected"
    }
    return ''
}

Test-Case 'every harness that resolves a compiler uses the shared list' {
    # The grep that would have caught the original defect: a private candidate list
    # is a list that can drift from this one. Each harness must either call
    # Resolve-MikoCompiler or take its compiler as a mandatory parameter.
    $offenders = @()
    foreach ($harness in @('difftest.ps1', 'stdlib-diff.ps1', 'bootstrap.ps1', 'type-matrix.ps1')) {
        $path = Join-Path $PSScriptRoot $harness
        if (-not (Test-Path $path)) { continue }
        $text = Get-Content $path -Raw
        if ($text -notmatch 'Resolve-MikoCompiler') {
            $offenders += "$harness does not call Resolve-MikoCompiler"
        }
        # A hard-coded build path inside a candidate array is the shape of the defect.
        if ($text -match '(?m)^\s*\(Join-Path \$[A-Za-z]+ "build[^"]*miko') {
            $offenders += "$harness still builds its own candidate list"
        }
    }
    if ($offenders.Count -gt 0) { return ($offenders -join '; ') }
    return ''
}

# ---------------------------------------------------------------- verdict
Write-Host ''
if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "compiler-find-test: FAILED $failure" }
    Write-Host "compiler-find-test: $($failures.Count) failure(s)"
    exit 1
}
Write-Host 'compiler-find-test: the resolver identifies both kinds and refuses the wrong one'
exit 0
