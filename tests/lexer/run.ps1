# F1 lexer regression: six diagnostic boundaries, the F0 span convention, and the
# old-behaviour guards.
#
# The probe is compiled directly (Lexer.cpp, Token.cpp, Diagnostic.cpp) instead of
# through a CMake target, so this material adds no build-system surface.
#
#   pwsh -NoProfile -File tests/lexer/run.ps1
#   pwsh -NoProfile -File tests/lexer/run.ps1 -MikoExe build-f1/miko.exe
#   pwsh -NoProfile -File tests/lexer/run.ps1 -Update      # rewrite the .expected files
#
# Each case in cases/ is one trigger boundary for one DiagnosticCode. The runner
# asserts the checked-in probe report (.expected), the code the case is named for,
# and what the real CLI does with that file. The CRLF and embedded-NUL fixtures are
# generated here rather than committed, because the repository's line-ending gate
# forbids CRLF in tracked .miko files.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
    [string]$MikoExe = "",
    [string]$Compiler = "g++",
    [string[]]$Only = @(),
    [switch]$Update
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path $RepoRoot).Path
$caseDir = Join-Path $PSScriptRoot 'cases'
$work = Join-Path $root 'out/lexer-regression'
New-Item -ItemType Directory -Force -Path $work | Out-Null

if (-not $MikoExe) {
    foreach ($candidate in @(
        (Join-Path $root 'build-f1/miko.exe'),
        (Join-Path $root 'build/miko.exe'),
        (Join-Path $root 'dist/miko.exe')
    )) {
        if (Test-Path $candidate) { $MikoExe = $candidate; break }
    }
}
if (-not $MikoExe) { throw 'lexer-regression: no miko binary found; pass -MikoExe' }
$MikoExe = (Resolve-Path $MikoExe).Path

$failures = New-Object System.Collections.Generic.List[string]
function Fail([string]$message) { $script:failures.Add($message) | Out-Null }

# --- build the probe -------------------------------------------------------
$probe = Join-Path $work 'miko-lexer-probe.exe'
$sources = @(
    (Join-Path $PSScriptRoot 'probe.cpp'),
    (Join-Path $root 'src/lexer/Lexer.cpp'),
    (Join-Path $root 'src/lexer/Token.cpp'),
    (Join-Path $root 'src/diagnostic/Diagnostic.cpp')
)
$compileArgs = @('-std=c++17', '-O1', '-I', (Join-Path $root 'include')) + $sources + @('-o', $probe)
& $Compiler @compileArgs
if ($LASTEXITCODE -ne 0) { throw "lexer-regression: probe compile failed ($Compiler)" }

function Invoke-Probe([string]$path) {
    $report = & $probe $path 2>&1
    if ($LASTEXITCODE -ne 0) { throw "lexer-regression: probe failed on $path" }
    return ($report -join "`n")
}

function Assert-NoMismatch([string]$name, [string]$report) {
    foreach ($line in ($report -split "`n")) {
        if ($line.StartsWith('MISMATCH')) { Fail "$name : $line" }
    }
}

# --- case table ------------------------------------------------------------
# Code    : the DiagnosticCode the case must produce (first diagnostic); '' means
#           the case is valid and must produce none.
# CliExit : exit status of `miko <case> --debug-tokens`. This is the old-behaviour
#           claim: main.cpp stops at the first Invalid token with status 1, so a
#           case whose only change is a new diagnostic (unterminated comment)
#           still exits 0.
$cases = [ordered]@{
    'invalid_character'        = @{ Code = 'E_LEX_INVALID_CHARACTER'; CliExit = 1 }
    'unterminated_string'      = @{ Code = 'E_LEX_UNTERMINATED_STRING'; CliExit = 1 }
    'unterminated_char'        = @{ Code = 'E_LEX_UNTERMINATED_CHAR'; CliExit = 1 }
    'unterminated_char_shapes' = @{ Code = 'E_LEX_UNTERMINATED_CHAR'; CliExit = 1 }
    'unterminated_comment'     = @{ Code = 'E_LEX_UNTERMINATED_COMMENT'; CliExit = 0 }
    'invalid_escape_string'    = @{ Code = 'E_LEX_INVALID_ESCAPE'; CliExit = 1 }
    'invalid_escape_char'      = @{ Code = 'E_LEX_INVALID_ESCAPE'; CliExit = 1 }
    'invalid_number_radix'     = @{ Code = 'E_LEX_INVALID_NUMBER'; CliExit = 1 }
    'invalid_number_separator' = @{ Code = 'E_LEX_INVALID_NUMBER'; CliExit = 1 }
    'valid_edge_cases'         = @{ Code = ''; CliExit = 0 }
}

foreach ($name in $cases.Keys) {
    if ($Only.Count -gt 0 -and $Only -notcontains $name) { continue }

    $casePath = Join-Path $caseDir "$name.miko"
    $expectedPath = Join-Path $caseDir "$name.expected"
    $relative = "tests/lexer/cases/$name.miko"

    Push-Location $root
    try {
        $report = Invoke-Probe $relative
    } finally {
        Pop-Location
    }
    Assert-NoMismatch $name $report

    if ($Update) {
        # LF only: the repository normalises text to LF on commit, and comparing
        # byte-for-byte is the point of these files.
        [System.IO.File]::WriteAllText($expectedPath, ($report -replace "`r`n", "`n") + "`n")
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

    if ($cases[$name].Code) {
        $first = ($report -split "`n" | Where-Object { $_.StartsWith('DIAG ') } | Select-Object -First 1)
        if (-not $first) {
            Fail "$name : expected a diagnostic, none reported"
        } elseif (-not $first.StartsWith("DIAG $($cases[$name].Code) error ")) {
            Fail "$name : expected $($cases[$name].Code), got [$first]"
        }
    } else {
        if ($report -match 'DIAG ') { Fail "$name : valid program produced a diagnostic" }
    }

    # CLI behaviour of the same file through the real binary. `--debug-tokens`
    # prints one line per token and stops after printing the first Invalid one, so
    # the expected line count comes from the token list rather than a guess: a
    # lexeme that contains a newline occupies continuation lines that do not start
    # with the file path, which keeps the count exact.
    $stdoutPath = Join-Path $work "$name.stdout"
    $stderrPath = Join-Path $work "$name.stderr"
    $process = Start-Process -FilePath $MikoExe -ArgumentList @($relative, '--debug-tokens') `
        -WorkingDirectory $root -NoNewWindow -PassThru -Wait `
        -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    $lines = @(Get-Content $stdoutPath)
    $stderrLength = (Get-Item $stderrPath).Length

    $tokenLines = @($report -split "`n" | Where-Object { $_.StartsWith('TOKEN ') })
    $firstInvalid = -1
    for ($i = 0; $i -lt $tokenLines.Count; $i++) {
        if ($tokenLines[$i] -match '^TOKEN Invalid ') { $firstInvalid = $i; break }
    }
    $printed = if ($firstInvalid -ge 0) { $firstInvalid + 1 } else { $tokenLines.Count }
    $startLines = @($lines | Where-Object { $_.StartsWith($relative) })

    if ($process.ExitCode -ne $cases[$name].CliExit) {
        Fail "$name : --debug-tokens exit $($process.ExitCode), expected $($cases[$name].CliExit)"
    }
    if ($startLines.Count -ne $printed) {
        Fail "$name : --debug-tokens printed $($startLines.Count) token line(s), lexer reported $printed"
    }
    # F0 recorded an empty stderr for the old error path, and F1 does not render
    # diagnostics yet, so stderr must still be empty here.
    if ($stderrLength -ne 0) {
        Fail "$name : --debug-tokens wrote $stderrLength byte(s) to stderr"
    }
    # The print format is unchanged: `file:line:column  Kind` with a backticked lexeme.
    foreach ($line in $startLines) {
        if ($line -notmatch ':\d+:\d+  \S+') {
            Fail "$name : unexpected token line format [$line]"
            break
        }
    }
}

if ($Only.Count -eq 0) {
    # --- CRLF: same lines and columns, only byte offsets shift --------------
    $lf = Join-Path $caseDir 'valid_edge_cases.miko'
    $crlf = Join-Path $work 'valid_edge_cases_crlf.miko'
    $text = [System.IO.File]::ReadAllText($lf) -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText($crlf, ($text -replace "`n", "`r`n"))

    $lfReport = Invoke-Probe 'tests/lexer/cases/valid_edge_cases.miko'
    $crlfReport = Invoke-Probe $crlf
    Assert-NoMismatch 'crlf' $crlfReport
    if ($crlfReport -match 'DIAG ') { Fail 'crlf : CRLF source produced a diagnostic' }

    # Offsets are the only field allowed to differ: strip them and compare.
    $strip = { param($text) ($text -split "`n" | ForEach-Object { $_ -replace ' \d+\.\.\d+ ', ' ' }) -join "`n" }
    if ((& $strip $lfReport) -ne (& $strip $crlfReport)) {
        Fail 'crlf : line/column or token stream changed under CRLF'
    }
    if ($lfReport -match ' \d+\.\.\d+ ' -and ((& $strip $crlfReport)) -eq ((& $strip $lfReport))) {
        # Offsets must actually grow by one byte per preceding line.
        $crlfOffset = [regex]::Matches($crlfReport, ' (\d+)\.\.\d+ ')
        $lfOffset = [regex]::Matches($lfReport, ' (\d+)\.\.\d+ ')
        if ($crlfOffset.Count -gt 0 -and $crlfOffset[0].Groups[1].Value -eq $lfOffset[0].Groups[1].Value) {
            Fail 'crlf : byte offsets did not change, offsets are not counting bytes'
        }
    }

    # --- ASCII-only source: no diagnostic, and non-ASCII is rejected --------
    $ascii = Join-Path $work 'ascii_only.miko'
    [System.IO.File]::WriteAllText($ascii, "fn main() {`n    let x = 1;`n}`n")
    if ((Invoke-Probe $ascii) -match 'DIAG ') { Fail 'ascii : plain ASCII source produced a diagnostic' }

    $utf8 = Join-Path $work 'non_ascii.miko'
    # Outside a string and outside a comment: the old lexer rejected a byte it
    # could not classify as alphanumeric, and that boundary is unchanged. Bytes
    # inside a `//` comment are skipped by the comment scanner, exactly as before.
    [System.IO.File]::WriteAllBytes($utf8, [System.Text.Encoding]::UTF8.GetBytes("fn main() {`n    let zh = 中;`n}`n"))
    $utf8Report = Invoke-Probe $utf8
    Assert-NoMismatch 'non_ascii' $utf8Report
    if ($utf8Report -notmatch 'DIAG E_LEX_INVALID_CHARACTER') {
        Fail 'non_ascii : a non-ASCII byte outside a string and comment must report E_LEX_INVALID_CHARACTER'
    }

    $commentUtf8 = Join-Path $work 'non_ascii_comment.miko'
    [System.IO.File]::WriteAllBytes($commentUtf8, [System.Text.Encoding]::UTF8.GetBytes("fn main() {`n    // 中文 comment`n    let x = 1;`n}`n"))
    $commentReport = Invoke-Probe $commentUtf8
    Assert-NoMismatch 'non_ascii_comment' $commentReport
    if ($commentReport -match 'DIAG ') {
        Fail 'non_ascii_comment : bytes inside a line comment must stay skipped, as before'
    }

    # --- embedded NUL stays a source byte, as F0 states ---------------------
    $nulPath = Join-Path $work 'embedded_nul.miko'
    $prefix = [System.Text.Encoding]::ASCII.GetBytes("fn main() {`n    let x = 1;")
    $suffix = [System.Text.Encoding]::ASCII.GetBytes("`n}`n")
    $bytes = New-Object byte[] ($prefix.Length + 1 + $suffix.Length)
    [Array]::Copy($prefix, 0, $bytes, 0, $prefix.Length)
    $bytes[$prefix.Length] = 0
    [Array]::Copy($suffix, 0, $bytes, $prefix.Length + 1, $suffix.Length)
    [System.IO.File]::WriteAllBytes($nulPath, $bytes)

    $nulReport = Invoke-Probe $nulPath
    Assert-NoMismatch 'embedded_nul' $nulReport
    $nulDiags = @($nulReport -split "`n" | Where-Object { $_.StartsWith('DIAG ') })
    if ($nulDiags.Count -ne 1) {
        Fail "embedded_nul : expected exactly 1 diagnostic, got $($nulDiags.Count)"
    } elseif ($nulDiags[0] -notmatch '^DIAG E_LEX_INVALID_CHARACTER error 2:15 2:16 .*0x00') {
        Fail "embedded_nul : unexpected diagnostic [$($nulDiags[0])]"
    }
    if ($nulReport -notmatch 'TOKEN Invalid 2:15 2:16 26\.\.27 `\\x00`') {
        Fail 'embedded_nul : the NUL byte must stay one Invalid token with a 1-byte span'
    }
    if ($nulReport -notmatch 'TOKEN EndOfFile ') {
        Fail 'embedded_nul : scanning must continue past the NUL to EndOfFile'
    }
    if ($nulReport -notmatch 'TOKEN RightBrace 3:1 ') {
        Fail 'embedded_nul : line counting after the NUL changed'
    }
}

# --- hello.miko baseline from docs/DIAGNOSTICS.md ---------------------------
if ($Only.Count -eq 0) {
    $helloOut = Join-Path $work 'hello.stdout'
    $helloErr = Join-Path $work 'hello.stderr'
    $hello = Start-Process -FilePath $MikoExe -ArgumentList @('examples/hello.miko', '--debug-tokens') `
        -WorkingDirectory $root -NoNewWindow -PassThru -Wait `
        -RedirectStandardOutput $helloOut -RedirectStandardError $helloErr
    $helloLines = @(Get-Content $helloOut)
    if ($hello.ExitCode -ne 0) { Fail "hello : --debug-tokens exit $($hello.ExitCode)" }
    if ($helloLines.Count -ne 24) { Fail "hello : --debug-tokens printed $($helloLines.Count) lines, expected 24" }
    if ($helloLines.Count -gt 0 -and $helloLines[0] -notmatch '^examples/hello\.miko:1:1  KwFn +`fn`$') {
        Fail "hello : first token line changed [$($helloLines[0])]"
    }
    if ((Get-Item $helloErr).Length -ne 0) { Fail 'hello : --debug-tokens wrote to stderr' }

    $runOut = Join-Path $work 'hello_run.stdout'
    $runErr = Join-Path $work 'hello_run.stderr'
    $runProcess = Start-Process -FilePath $MikoExe -ArgumentList @('examples/hello.miko', '--run') `
        -WorkingDirectory $root -NoNewWindow -PassThru -Wait `
        -RedirectStandardOutput $runOut -RedirectStandardError $runErr
    if ($runProcess.ExitCode -ne 0) { Fail "hello : --run exit $($runProcess.ExitCode)" }
    $runText = (Get-Content -Raw $runOut) -replace "`r`n", "`n"
    if ($runText -ne "30`n") {
        Fail "hello : --run printed [$($runText.Trim())], expected 30 and a newline"
    }
    if ((Get-Item $runErr).Length -ne 0) { Fail 'hello : --run wrote to stderr' }
}

if ($failures.Count -gt 0) {
    Write-Host "lexer-regression: $($failures.Count) failure(s)"
    foreach ($failure in $failures) { Write-Host "  $failure" }
    exit 1
}

Write-Host "lexer-regression: $($cases.Count) cases, CRLF/ASCII/non-ASCII/embedded-NUL fixtures, hello baseline - all passed"
exit 0
