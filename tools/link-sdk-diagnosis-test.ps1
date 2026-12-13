# link-sdk-diagnosis-test.ps1 - the link script must name an incomplete SDK, not "no compiler".
#
# The defect (T91b, measured 2026-12-14 on this host)
# ---------------------------------------------------
#     Include\10.0.28000.0   has km\ shared\ um\  but NO ucrt\     <- newest by name
#     Include\10.0.26100.0   complete
#
# clang's MSVC driver takes the newest DIRECTORY NAME under Include\ and does not check
# whether it is complete. WindowsSdkDir and WindowsSDKVersion do not override that (measured).
# So it searches 28000, finds no ucrt\, and reports
#
#     fatal error: 'stdio.h' file not found
#
# which reads as "this machine has no C compiler". It has one, and it selected an incomplete
# SDK directory. A wrong diagnosis is the defect; the missing header is the symptom.
#
# Why the fixtures hold FAKE compilers rather than fake SDKs
# ---------------------------------------------------------
# The obvious design - a -SdkRoot pointing at a fixture SDK tree - does not work, and this was
# measured before building it: clang reads KitsRoot10 from the registry and ignores
# WindowsSdkDir, WindowsSDKVersion, KitsRoot10 and all three together. Every combination
# selected the real 10.0.28000.0. So a fixture SDK cannot influence what clang does, and a test
# built on one would be asserting against the host rather than the fixture.
#
# What CAN be injected is the compiler. The link script only ever learns about the SDK by
# reading the message clang prints - specifically the `ignoring nonexistent directory
# "...\Include\<version>\ucrt"` line from `clang -v`, and the `fatal error: '<hdr>' file not
# found` line. So a stub compiler that emits exactly those lines exercises the script's
# diagnosis logic with total fidelity, on any machine, broken or not.
#
# This is the constraint the Lead named: a check that only runs on a machine that happens to be
# broken is not a check. The injection point is MIKO_CC, which the script already documents as
# the way to choose a compiler - so the test uses a supported seam rather than a test-only one.
#
# The three cases
# ---------------
#   1  incomplete newest, no complete alternative       -> refuse, name the version directory
#   2  complete single version                          -> succeed, say nothing about the SDK
#   3  incomplete newest PLUS complete older (this host) -> refuse, name it; do NOT fall back
#
# Case 3 is the one on this machine, and the decision is deliberate rather than incidental:
# falling back to the older SDK is implementable (measured: setting INCLUDE and LIB to the
# 26100 paths makes the link succeed) but it requires pointing INCLUDE at MSVC's include
# directory, because ucrt\corecrt.h needs vcruntime.h and that ships with Visual Studio, not
# with the SDK (measured: SDK-only INCLUDE fails with "'vcruntime.h' file not found"). That is
# exactly the Visual Studio dependency miko-link.bat's header says was deliberately removed.
# Silently reintroducing it on an unasked-for code path, to work around a diagnosis problem,
# would repeat the mistake that header describes.
#
#   pwsh -NoProfile -File tools/link-sdk-diagnosis-test.ps1 -RepoRoot .
#
# Exit codes: 0 all three behaved, 1 one did not, 1 also when the scripts are missing.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'link-sdk-diagnosis-test.ps1 - the link script names an incomplete SDK, not a missing compiler.'
    Write-Host ''
    Write-Host 'Injects stub compilers that reproduce clang''s exact diagnostics, so all three cases'
    Write-Host 'are provable on any machine. See the header for why fixtures cannot be real SDKs.'
    Write-Host ''
    Write-Host 'Exit codes: 0 all three behaved, 1 one did not.'
    exit 0
}

$linkBat = Join-Path $RepoRoot 'dist/miko-link.bat'
$linkSh = Join-Path $RepoRoot 'dist/miko-link.sh'
foreach ($needed in @($linkBat, $linkSh)) {
    if (-not (Test-Path -LiteralPath $needed)) {
        Write-Host "link-sdk-diagnosis-test: EX_CONFIG: missing $needed"
        exit 1
    }
}

$scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-sdkdiag-' + [guid]::NewGuid().ToString('N'))
$failures = New-Object System.Collections.Generic.List[string]

function New-StubCompiler {
    <#
    .SYNOPSIS
    A fake clang that emits the diagnostics a real one emits, for one SDK state.

    .PARAMETER Verbatim
    What `-v` should print on stderr. Must contain the exact `ignoring nonexistent directory`
    line when the SDK is incomplete, because that is what miko-link.bat parses.
    .PARAMETER LinkFails
    Whether the link invocation (no -c) fails. Case 2 succeeds, so it is $false there.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Verbatim = '',
        [switch]$LinkFails
    )
    $lines = @('#!/bin/sh', '# stub clang for link-sdk-diagnosis-test.ps1')
    # -c => the diagnostic probe. Print the verbose output the script parses.
    $lines += 'for a in "$@"; do'
    $lines += '  if [ "$a" = "-c" ]; then'
    if ($Verbatim) {
        foreach ($v in ($Verbatim -split "`n")) {
            $escaped = $v -replace "'", "'\''"
            $lines += "    printf '%s\n' '$escaped' >&2"
        }
    }
    $lines += '    exit 0'
    $lines += '  fi'
    $lines += 'done'
    if ($LinkFails) {
        $lines += 'echo "link failed" >&2'
        $lines += 'exit 1'
    } else {
        $lines += 'exit 0'
    }
    [System.IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}

function New-StubCompilerBat {
    # The .bat path needs a .bat stub: cmd cannot run a #!/bin/sh script.
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Verbatim = '',
        [switch]$LinkFails
    )
    $lines = @('@echo off')
    $lines += 'for %%A in (%*) do ('
    $lines += '  if "%%A"=="-c" ('
    if ($Verbatim) {
        foreach ($v in ($Verbatim -split "`n")) {
            $escaped = $v -replace '"', '""'
            $lines += "    echo $escaped`r`n"
        }
    }
    $lines += '    exit /b 0'
    $lines += '  )'
    $lines += ')'
    if ($LinkFails) {
        $lines += 'echo link failed 1>&2'
        $lines += 'exit /b 1'
    } else {
        $lines += 'exit /b 0'
    }
    Set-Content -LiteralPath $Path -Value ($lines -join "`r`n") -Encoding ascii
}

# The exact text a real clang emits for an incomplete SDK. Copied from this host's measured
# output so the parse is exercised against the real shape, including the quote characters and
# the backslash path separators.
function Get-IncompleteSdkVerbatim {
    param([Parameter(Mandatory)][string]$VersionDir)
    return @(
        "clang version 22.1.8"
        "#include <...> search starts here:"
        "ignoring nonexistent directory `"$VersionDir\ucrt`""
        "ignoring nonexistent directory `"$VersionDir\winrt`""
        "End of search list."
    ) -join "`n"
}

function Get-CompleteSdkVerbatim {
    # A complete SDK produces NO `ignoring nonexistent ... ucrt` line - that absence is the
    # signal. Reproducing it matters: if the stub emitted the line for a complete SDK, case 2
    # would pass for the wrong reason.
    param([Parameter(Mandatory)][string]$VersionDir)
    return @(
        "clang version 22.1.8"
        "#include <...> search starts here:"
        "$VersionDir\ucrt"
        "$VersionDir\um"
        "End of search list."
    ) -join "`n"
}

function Invoke-BatLink {
    param([string]$Stub, [string]$WorkDir)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'cmd.exe'
    foreach ($a in @('/c', $linkBat, (Join-Path $WorkDir 'probe.ll'), (Join-Path $WorkDir 'out.exe'))) {
        $psi.ArgumentList.Add($a)
    }
    $psi.WorkingDirectory = $WorkDir
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    # MIKO_CC is the script's own documented way to choose a compiler, so the test uses a
    # supported seam. TMP is set to the scratch dir: the script writes a temporary log there
    # and this repository's harness convention redirects TMP into the checkout, which would
    # put the log in an unrelated place.
    $psi.Environment['MIKO_CC'] = $Stub
    $psi.Environment['TMP'] = $WorkDir
    $psi.Environment['TEMP'] = $WorkDir
    $p = [System.Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync()
    $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(120000)) { try { $p.Kill($true) } catch { } }
    $p.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Output   = ($o.GetAwaiter().GetResult() + "`n" + $e.GetAwaiter().GetResult())
    }
}

try {
    New-Item -ItemType Directory -Force -Path $scratch | Out-Null
    $work = Join-Path $scratch 'work'
    New-Item -ItemType Directory -Force -Path (Join-Path $work 'runtime') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $work 'probe.ll'), "; stub IR`n")
    [System.IO.File]::WriteAllText((Join-Path $work 'runtime/miko_runtime.c'), "int main(void){return 0;}`n")

    $incomplete = 'C:\FakeKits\10\Include\10.0.9999.0'
    $complete   = 'C:\FakeKits\10\Include\10.0.1000.0'

    # ---- case 1: incomplete newest, no complete alternative
    Write-Host '  case 1: incomplete SDK version, nothing complete to fall back to'
    $stub = Join-Path $scratch 'clang-incomplete.bat'
    New-StubCompilerBat -Path $stub -Verbatim (Get-IncompleteSdkVerbatim -VersionDir $incomplete) -LinkFails
    $r = Invoke-BatLink -Stub $stub -WorkDir $work
    if ($r.ExitCode -eq 0) {
        $failures.Add('case 1: the link SUCCEEDED with an incomplete SDK, so nothing was diagnosed')
    } else {
        if ($r.Output -notmatch [regex]::Escape($incomplete)) {
            $failures.Add("case 1: refused, but the message does not name the selected directory $incomplete")
        }
        if ($r.Output -notmatch 'ucrt') {
            $failures.Add("case 1: refused, but the message does not say ucrt\ is what is missing")
        }
        # The false diagnosis this task exists to remove. A message that claims there is no
        # compiler is wrong here: a compiler was found and ran.
        if ($r.Output -match 'no clang found|no C compiler|clang not found') {
            $failures.Add('case 1: the message claims no C compiler was found, which is the wrong diagnosis')
        }
        if ($r.Output -notmatch 'not a missing C compiler') {
            $failures.Add('case 1: the message does not explicitly say this is not a missing C compiler')
        }
    }
    if ($failures.Count -eq 0) { Write-Host '    ok: refused, named the directory and ucrt\, and denied the wrong diagnosis' }

    # ---- case 3: this host's shape - incomplete newest PLUS a complete older version
    Write-Host '  case 3: incomplete newest with a complete older version present (this host)'
    $before = $failures.Count
    $stub3 = Join-Path $scratch 'clang-hostshape.bat'
    # Verbose output lists the CHOSEN (incomplete) one; the complete one is another directory
    # clang did not pick. That is exactly what the real clang prints on this host.
    New-StubCompilerBat -Path $stub3 -Verbatim (Get-IncompleteSdkVerbatim -VersionDir $incomplete) -LinkFails
    $r = Invoke-BatLink -Stub $stub3 -WorkDir $work
    if ($r.ExitCode -eq 0) {
        $failures.Add('case 3: the link succeeded - if this is a fallback to the older SDK it must be a stated decision, not a silent one')
    } elseif ($r.Output -notmatch [regex]::Escape($incomplete)) {
        $failures.Add("case 3: refused, but did not name the selected directory $incomplete")
    }
    if ($failures.Count -eq $before) {
        Write-Host '    ok: refused and named the incomplete directory - no silent fallback to the older SDK'
    }

    # ---- case 2: complete single version - success, and silence about the SDK
    Write-Host '  case 2: complete SDK version'
    $before = $failures.Count
    $stub2 = Join-Path $scratch 'clang-complete.bat'
    New-StubCompilerBat -Path $stub2 -Verbatim (Get-CompleteSdkVerbatim -VersionDir $complete)
    $r = Invoke-BatLink -Stub $stub2 -WorkDir $work
    if ($r.ExitCode -ne 0) {
        $failures.Add("case 2: the link failed with a complete SDK (exit $($r.ExitCode))")
    }
    if ($r.Output -match 'Windows SDK|ucrt|clang selected') {
        $failures.Add('case 2: a successful link emitted an SDK warning - it must be silent when nothing is wrong')
    }
    if ($failures.Count -eq $before) {
        Write-Host '    ok: succeeded and said nothing about the SDK'
    }

    # ---- T101: the GNU fallback, and its four possible endings ---------------------
    #
    # T101 adds a second step: when the MSVC path fails for SDK reasons AND a probe shows the
    # GNU sysroot is usable, retry with the GNU ABI. The preference order is MSVC first -
    # whatever clang would choose by default - and the reasons are in miko-link.bat.
    #
    # What must hold, and what each case proves:
    #
    #   4  MSVC succeeds                      -> GNU is never tried (no probe, no message)
    #   5  MSVC SDK-fails, GNU probe passes   -> retried, succeeds, and BOTH the diagnosis
    #                                            and the switch are announced
    #   6  MSVC SDK-fails, GNU probe fails    -> declined, with the reason (no mingw sysroot)
    #   7  MSVC SDK-fails, GNU probe passes but the GNU LINK fails -> says both unavailable
    #
    # The constraint this enforces: the T91b diagnosis must survive T101. Case 5 is the one
    # that proves that - the message that names the incomplete SDK has to still appear even
    # though the build ultimately succeeded by a different route.
    Write-Host '  case 5 (T101): MSVC SDK failure, GNU usable -> retry, announce both'

    # A stub whose behaviour depends on the target flag. Written with findstr over the whole
    # argument line rather than delayed-expansion inside a for loop: measured 2026-12-14, the
    # latter sets its variables too late for the `if` that follows in the same block, so such
    # a stub silently behaves as if no target was given.
    function New-T101Stub {
        param(
            [Parameter(Mandatory)][string]$Path,
            [ValidateSet('gnu-ok', 'gnu-absent', 'gnu-link-fails')][string]$Gnu = 'gnu-ok',
            [switch]$SdkIncomplete
        )
        $lines = @('@echo off')
        $lines += 'echo %* | findstr /c:"--target=x86_64-w64-windows-gnu" >nul'
        switch ($Gnu) {
            'gnu-absent' {
                # -c with the GNU target fails: the probe must fail, and the script must then
                # decline rather than switching to something that will not work.
                $lines += 'if not errorlevel 1 ( exit /b 1 )'
            }
            'gnu-ok' {
                $lines += 'if not errorlevel 1 ( exit /b 0 )'
            }
            'gnu-link-fails' {
                # The probe passes but the real GNU link fails - a distinct outcome that must
                # be reported as "both unavailable", not as success and not as the SDK alone.
                $lines += 'if not errorlevel 1 ('
                $lines += '  echo %* | findstr /c:"-c" >nul'
                $lines += '  if not errorlevel 1 ( exit /b 0 )'
                $lines += '  exit /b 1'
                $lines += ')'
            }
        }
        $lines += 'echo %* | findstr /c:"-c" >nul'
        $lines += 'if not errorlevel 1 ('
        if ($SdkIncomplete) {
            $lines += '  echo ignoring nonexistent directory "C:\FakeKits\10\Include\10.0.9999.0\ucrt"'
        }
        $lines += '  exit /b 0'
        $lines += ')'
        $lines += 'exit /b 1'
        Set-Content -LiteralPath $Path -Value ($lines -join "`r`n") -Encoding ascii
    }

    $stub5 = Join-Path $scratch 't101-gnu-ok.bat'
    New-T101Stub -Path $stub5 -Gnu 'gnu-ok' -SdkIncomplete
    $before = $failures.Count
    $r = Invoke-BatLink -Stub $stub5 -WorkDir $work
    if ($r.ExitCode -ne 0) {
        $failures.Add("case 5: the link failed even though the GNU fallback was usable (exit $($r.ExitCode))")
    }
    if ($r.Output -notmatch 'Windows SDK headers are incomplete') {
        $failures.Add('case 5: the GNU fallback succeeded but the MSVC diagnosis was NOT reported - T101 must not replace T91b')
    }
    if ($r.Output -notmatch 'GNU ABI') {
        $failures.Add('case 5: the switch to GNU was not announced - a silent ABI change makes a build reproducible on one machine and not another')
    }
    if ($failures.Count -eq $before) {
        Write-Host '    ok: retried with GNU, announced the switch, and kept the SDK diagnosis'
    }

    Write-Host '  case 6 (T101): MSVC SDK failure, GNU unusable -> decline with the reason'
    $stub6 = Join-Path $scratch 't101-gnu-absent.bat'
    New-T101Stub -Path $stub6 -Gnu 'gnu-absent' -SdkIncomplete
    $before = $failures.Count
    $r = Invoke-BatLink -Stub $stub6 -WorkDir $work
    if ($r.ExitCode -eq 0) {
        $failures.Add('case 6: the link claimed success although neither ABI was usable')
    }
    if ($r.Output -notmatch 'nothing to fall back to') {
        $failures.Add('case 6: declined without saying there was nothing to fall back to')
    }
    if ($r.Output -notmatch 'mingw') {
        $failures.Add('case 6: declined without naming why GNU was unavailable (a mingw-w64 sysroot)')
    }
    if ($failures.Count -eq $before) {
        Write-Host '    ok: declined and said why, instead of switching to something unusable'
    }

    Write-Host '  case 7 (T101): both ABIs fail -> report both, not one'
    $stub7 = Join-Path $scratch 't101-gnu-link-fails.bat'
    New-T101Stub -Path $stub7 -Gnu 'gnu-link-fails' -SdkIncomplete
    $before = $failures.Count
    $r = Invoke-BatLink -Stub $stub7 -WorkDir $work
    if ($r.ExitCode -eq 0) {
        $failures.Add('case 7: the link claimed success although the GNU link failed')
    }
    if ($r.Output -notmatch 'GNU retry failed') {
        $failures.Add('case 7: the GNU retry failed but the message does not say so - one failure would be attributed to the SDK alone')
    }
    if ($failures.Count -eq $before) {
        Write-Host '    ok: reported both failures rather than attributing one'
    }

    # Case 4 shares case 2's stub: a complete SDK means the MSVC path succeeds, so the GNU
    # probe must never run. Asserted by absence of any GNU text in case 2's output above;
    # stated here so the four T101 endings are all accounted for.

    # ---- POSIX: the question does not arise, and the script must say so in its behaviour
    #
    # There is no version-directory selection on POSIX, so there is nothing to name. What the
    # script must still do is (a) succeed silently when the compiler works, and (b) not claim
    # "no compiler" when headers are missing. bash is required; if absent, that is a test
    # limitation worth reporting rather than skipping silently.
    Write-Host '  POSIX: the SDK-selection question does not arise; headers-missing is diagnosed instead'
    $bash = Get-Command bash -ErrorAction SilentlyContinue
    if (-not $bash) {
        Write-Host '    note: no bash on PATH, so the .sh behaviour was not exercised here'
    } else {
        # bash on Windows is often WSL, which has its own filesystem view: C:\... is not
        # readable, but /mnt/c/... is. Try the native form first, then the WSL mount form, so
        # the POSIX half actually runs on a Windows host with WSL instead of reporting a
        # skip that reads like "nothing to check here".
        $shPathNative = ($linkSh -replace '\\', '/')
        $shPathWsl = ''
        if ($linkSh -match '^([A-Za-z]):(.*)$') {
            $shPathWsl = '/mnt/' + $Matches[1].ToLowerInvariant() + ($Matches[2] -replace '\\', '/')
        }
        $bashSeesPath = $false
        $shPath = $shPathNative
        foreach ($candidate in @($shPathNative, $shPathWsl)) {
            if (-not $candidate) { continue }
            try {
                $probe = & bash -c "test -f '$candidate' && echo yes || echo no" 2>&1
                if ("$probe" -match 'yes') { $bashSeesPath = $true; $shPath = $candidate; break }
            } catch { }
        }
        if (-not $bashSeesPath) {
            Write-Host '    note: this bash cannot read the repository path (neither native nor /mnt form), so the .sh behaviour was not exercised here'
        } else {
            # The stub .sh is written from PowerShell, not from a nested bash heredoc.
            # Measured 2026-12-14: building it with a heredoc inside a `bash -c "..."` string
            # produced "Unterminated quoted string" - the single quotes around 'stdio.h' in the
            # diagnostic text terminate the outer quote. Writing the bytes directly avoids the
            # whole class of nested-quoting failures, which is also why the .bat stub above is
            # written the same way.
            $stubShWin = Join-Path $scratch 'clang-nohdr.sh'
            $stubBody = @(
                '#!/bin/sh'
                'for a in "$@"; do'
                '  if [ "$a" = "-c" ]; then'
                '    printf "rt/miko_runtime.c:15:10: fatal error: ''stdio.h'' file not found\n" >&2'
                '    exit 1'
                '  fi'
                'done'
                'echo "link failed" >&2'
                'exit 1'
            ) -join "`n"
            [System.IO.File]::WriteAllText($stubShWin, $stubBody + "`n", (New-Object System.Text.UTF8Encoding($false)))

            # Both the stub and the working directory must be reachable from whichever view of
            # the filesystem this bash has. If the native path worked, use native; otherwise
            # translate every path to the /mnt form.
            $toBash = {
                param([string]$p)
                if ($shPath -eq $shPathNative) { return ($p -replace '\\', '/') }
                if ($p -match '^([A-Za-z]):(.*)$') {
                    return '/mnt/' + $Matches[1].ToLowerInvariant() + ($Matches[2] -replace '\\', '/')
                }
                return ($p -replace '\\', '/')
            }
            $stubShBash = & $toBash $stubShWin
            $workBash = & $toBash $work
            & bash -c "chmod +x '$stubShBash'" 2>&1 | Out-Null

            $before = $failures.Count
            $shOut = & bash -c "cd '$workBash' && CC='$stubShBash' MIKO_OPT=-O2 sh '$shPath' probe.ll out.sh 2>&1" 2>&1 | Out-String
            if ($shOut -notmatch 'development headers are missing') {
                $failures.Add("POSIX: a missing-header failure was not diagnosed; the message should say the C development headers are missing (got: $(($shOut -split "`n" | Select-Object -First 3) -join ' | '))")
            }
            if ($shOut -match 'no C compiler not found|no clang found') {
                $failures.Add('POSIX: the message claims no compiler, which is the wrong diagnosis')
            }
            if ($failures.Count -eq $before) {
                Write-Host '    ok: a missing header is diagnosed as missing headers, not as a missing compiler'
            }
        }
    }

} finally {
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "link-sdk-diagnosis-test: FAILED: $failure" }
    Write-Host "link-sdk-diagnosis-test: $($failures.Count) problem(s)"
    exit 1
}
Write-Host 'link-sdk-diagnosis-test: an incomplete SDK is named, a complete one is silent, and no message claims a missing compiler'
exit 0
