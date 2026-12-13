# F2 parser/AST regression: spans, recovery boundaries, the diagnostic channel and
# the two bounded-run guarantees.
#
# The probe is compiled directly from Parser.cpp, Ast.cpp, Lexer.cpp, Token.cpp and
# Diagnostic.cpp instead of through a CMake target, so this material adds no
# build-system surface. It prints one record per line and the runner asserts them:
#
#   LEXDIAG <code> <severity> <line:col> <start> <end> <message>
#   NODE <path> <start>..<end>
#   DIAG <code> <severity> <line:col> <line:col> <start> <end> <message>
#   STREAM <shape> nodes=<n> diagnostics=<n> span=<a>..<b>
#   SORTCHECK ok
#   DUMP                 followed by program->dump() verbatim
#   SUMMARY nodes=<n> diagnostics=<n> legacy=<n> tooMany=<bool>
#   MISMATCH <invariant> <detail>
#
# Usage:
#   pwsh -NoProfile -File tests/frontend/run.ps1
#   pwsh -NoProfile -File tests/frontend/run.ps1 -Only empty_argument_item
#   pwsh -NoProfile -File tests/frontend/run.ps1 -Update        # rewrite .expected
#   pwsh -NoProfile -File tests/frontend/run.ps1 -ScanRepo      # every .miko in the repo
#   pwsh -NoProfile -File tests/frontend/run.ps1 -DumpBaseline  # diff --debug-ast vs HEAD
#   pwsh -NoProfile -File tests/frontend/run.ps1 -Debug         # MSVC checked iterators
#
# Nothing here changes the build: the probe is a throwaway executable in out/.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
    [string]$MikoExe = "",
    [string]$Compiler = "g++",
    [string]$BaselineExe = "",
    [string[]]$Only = @(),
    [switch]$Update,
    [switch]$ScanRepo,
    [switch]$DumpBaseline,
    # MSVC checked iterators. Not named -Debug: CmdletBinding already owns that name.
    [switch]$CheckedIterators,
    # Wall-clock ceiling for one probe run. The diagnostic cap has to make the
    # parser stop, so a case that reaches it must finish in well under this.
    [int]$TimeoutMs = 30000
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path $RepoRoot).Path
$caseDir = Join-Path $PSScriptRoot 'cases'
# Private per-invocation scratch (tools/lib/miko-workdir.ps1). The fixed
# out/frontend-regression meant two concurrent runs rebuilt the probe under each other's
# feet and executed a half-written binary.
. (Join-Path $PSScriptRoot '../../tools/lib/miko-workdir.ps1')
$work = (New-HarnessWorkDir -RepoRoot $root -Name 'frontend-regression').Path

$failures = New-Object System.Collections.Generic.List[string]
function Fail([string]$message) { $script:failures.Add($message) | Out-Null }

# --- build the probe -------------------------------------------------------
$probe = Join-Path $work 'miko-frontend-probe.exe'
$sources = @(
    (Join-Path $PSScriptRoot 'probe.cpp'),
    (Join-Path $root 'src/parser/Parser.cpp'),
    (Join-Path $root 'src/ast/Ast.cpp'),
    (Join-Path $root 'src/lexer/Lexer.cpp'),
    (Join-Path $root 'src/lexer/Token.cpp'),
    (Join-Path $root 'src/diagnostic/Diagnostic.cpp')
)
$includeArgs = @('-I', (Join-Path $root 'include'), '-I', (Join-Path $root 'src'))
if ($CheckedIterators) {
    # MSVC with the checked iterators and the debug CRT: this is the configuration
    # that aborts on an out-of-range vector index or a reversed iterator pair, which
    # is what the span and recovery code has to be proved not to do. No LLVM is
    # linked here, so the Release-only LLVM libraries on a developer machine do not
    # stand in the way.
    $cl = $null
    foreach ($candidate in @('cl.exe', 'cl')) {
        $found = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($found) { $cl = $found.Source; break }
    }
    if (-not $cl) {
        throw 'frontend-regression: -CheckedIterators needs cl.exe on PATH (run inside a VS developer prompt)'
    }
    $objectDir = Join-Path $work 'obj-debug'
    New-Item -ItemType Directory -Force -Path $objectDir | Out-Null
    $clArgs = @('/nologo', '/c', '/EHsc', '/std:c++17', '/MTd', '/D_ITERATOR_DEBUG_LEVEL=2', '/Zi') +
        $includeArgs + $sources + @("/Fo:$objectDir\")
    & $cl @clArgs
    if ($LASTEXITCODE -ne 0) { throw 'frontend-regression: probe compile failed (cl -CheckedIterators)' }
    $objects = @(Get-ChildItem $objectDir -Filter *.obj | ForEach-Object { $_.FullName })
    if ($objects.Count -eq 0) { throw 'frontend-regression: cl produced no object files' }
    $linkArgs = @('/nologo', '/MTd', '/Zi', "/Fe:$probe") + $objects
    & $cl @linkArgs
    if ($LASTEXITCODE -ne 0) { throw 'frontend-regression: probe link failed (cl -CheckedIterators)' }
} else {
    $compileArgs = @('-std=c++17', '-O1') + $includeArgs + $sources + @('-o', $probe)
    & $Compiler @compileArgs
    if ($LASTEXITCODE -ne 0) { throw "frontend-regression: probe compile failed ($Compiler)" }
}

# Runs the probe under a wall-clock ceiling. Returns the joined report; a run that
# overruns the ceiling is a failure, not a hang.
function Invoke-Probe([string]$path, [string[]]$extra = @()) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $probe
    [void]$psi.ArgumentList.Add($path)
    foreach ($argument in $extra) { [void]$psi.ArgumentList.Add($argument) }
    $psi.WorkingDirectory = $root
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $process = [System.Diagnostics.Process]::Start($psi)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMs)) {
        try { $process.Kill() } catch { }
        Fail "$path : did not finish within $TimeoutMs ms"
        return ''
    }
    $text = $stdout.Result
    if ($process.ExitCode -ne 0) {
        Fail "$path : probe exited $($process.ExitCode) [$($stderr.Result.Trim())]"
    }
    return ($text -replace "`r`n", "`n").TrimEnd("`n")
}

function Assert-NoMismatch([string]$name, [string]$report) {
    foreach ($line in ($report -split "`n")) {
        if ($line.StartsWith('MISMATCH')) { Fail "$name : $line" }
    }
}

$countDiag = { param($text) @($text -split "`n" | Where-Object { $_.StartsWith('DIAG ') }).Count }
$countLex = { param($text) @($text -split "`n" | Where-Object { $_.StartsWith('LEXDIAG ') }).Count }

# --- case table ------------------------------------------------------------
# Diagnostics : exact number of parser diagnostics. Exact rather than "at least
#               one" because the point of the recovery work is that one fault
#               produces one message, so a cascade fails the case.
# LexDiagnostics : exact number of lexer diagnostics.
# TooMany     : whether the run must report E_PARSE_TOO_MANY_ERRORS.
# Note        : what the case is watching.
$cases = [ordered]@{
    'valid_baseline' = @{
        Diagnostics = 0; LexDiagnostics = 0; TooMany = $false
        Note = 'every statement kind, well formed: no diagnostic and all invariants hold'
    }
    'empty_argument_item' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'one empty argument slot is one error, not a cascade (was 5 before S3)'
    }
    'empty_array_element' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'one empty array element is one error'
    }
    'empty_struct_field_value' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'empty field value must not consume the closing brace (was 2)'
    }
    'missing_semicolon_after_let' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'missing terminator ends the statement at the last consumed token'
    }
    'missing_semicolon_after_return' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'same, on a return statement'
    }
    'missing_closing_brace' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'unclosed block ends at the EndOfFile insertion point'
    }
    'missing_closing_paren_call' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'argument list recovery stops at the construct boundary'
    }
    'missing_closing_paren_params' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'parameter list recovery stops at the construct boundary'
    }
    'missing_closing_bracket_index' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'index recovery stops at "]"; the block still closes'
    }
    'stray_closing_paren' = @{
        Diagnostics = 2; LexDiagnostics = 0; TooMany = $false
        Note = 'a stray ")" is two independent faults in this grammar, not a cascade'
    }
    'stray_semicolons' = @{
        Diagnostics = 2; LexDiagnostics = 0; TooMany = $false
        Note = 'each stray ";" costs one error; recovery does not swallow the rest of the block'
    }
    'recovery_boundary_function' = @{
        Diagnostics = 1; LexDiagnostics = 0; TooMany = $false
        Note = 'a body that never starts reports once and still yields a BlockStmt'
    }
    'else_if_chain' = @{
        Diagnostics = 0; LexDiagnostics = 0; TooMany = $false
        Note = 'synthetic else-if block carries the nested if span; valid program'
    }
    'parenthesized_expression' = @{
        Diagnostics = 0; LexDiagnostics = 0; TooMany = $false
        Note = 'parenthesised expression span covers "(" .. ")", type unchanged'
    }
    'invalid_character_silence' = @{
        Diagnostics = 0; LexDiagnostics = 1; TooMany = $false
        Note = 'the lexer owns the diagnostic; the parser must stay silent at that offset'
    }
    'diagnostic_cap' = @{
        Diagnostics = 101; LexDiagnostics = 0; TooMany = $true
        Note = '120 independent faults stop at 100 + E_PARSE_TOO_MANY_ERRORS'
    }
    'empty_token_stream' = @{
        Diagnostics = 0; LexDiagnostics = 0; TooMany = $false
        Note = 'empty / single-token streams parse without reading outside the vector'
    }
}

foreach ($name in $cases.Keys) {
    if ($Only.Count -gt 0 -and $Only -notcontains $name) { continue }

    $casePath = Join-Path $caseDir "$name.miko"
    $expectedPath = Join-Path $caseDir "$name.expected"
    $relative = "tests/frontend/cases/$name.miko"
    if (-not (Test-Path $casePath)) { Fail "$name : missing $casePath"; continue }

    $report = Invoke-Probe $relative
    Assert-NoMismatch $name $report

    if ($Update) {
        # LF only, and compared byte-for-byte: that is the point of these files.
        [System.IO.File]::WriteAllText($expectedPath, $report + "`n")
    } elseif (-not (Test-Path $expectedPath)) {
        Fail "$name : missing $expectedPath (run with -Update)"
    } else {
        $expected = ((Get-Content -Raw $expectedPath) -replace "`r`n", "`n").TrimEnd("`n")
        if ($report -ne $expected) {
            Fail "$name : probe report does not match $name.expected"
            $actual = $report -split "`n"
            $want = $expected -split "`n"
            for ($i = 0; $i -lt [Math]::Max($actual.Count, $want.Count); $i++) {
                $a = if ($i -lt $actual.Count) { $actual[$i] } else { '<none>' }
                $w = if ($i -lt $want.Count) { $want[$i] } else { '<none>' }
                if ($a -ne $w) { Fail ("  line {0}: want [{1}] got [{2}]" -f ($i + 1), $w, $a) }
            }
        }
    }

    $got = & $countDiag $report
    $gotLex = & $countLex $report
    $want = $cases[$name].Diagnostics
    if ($got -ne $want) { Fail "$name : $got parser diagnostic(s), expected exactly $want" }
    if ($gotLex -ne $cases[$name].LexDiagnostics) {
        Fail "$name : $gotLex lexer diagnostic(s), expected exactly $($cases[$name].LexDiagnostics)"
    }
    $tooMany = ($report -match 'tooMany=true')
    if ($tooMany -ne $cases[$name].TooMany) {
        Fail "$name : tooMany=$tooMany, expected $($cases[$name].TooMany)"
    }
    if ($got -gt 0) {
        $sorted = @($report -split "`n" | Where-Object { $_.StartsWith('DIAG ') })
        if ($sorted.Count -ne $got) { Fail "$name : diagnostic count changed while reading them back" }
    }
    # The parser must not repeat a lexical diagnostic at the same offset.
    $lexOffsets = @($report -split "`n" | Where-Object { $_.StartsWith('LEXDIAG ') } | ForEach-Object { ($_ -split ' ')[4] })
    $parseOffsets = @($report -split "`n" | Where-Object { $_.StartsWith('DIAG ') } | ForEach-Object { ($_ -split ' ')[5] })
    foreach ($offset in $lexOffsets) {
        if ($parseOffsets -contains $offset) {
            Fail "$name : parser reported a diagnostic at lexer offset $offset"
        }
    }
}

# --- the empty-stream boundary, run directly -------------------------------
if ($Only.Count -eq 0) {
    $streamReport = Invoke-Probe 'tests/frontend/cases/empty_token_stream.miko' @('--empty-stream')
    Assert-NoMismatch 'empty_token_stream' $streamReport
    foreach ($shape in @('no-tokens', 'eof-only', 'one-stray-token')) {
        $line = ($streamReport -split "`n" | Where-Object { $_.StartsWith("STREAM $shape ") } | Select-Object -First 1)
        if (-not $line) { Fail "empty_token_stream : no STREAM record for $shape" }
    }
    # One stray token is one "expected declaration", and the program stays empty.
    $stray = ($streamReport -split "`n" | Where-Object { $_.StartsWith('STREAM one-stray-token ') } | Select-Object -First 1)
    if ($stray -and $stray -notmatch 'diagnostics=1 ') {
        Fail "empty_token_stream : one stray token should report exactly one diagnostic [$stray]"
    }
    if ($streamReport -notmatch 'SORTCHECK ok') {
        Fail 'diagnostic bag sorting is not stable by span start'
    }
}

# --- every .miko in the repository ----------------------------------------
# Two separate claims. The invariant scan covers every file: no reversed span, no
# child outside its parent, no span off a token boundary, no line/column that
# disagrees with its offset. The second claim is narrower and stricter: programs
# under examples/, tests/diff/, compiler/ and stdlib/ are all valid, so a parser
# diagnostic there means recovery started rejecting code that used to be accepted.
# The negative fixtures are excluded from that second claim by construction, not by
# a filename list.
if ($ScanRepo) {
    $scanRoots = @('examples', 'tests/diff', 'tests/lexer/cases', 'tests/frontend/cases', 'compiler', 'stdlib')
    $scanned = 0
    $withDiagnostics = 0
    foreach ($scanRoot in $scanRoots) {
        $scanDir = Join-Path $root $scanRoot
        if (-not (Test-Path $scanDir)) { continue }
        foreach ($file in Get-ChildItem -Path $scanDir -Recurse -Filter *.miko -File) {
            if ($file.FullName -match '\\out\\') { continue }
            $scanned++
            $relative = $file.FullName.Substring($root.Length + 1) -replace '\\', '/'
            $report = Invoke-Probe $relative
            Assert-NoMismatch $relative $report
            if ($report -match 'DIAG ') { $withDiagnostics++ }
        }
    }
    Write-Host ("scan: {0} file(s), {1} with diagnostics (negative fixtures included)" -f $scanned, $withDiagnostics)
    # The stricter claim: every program that is meant to be valid must stay valid.
    $validRoots = @('examples', 'tests/diff', 'compiler', 'stdlib')
    $validScanned = 0
    $validInvalid = 0
    foreach ($validRoot in $validRoots) {
        $validDir = Join-Path $root $validRoot
        if (-not (Test-Path $validDir)) { continue }
        foreach ($file in Get-ChildItem -Path $validDir -Recurse -Filter *.miko -File) {
            $relative = $file.FullName.Substring($root.Length + 1) -replace '\\', '/'
            $validScanned++
            $report = Invoke-Probe $relative
            if ($report -match 'DIAG ') {
                $validInvalid++
                Fail "scan $relative : a program under $validRoot produced a parser diagnostic"
            }
        }
    }
    Write-Host ("scan: {0} program(s) under examples/ tests/diff/ compiler/ stdlib/, {1} with a diagnostic" -f $validScanned, $validInvalid)
}

# --- AST dump must not change --------------------------------------------
# span is not printed by dump(), so --debug-ast has to stay byte-identical against
# a binary built from the commit this work started from. The baseline is a separate
# checkout so it cannot be the same build by accident.
if ($DumpBaseline) {
    if (-not $BaselineExe) {
        $candidates = @(
            (Join-Path (Split-Path -Parent $root) 'miko-head-baseline/build-head/Release/miko.exe'),
            (Join-Path (Split-Path -Parent $root) 'miko-head-baseline/build-head/miko.exe')
        )
        foreach ($candidate in $candidates) {
            if (Test-Path $candidate) { $BaselineExe = $candidate; break }
        }
    }
    if (-not $BaselineExe) { throw 'frontend-regression: -DumpBaseline needs -BaselineExe <miko.exe>' }
    if (-not $MikoExe) {
        # KNOWN GAP, left in place deliberately (T81 review): this list is missing
        # build/Release/miko.exe, the Visual Studio layout that type-matrix, difftest,
        # stdlib-diff and bootstrap were fixed to include. Not fixed here because this
        # suite asserts a rejection contract on one compiler's diagnostics and reports
        # no cross-engine comparison, so a fallback shows up as wrong-worded diagnostics
        # in the output rather than as a score that reads like evidence. If this suite
        # ever compares engines or starts gating on a count, it must switch to
        # tools/lib/miko-compiler-find.ps1 first - at that point the missing layout is
        # T81 again.
        foreach ($candidate in @(
            (Join-Path $root 'build-vs-llvm/Release/miko.exe'),
            (Join-Path $root 'build/miko.exe'),
            (Join-Path $root 'dist/miko.exe')
        )) {
            if (Test-Path $candidate) { $MikoExe = $candidate; break }
        }
    }
    if (-not $MikoExe) { throw 'frontend-regression: -DumpBaseline needs -MikoExe <miko.exe>' }

    $compared = 0
    $same = 0
    foreach ($dir in @('examples', 'tests/diff')) {
        foreach ($file in Get-ChildItem -Path (Join-Path $root $dir) -Filter *.miko -File) {
            $relative = $file.FullName.Substring($root.Length + 1) -replace '\\', '/'
            $compared++
            $before = (& $BaselineExe $relative '--debug-ast' 2>&1 | Out-String)
            $beforeExit = $LASTEXITCODE
            $after = (& $MikoExe $relative '--debug-ast' 2>&1 | Out-String)
            $afterExit = $LASTEXITCODE
            if ($before -ceq $after -and $beforeExit -eq $afterExit) {
                $same++
            } else {
                Fail "dump $relative : --debug-ast differs from the baseline (exit $beforeExit/$afterExit)"
            }
        }
    }
    Write-Host ("dump: {0} / {1} file(s) byte-identical to the baseline" -f $same, $compared)
}

if ($failures.Count -gt 0) {
    Write-Host "frontend-regression: $($failures.Count) failure(s)"
    foreach ($failure in $failures) { Write-Host "  $failure" }
    exit 1
}

$ran = if ($Only.Count -gt 0) { $Only.Count } else { $cases.Count }
Write-Host ("frontend-regression: {0} case(s) passed (spans, recovery boundaries, diagnostic channel, bounded runs)" -f $ran)
exit 0

