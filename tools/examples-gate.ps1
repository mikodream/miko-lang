# examples-gate.ps1 - the example code in this repository is executed, or it says why not.
#
# The defect this closes
# ----------------------
# examples/*.miko were never run by anything. difftest collected tests/diff plus
# examples/*_error.miko - the negatives - and the positives were simply not in any list. So the
# code a reader is pointed at as documentation had the same status as prose: present, plausible,
# unverified. The standard library seat found four documentation claims this round whose only
# problem was that nobody had run them (eprint's newline, vec_new's type argument, M2's "do not
# use", M3's "no bounds check"), and three of the four would have been caught by one execution.
#
# What this asserts, per example
# ------------------------------
# Every example is in exactly one of two states, and both are machine-checkable:
#
#   <name>.expected      run it, compare stdout exactly against this file
#   <name>.compileonly   do not run it; the first line is "reason: <why>"; assert it compiles
#
# Nothing is skipped silently. A third state - "no marker" - is a failure, which is the whole
# point: an example with no marker is an example nobody has decided about, and that is how all
# 32 of them got here.
#
# Three ways this gate would report "all good" while checking nothing, all of them guarded:
#
#   empty glob          if the patterns match no files, exit 1. "0 of 0 passed" is the same
#                       output as "everything passed" and must not be.
#   empty expectations  at least one .expected must be non-empty, and at least one example must
#                       produce output. An empty .expected compared against empty output is a
#                       comparison of two absences.
#   compileonly creep   a compileonly marker requires a reason on the reason line, so "why not
#                       run it" cannot become blank.
#
#   pwsh -NoProfile -File tools/examples-gate.ps1 -Compiler <miko> [-RepoRoot .]
#
# Exit codes: 0 every example ran and matched, or was compile-only with a reason; 1 otherwise;
# 78 a required executable is missing (ENV_UNREADY).

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [Parameter(Mandatory = $true)][string]$Compiler,
    [int]$TimeoutMs = 30000,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'examples-gate.ps1 - run every example, or require a stated reason not to.'
    Write-Host ''
    Write-Host '  -Compiler <path>   the miko binary to run examples with'
    Write-Host '  -RepoRoot <path>   repository root (default: parent of this script)'
    Write-Host ''
    Write-Host 'Markers: <name>.expected (compare stdout) or <name>.compileonly (first line "reason: ...").'
    Write-Host 'Exit codes: 0 ok, 1 a problem, 78 ENV_UNREADY.'
    exit 0
}

if (-not (Test-Path -LiteralPath $Compiler -PathType Leaf)) {
    Write-Host "examples-gate: ENV_UNREADY: no compiler at $Compiler"
    Write-Host '  build one first: cmake --build <build> --config Release --target miko'
    exit 78
}
$compilerPath = (Resolve-Path -LiteralPath $Compiler).Path

# Runs an example, optionally feeding it scripted stdin. Without a script the input stream is
# closed immediately, so an example that reads input sees EOF instead of hanging; with one, an
# interactive example becomes a normal deterministic case. Closing the stream matters either way:
# the first time this was measured by hand, guess.miko blocked forever and the survey looked like
# a broken compiler.
function Invoke-Example([string]$Path, [string]$StdinScript = '') {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $compilerPath
    $psi.Arguments = '--run "' + $Path + '"'
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $RepoRoot
    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($StdinScript) {
        $proc.StandardInput.Write($StdinScript)
    }
    $proc.StandardInput.Close()
    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch { }
        return [pscustomobject]@{ Exit = -1; Stdout = ''; Stderr = ''; TimedOut = $true }
    }
    return [pscustomobject]@{
        Exit     = $proc.ExitCode
        Stdout   = $proc.StandardOutput.ReadToEnd()
        Stderr   = $proc.StandardError.ReadToEnd()
        TimedOut = $false
    }
}

function Test-Compiles([string]$Path, [string]$Scratch) {
    $stem = Join-Path $Scratch ([IO.Path]::GetFileNameWithoutExtension($Path))
    $out = & $compilerPath --compile --emit-ir $Path -o "$stem.ll" 2>&1 | Out-String
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Text = $out }
}

$failures = New-Object System.Collections.Generic.List[string]

# ---- collection, with the empty-glob guard ------------------------------------
$examples = @(Get-ChildItem (Join-Path $RepoRoot 'examples') -Filter '*.miko' -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notlike '*_error.miko' } | Sort-Object Name)
$packages = @(Get-ChildItem (Join-Path $RepoRoot 'packages') -Recurse -Filter '*.miko' -File -ErrorAction SilentlyContinue |
    Sort-Object FullName)

if ($examples.Count -eq 0) {
    Write-Host 'examples-gate: FAILED: examples/*.miko matched nothing'
    Write-Host '  "0 of 0 verified" and "all verified" print the same way. If the examples moved,'
    Write-Host '  update this glob; do not let an empty match register as success.'
    exit 1
}
if ($packages.Count -eq 0) {
    Write-Host 'examples-gate: FAILED: packages/**/*.miko matched nothing'
    exit 1
}

Write-Host ("examples-gate: {0} example(s), {1} packaged source file(s)" -f $examples.Count, $packages.Count)

# Scratch beside this script's repository - not beside -RepoRoot, and not in %TEMP%.
#
# This is a constraint of the environment this gate runs in, not a property of the compiler.
# Measured under full access in one run, same binary and same source: `miko --compile --emit-ir`
# writes happily to a path inside this checkout, and fails with "failed to write LLVM IR ...
# permission denied" for every path outside it - %TEMP%, %USERPROFILE%, %USERPROFILE%\Documents
# and C:\Windows\Temp all refused, while PowerShell itself writes to those same directories
# without complaint. So the write window is the workspace, and the spawned program is what gets
# confined.
#
# Stated precisely because the natural reading is "the compiler cannot write temporary files",
# which would be a defect in the compiler and is not one. A gate whose scratch directory the
# compiler cannot write to would report every compile-only example as broken - and then the red
# test, which expects red, would pass while measuring nothing.
$scratch = Join-Path (Split-Path -Parent $PSScriptRoot) ('out/examples-gate/' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $scratch | Out-Null

$ran = 0
$compiledOnly = 0
$nonEmptyExpectations = 0

try {
    foreach ($file in @($examples) + @($packages)) {
        $name = $file.BaseName
        $expectedPath = Join-Path $file.DirectoryName ($name + '.expected')
        $compileOnlyPath = Join-Path $file.DirectoryName ($name + '.compileonly')
        $patternPath = Join-Path $file.DirectoryName ($name + '.pattern')
        $stdinPath = Join-Path $file.DirectoryName ($name + '.stdin')

        # Scripted input, for examples that read from stdin. A program that asks questions can be
        # run deterministically; marking it compile-only would leave it never executed, and the
        # promise "every example runs" would come with an exception that grows. .compileonly is
        # for what structurally cannot run - a library module with no main - not for what is
        # merely interactive.
        $scriptedStdin = ''
        if (Test-Path -LiteralPath $stdinPath) {
            $scriptedStdin = Get-Content -LiteralPath $stdinPath -Raw
            if ($null -eq $scriptedStdin) { $scriptedStdin = '' }
        }

        if (Test-Path -LiteralPath $expectedPath) {
            $expected = (Get-Content -LiteralPath $expectedPath -Raw)
            if ($null -eq $expected) { $expected = '' }
            # Trailing newlines are formatting, not output.
            $expected = $expected.TrimEnd("`r", "`n")

            # An empty .expected is rejected per case, not merely counted. Comparing empty output
            # against an empty file cannot fail, so such a case would sit in the suite looking
            # verified while asserting nothing - the "arm is not measuring anything" shape. The
            # red test found this: its "empty output" case passed until this check existed. A
            # genuinely silent example states its shape with .pattern instead, which is an
            # assertion someone had to write down.
            if ($expected.Length -eq 0) {
                $failures.Add("$name.expected is empty - an empty expectation cannot fail. If the example really prints nothing, assert that with $name.pattern.")
                continue
            }
            $nonEmptyExpectations++

            $result = Invoke-Example $file.FullName $scriptedStdin
            $ran++
            if ($result.TimedOut) {
                $failures.Add("$name did not finish within $($TimeoutMs)ms - it probably reads input, so it needs a .compileonly with a reason")
                continue
            }
            if ($result.Exit -ne 0) {
                $line = ($result.Stderr -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
                $failures.Add("$name exited $($result.Exit): $line")
                continue
            }
            $actual = $result.Stdout.TrimEnd("`r", "`n")
            if ($actual -ne $expected) {
                $failures.Add("$name output does not match $name.expected (expected $($expected.Length) chars, got $($actual.Length))")
                ($expected -split "`n" | Select-Object -First 3) | ForEach-Object { Write-Host ("      want: " + $_) }
                ($actual -split "`n" | Select-Object -First 3) | ForEach-Object { Write-Host ("      got:  " + $_) }
            }
            continue
        }

        # A third state, for output that cannot be a fixed string. The one example that needs it
        # prints the current time: measured, its output differs between two runs of the same
        # binary, so no .expected can ever match it. Leaving it compile-only would mean the
        # clock example is never executed - and it is the example that demonstrates the clock -
        # so instead the shape is asserted.
        if (Test-Path -LiteralPath $patternPath) {
            $pattern = (Get-Content -LiteralPath $patternPath -Raw)
            if ($null -eq $pattern) { $pattern = '' }
            $pattern = $pattern.Trim()
            if (-not $pattern) {
                $failures.Add("$name.pattern is empty - a shape assertion with no shape")
                continue
            }
            $result = Invoke-Example $file.FullName $scriptedStdin
            $ran++
            if ($result.TimedOut) {
                $failures.Add("$name did not finish within $($TimeoutMs)ms")
                continue
            }
            if ($result.Exit -ne 0) {
                $line = ($result.Stderr -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
                $failures.Add("$name exited $($result.Exit): $line")
                continue
            }
            $actual = $result.Stdout.TrimEnd("`r", "`n")
            # (?s) so a multi-line pattern can span the output.
            if ($actual -notmatch ('(?s)' + $pattern)) {
                $failures.Add("$name output does not match $name.pattern")
                Write-Host ("      pattern: " + $pattern)
                ($actual -split "`n" | Select-Object -First 3) | ForEach-Object { Write-Host ("      got:     " + $_) }
            }
            continue
        }

        if (Test-Path -LiteralPath $compileOnlyPath) {
            $marker = Get-Content -LiteralPath $compileOnlyPath
            $reasonLine = @($marker | Where-Object { $_ -match '^\s*reason:\s*\S' })
            if ($reasonLine.Count -eq 0) {
                $failures.Add("$name.compileonly has no 'reason: <why>' line - a compile-only example has to say why")
                continue
            }
            $compiledOnly++
            $compiled = Test-Compiles $file.FullName $scratch
            if ($compiled.Exit -ne 0) {
                $line = ($compiled.Text -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
                $failures.Add("$name is marked compile-only but does not compile: $line")
            }
            continue
        }

        $failures.Add("$name has neither $name.expected nor $name.compileonly - nothing has decided whether it runs")
    }

    # A gate that reports success while comparing nothing. Both halves are checked because
    # either one alone can be satisfied by an empty repository.
    if ($ran -eq 0) {
        $failures.Add('no example was executed - every one was compile-only or unmatched')
    }
    if ($nonEmptyExpectations -eq 0) {
        $failures.Add('every .expected is empty, so no comparison had anything to compare')
    }

    Write-Host ("examples-gate: ran {0}, compile-only {1}, non-empty expectations {2}" -f $ran, $compiledOnly, $nonEmptyExpectations)

    if ($failures.Count -gt 0) {
        Write-Host ''
        foreach ($failure in $failures) { Write-Host "examples-gate: FAILED: $failure" }
        exit 1
    }
    Write-Host 'examples-gate: every example ran and matched, or stated why it only compiles'
    exit 0
} finally {
    Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
}
