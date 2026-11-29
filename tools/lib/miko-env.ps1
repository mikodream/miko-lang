# miko-env.ps1 - environment discovery and bootstrap for the miko harnesses.
#
# Why this file exists
# -------------------
# The harnesses spawn the compiler, and the compiler spawns clang through
# system(): pwsh -> miko -> system() -> cmd -> miko-link.bat -> clang. Whether that
# works is not decidable by running clang from the shell, and this was measured
# rather than assumed. On the Windows development machine, clang 22.1.8:
#
#   vcvars64  TMP            result
#   no        default        fatal error: 'stdio.h' file not found
#   yes       default        clang: error: unable to make temporary file: permission denied
#   no        workspace      fatal error: 'stdio.h' file not found
#   yes       workspace      success
#
# The second row is the one that matters: with the SDK in place, clang called
# *directly* from a shell links fine, and the same clang called through the
# compiler's system() still fails on its temporary file. A probe that runs clang
# itself therefore proves nothing about the lineage the harness actually uses.
# So the gate is a positive control that runs the real lineage: compile a program
# with the shipped compiler and run the binary it produces.
#
# Two further rules follow from the same measurements:
#   - TMP is redirected into the checkout (out/tmp-env), never inherited. The
#     inherited value is a property of the machine and cannot be predicted.
#   - Nothing here mutates the caller's environment. Get-MikoEnv returns the
#     variables to inject; the caller hands them to each child process. A harness
#     that silently rewrites the user's shell is the same class of lie as an
#     instrument that reports the wrong verdict.

# Variables that define the SDK and CRT a compiler sees. Removed wholesale by
# -EnvMode off so that "no environment" is reproducible even when the parent shell
# happens to be a Visual Studio developer prompt.
$script:MikoEnvSdkKeys = @(
    'INCLUDE', 'LIB', 'LIBPATH', 'TMP', 'TEMP',
    'VSINSTALLDIR', 'VCINSTALLDIR', 'VCToolsInstallDir', 'VCToolsVersion',
    'WindowsSdkDir', 'WindowsSDKVersion', 'UCRTVersion', 'UniversalCRTSdkDir',
    'VSCMD_ARG_HOST_ARCH', 'VSCMD_ARG_TGT_ARCH', 'VSCMD_ARG_VCVARS_VER',
    'VSCMD_START_DIR', 'VSCMD_VER', 'ExtensionSdkDir'
)

function Get-MikoExeSuffix {
    if ($env:OS -eq 'Windows_NT') { return '.exe' }
    return ''
}

function Resolve-MikoExecutable {
    <#
    .SYNOPSIS
    Resolve a compiler binary, or return $null.

    Returning $null rather than throwing is deliberate: a missing compiler is
    ENV_UNREADY, and a harness that throws turns an environment gap into a script
    exception, which is unreadable in CI and indistinguishable from a harness bug.
    #>
    param(
        [string]$Explicit = '',
        [string[]]$Candidates = @()
    )
    if ($Explicit) {
        if (Test-Path $Explicit) { return (Resolve-Path $Explicit).Path }
        return $null
    }
    foreach ($candidate in $Candidates) {
        if ($candidate -and (Test-Path $candidate)) { return (Resolve-Path $candidate).Path }
    }
    return $null
}

function Find-Vcvars64 {
    <#
    .SYNOPSIS
    Locate vcvars64.bat. Returns '' when there is none.

    Discovery order: explicit path, MIKO_VCVARS, vswhere (with the C++ tools
    component required, then any install), then a bounded glob. No generator
    version is hard-coded: the gate once named "Visual Studio 17 2022" and died
    the week the runner image moved to 18.
    #>
    param([string]$Explicit = '')

    if ($Explicit) {
        if (Test-Path $Explicit) { return (Resolve-Path $Explicit).Path }
        return ''
    }
    if ($env:MIKO_VCVARS -and (Test-Path $env:MIKO_VCVARS)) {
        return (Resolve-Path $env:MIKO_VCVARS).Path
    }

    $vswhereCandidates = @()
    if (${env:ProgramFiles(x86)}) { $vswhereCandidates += (Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe') }
    if ($env:ProgramFiles) { $vswhereCandidates += (Join-Path $env:ProgramFiles 'Microsoft Visual Studio/Installer/vswhere.exe') }
    $vswhere = $vswhereCandidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

    if ($vswhere) {
        $roots = @()
        $roots += & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null
        $roots += & $vswhere -latest -products * -property installationPath 2>$null
        foreach ($root in $roots) {
            if (-not $root) { continue }
            $bat = Join-Path $root.Trim() 'VC/Auxiliary/Build/vcvars64.bat'
            if (Test-Path $bat) { return (Resolve-Path $bat).Path }
        }
    }

    foreach ($base in @("$env:ProgramFiles/Microsoft Visual Studio", "${env:ProgramFiles(x86)}/Microsoft Visual Studio")) {
        if (-not $base -or -not (Test-Path $base)) { continue }
        $hit = Get-ChildItem -Path $base -Recurse -Filter 'vcvars64.bat' -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '[\\/]VC[\\/]Auxiliary[\\/]Build[\\/]vcvars64\.bat$' } |
            Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return ''
}

function Read-VcvarsEnvironment {
    <#
    .SYNOPSIS
    Run vcvars64.bat and read back the variables it set.

    vcvars64.bat sets its variables in the cmd process that ran it, so they have to
    be captured with `set` and merged into the child environment by hand. A wrapper
    .bat is written to the scratch directory instead of passing a quoted command
    through `cmd /c`: nested quoting is where the first attempt at this broke, and
    a probe that mis-quotes reports a permission failure that is really a syntax
    error.
    #>
    param(
        [Parameter(Mandatory)][string]$VcvarsPath,
        [Parameter(Mandatory)][string]$ScratchDir,
        [int]$TimeoutMs = 120000
    )

    $wrapper = Join-Path $ScratchDir 'miko-vcvars-probe.bat'
    $content = @(
        '@echo off',
        ('call "{0}" >nul 2>&1' -f $VcvarsPath),
        'if errorlevel 1 exit /b 1',
        'set'
    ) -join "`r`n"
    Set-Content -Path $wrapper -Value $content -Encoding ascii

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = if ($env:COMSPEC) { $env:COMSPEC } else { 'cmd.exe' }
    [void]$psi.ArgumentList.Add('/c')
    [void]$psi.ArgumentList.Add($wrapper)
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $ScratchDir

    $process = [System.Diagnostics.Process]::Start($psi)
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMs)) {
        try { $process.Kill($true) } catch { }
        return @{ Ok = $false; Variables = @{}; Detail = 'vcvars64.bat timed out' }
    }
    $process.WaitForExit()
    $out = $outTask.GetAwaiter().GetResult()
    $err = $errTask.GetAwaiter().GetResult()

    if ($process.ExitCode -ne 0) {
        return @{ Ok = $false; Variables = @{}; Detail = ("vcvars64.bat exited " + $process.ExitCode + ' ' + $err.Trim()) }
    }

    $variables = @{}
    foreach ($line in ($out -split "`r?`n")) {
        if (-not $line) { continue }
        $eq = $line.IndexOf('=')
        if ($eq -le 0) { continue }
        $name = $line.Substring(0, $eq)
        $value = $line.Substring($eq + 1)
        # `set` with no argument also prints internal pseudo-variables that cannot
        # be assigned (they start with '='), and names are case-insensitive.
        if ($name.StartsWith('=')) { continue }
        $variables[$name] = $value
    }
    if (-not $variables.ContainsKey('INCLUDE')) {
        return @{ Ok = $false; Variables = @{}; Detail = 'vcvars64.bat produced no INCLUDE' }
    }
    return @{ Ok = $true; Variables = $variables; Detail = '' }
}

function Initialize-MikoTempDir {
    <#
    .SYNOPSIS
    Create a scratch TMP inside the checkout and prove it is writable.

    Inside the checkout on purpose: it is the one directory the whole process
    lineage can write to, and it is git-ignored. Returns '' when it cannot be
    used, which the caller turns into ENV_UNREADY(NO_TMP).
    #>
    param([Parameter(Mandatory)][string]$RepoRoot)

    $dir = Join-Path $RepoRoot 'out/tmp-env'
    try {
        New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
        $probe = Join-Path $dir ('writable-' + [guid]::NewGuid().ToString('N') + '.tmp')
        Set-Content -Path $probe -Value 'probe' -Encoding ascii -ErrorAction Stop
        Remove-Item $probe -Force -ErrorAction Stop
        return $dir
    } catch {
        return ''
    }
}

function Get-LinkScriptClang {
    <#
    .SYNOPSIS
    Report which clang the link script will select, and its version.

    This is a report, not a check. dist/miko-link.bat picks the first clang on PATH
    (or MIKO_CC when set) and validates neither its version nor its target support,
    so a machine with an incompatible clang looks exactly like a machine with a
    good one until something fails. Wiring a version gate here is T8; until then
    the harness records the answer so a failure can be attributed.
    #>
    param([Parameter(Mandatory)][string]$RepoRoot)

    $scriptPath = ''
    $recorded = ''
    foreach ($candidate in @('miko.toolchain', 'dist/miko.toolchain', 'build/miko.toolchain')) {
        $path = Join-Path $RepoRoot $candidate
        if (-not (Test-Path $path)) { continue }
        $first = (Get-Content $path -TotalCount 1 -ErrorAction SilentlyContinue)
        if ($first) {
            $recorded = $candidate
            $scriptPath = $first.Trim()
            break
        }
    }

    $clang = ''
    $via = ''
    if ($env:MIKO_CC -and (Test-Path $env:MIKO_CC)) {
        $clang = $env:MIKO_CC
        $via = 'MIKO_CC'
    } else {
        $found = Get-Command clang -ErrorAction SilentlyContinue
        if ($found) { $clang = $found.Source; $via = 'PATH' }
    }
    $version = ''
    if ($clang) {
        try { $version = (& $clang --version 2>&1 | Select-Object -First 1) } catch { $version = '' }
    }

    return [pscustomobject]@{
        ToolchainFile = $recorded
        LinkScript    = $scriptPath
        Clang         = $clang
        ClangVia      = $via
        ClangVersion  = $version
        VersionChecked = $false
    }
}

function New-MikoProcessStartInfo {
    <#
    .SYNOPSIS
    Build a ProcessStartInfo with the harness environment applied.

    Environment is injected per child rather than assigned to $env: so that two
    harnesses in one session cannot affect each other, and so -EnvMode off can
    remove inherited variables without permanently changing the user's shell.
    #>
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = '',
        $EnvInjection = $null,
        [string[]]$EnvUnset = @()
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.UseShellExecute = $false
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    foreach ($argument in $Arguments) { [void]$psi.ArgumentList.Add($argument) }

    foreach ($key in $EnvUnset) {
        if ($key -and $psi.Environment.ContainsKey($key)) { [void]$psi.Environment.Remove($key) }
    }
    if ($EnvInjection) {
        foreach ($key in $EnvInjection.Keys) { $psi.Environment[$key] = [string]$EnvInjection[$key] }
    }
    return $psi
}

function Invoke-MikoCaptured {
    <#
    .SYNOPSIS
    Run a process, capture both streams without deadlocking, bound the wait.

    Stdout and stderr are drained on background tasks: a program that never exits
    or floods output cannot deadlock the pump, and a hang is reported as a hang
    rather than inherited.
    #>
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = '',
        [string]$StdinFile = '',
        [int]$TimeoutMs = 60000,
        $EnvInjection = $null,
        [string[]]$EnvUnset = @()
    )

    $psi = New-MikoProcessStartInfo -Exe $Exe -Arguments $Arguments -WorkingDirectory $WorkingDirectory `
        -EnvInjection $EnvInjection -EnvUnset $EnvUnset

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    try {
        [void]$process.Start()
    } catch {
        return [pscustomobject]@{
            ExitCode = -2; Stdout = ''; Stderr = $_.Exception.Message
            TimedOut = $false; StartFailed = $true
        }
    }

    if ($StdinFile -and (Test-Path $StdinFile)) {
        $process.StandardInput.Write((Get-Content $StdinFile -Raw))
    }
    $process.StandardInput.Close()

    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()

    $exited = $process.WaitForExit($TimeoutMs)
    if (-not $exited) {
        try { $process.Kill($true) } catch { }
        return [pscustomobject]@{
            ExitCode = -1; Stdout = ''; Stderr = ''
            TimedOut = $true; StartFailed = $false
        }
    }
    $process.WaitForExit()

    return [pscustomobject]@{
        ExitCode    = $process.ExitCode
        Stdout      = $outTask.GetAwaiter().GetResult()
        Stderr      = $errTask.GetAwaiter().GetResult()
        TimedOut    = $false
        StartFailed = $false
    }
}

function Get-MikoEnv {
    <#
    .SYNOPSIS
    Decide whether the harness can run, and return what to inject into children.

    .PARAMETER Mode
    auto     bootstrap what can be bootstrapped (enter vcvars64, create a writable
             TMP), then prove the result with a positive control.
    require  diagnose only; never bootstrap. CI uses this so a failure is a
             property of the image, not of the harness's improvisation.
    off      strip the SDK/CRT variables so that "no environment" is reproducible
             on a machine that has one. This is how the ENV_UNREADY path is tested.

    .OUTPUTS
    Mode 'Ready' or 'Unready' plus Problems, each carrying a command that fixes it.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [ValidateSet('auto', 'require', 'off')][string]$Mode = 'auto',
        [string]$Vcvars = '',
        [string]$SelfCompiler = '',
        [string]$ControlCase = '',
        [int]$ProbeTimeoutMs = 180000,
        # Skip the lineage control probe. Only for callers that are about to *create*
        # the compiler (the rebuild path): the probe needs a working compiler to run,
        # so demanding one there would deadlock the recovery with its own diagnosis.
        # Everything except the probe still runs, so a missing SDK or clang is still
        # reported before any work starts.
        [switch]$SkipControl
    )

    $problems = New-Object System.Collections.Generic.List[object]
    $evidence = New-Object System.Collections.Generic.List[string]
    $injection = @{}
    $unset = @()
    $vcvarsPath = ''
    $tmpDir = ''
    $onWindows = ($env:OS -eq 'Windows_NT')
    $scratch = Join-Path $RepoRoot 'out/env-probe'
    New-Item -ItemType Directory -Force -Path $scratch | Out-Null

    # --- 1. environment stripping (off) ------------------------------------
    if ($Mode -eq 'off') {
        $unset = $script:MikoEnvSdkKeys
        $evidence.Add('mode=off: stripped ' + ($script:MikoEnvSdkKeys -join ', '))
    }

    # --- 2. SDK / developer environment -----------------------------------
    if ($onWindows -and $Mode -ne 'off') {
        $alreadyIn = ($env:INCLUDE -and ($env:INCLUDE -match 'ucrt|Windows Kits'))
        if ($alreadyIn) {
            $evidence.Add('vcvars: already inside a developer environment (INCLUDE present)')
        } else {
            if ($Mode -eq 'auto') {
                $vcvarsPath = Find-Vcvars64 -Explicit $Vcvars
                if ($vcvarsPath) {
                    $read = Read-VcvarsEnvironment -VcvarsPath $vcvarsPath -ScratchDir $scratch
                    if ($read.Ok) {
                        foreach ($key in $read.Variables.Keys) { $injection[$key] = $read.Variables[$key] }
                        $evidence.Add("vcvars: entered $vcvarsPath")
                    } else {
                        $problems.Add([pscustomobject]@{
                            Code    = 'NO_SDK'
                            Message = "vcvars64.bat could not be read back: $($read.Detail)"
                            Fix     = "pwsh -NoProfile -File tools/env-doctor.ps1 -Vcvars '<path to vcvars64.bat>'"
                        })
                    }
                } else {
                    $problems.Add([pscustomobject]@{
                        Code    = 'NO_SDK'
                        Message = 'no vcvars64.bat found, so clang has no Windows SDK include/library paths'
                        Fix     = 'Install the "Desktop development with C++" workload (VS Build Tools 2022 or newer), or pass -Vcvars <path>\vcvars64.bat, or set MIKO_VCVARS'
                    })
                }
            } else {
                # require: diagnose without bootstrapping.
                $found = Find-Vcvars64 -Explicit $Vcvars
                if (-not $found) {
                    $problems.Add([pscustomobject]@{
                        Code    = 'NO_SDK'
                        Message = '-EnvMode require and this shell is not a developer environment (no INCLUDE, no vcvars64.bat)'
                        Fix     = 'Run inside a VS developer prompt (or `cmd /c "call vcvars64.bat && pwsh ..."`), or use -EnvMode auto'
                    })
                } else {
                    $evidence.Add("vcvars: found $found but -EnvMode require does not enter it")
                }
            }
        }
    }

    # --- 3. writable temp directory --------------------------------------
    if ($Mode -ne 'off') {
        $tmpDir = Initialize-MikoTempDir -RepoRoot $RepoRoot
        if ($tmpDir) {
            $injection['TMP'] = $tmpDir
            $injection['TEMP'] = $tmpDir
            $evidence.Add("tmp: $tmpDir (created, writability verified)")
        } else {
            $problems.Add([pscustomobject]@{
                Code    = 'NO_TMP'
                Message = 'cannot create a writable scratch directory at out/tmp-env'
                Fix     = 'Check permissions on the checkout, then rerun: pwsh -NoProfile -File tools/env-doctor.ps1'
            })
        }
    }

    # --- 4. toolchain presence -------------------------------------------
    $clangCmd = Get-Command clang -ErrorAction SilentlyContinue
    if (-not $clangCmd) {
        $problems.Add([pscustomobject]@{
            Code    = 'NO_CLANG'
            Message = 'clang is not on PATH (needed to validate and link the emitted IR)'
            Fix     = 'Install LLVM 22.1.8 and put its bin directory on PATH'
        })
    }
    $runtimeSrc = Join-Path $RepoRoot 'runtime/miko_runtime.c'
    if (-not (Test-Path $runtimeSrc)) {
        $problems.Add([pscustomobject]@{
            Code    = 'NO_RUNTIME'
            Message = 'runtime/miko_runtime.c is missing'
            Fix     = 'Run from a complete checkout: git checkout -- runtime/miko_runtime.c'
        })
    }

    # --- 5. link-script clang attribution (report only, see T8) -----------
    $linkClang = Get-LinkScriptClang -RepoRoot $RepoRoot
    if ($linkClang.Clang) {
        $evidence.Add("link script clang: $($linkClang.Clang) via $($linkClang.ClangVia) ($($linkClang.ClangVersion))")
        $evidence.Add('link script clang: version and target support are NOT validated (T8)')
    } else {
        $evidence.Add('link script clang: none resolved; the compiler would fall back to a bare `clang`')
    }

    # --- 6. positive control through the real lineage ---------------------
    # Only run once the prerequisites are present: a control that fails because
    # clang is missing tells us nothing we do not already know, and labelling it
    # "the compiler is broken" would be the exact lie this task exists to remove.
    $lineage = [pscustomobject]@{ Ran = $false; Ok = $false; ExitCode = $null; Detail = ''; EnvKind = '' }
    if ($SkipControl) {
        $evidence.Add('control: skipped by request (the caller is about to build the compiler)')
    } elseif ($problems.Count -eq 0) {
        if (-not $SelfCompiler -or -not (Test-Path $SelfCompiler)) {
            $problems.Add([pscustomobject]@{
                Code    = 'NO_COMPILER'
                Message = 'the self-hosted compiler was not found'
                Fix     = 'Build it (tools/rebuild-stage0.ps1) or pass -SelfCompiler <path>'
            })
        } else {
            if (-not $ControlCase) {
                $ControlCase = Join-Path $RepoRoot 'tests/diff/01_hello.miko'
            }
            $probePrefix = Join-Path $scratch 'control'
            $exeSuffix = Get-MikoExeSuffix
            foreach ($ext in @('.ll', '.ast', '.sema', $exeSuffix)) {
                Remove-Item ($probePrefix + $ext) -ErrorAction SilentlyContinue
            }
            $compile = Invoke-MikoCaptured -Exe $SelfCompiler -Arguments @($ControlCase, $probePrefix) `
                -WorkingDirectory $RepoRoot -TimeoutMs $ProbeTimeoutMs `
                -EnvInjection $injection -EnvUnset $unset
            $probeBinary = $probePrefix + $exeSuffix
            $lineage.Ran = $true
            $lineage.ExitCode = $compile.ExitCode
            if ($compile.ExitCode -eq 0 -and (Test-Path $probeBinary)) {
                $run = Invoke-MikoCaptured -Exe $probeBinary -WorkingDirectory $RepoRoot `
                    -TimeoutMs $ProbeTimeoutMs -EnvInjection $injection -EnvUnset $unset
                $expectedPath = [IO.Path]::ChangeExtension($ControlCase, '.expected')
                $expected = ''
                if (Test-Path $expectedPath) {
                    $expected = ((Get-Content $expectedPath -Raw) -replace "`r`n", "`n").Trim()
                }
                $got = ($run.Stdout -replace "`r`n", "`n").Trim()
                if ($run.ExitCode -eq 0 -and ($expected -eq '' -or $got -eq $expected)) {
                    $lineage.Ok = $true
                    $evidence.Add('control: compiler -> clang -> binary -> run: ok')
                } else {
                    # The compiler ran and produced a binary, but behaviour is wrong:
                    # that is a defect, not an environment problem. Recorded, not
                    # converted into ENV_UNREADY (condition 8).
                    $lineage.Detail = "control binary ran with exit $($run.ExitCode), stdout [$got]"
                    $evidence.Add('control: ' + $lineage.Detail + ' -- treated as a compiler defect, not an environment gap')
                }
            } else {
                $envKind = Get-MikoEnvFailureKind ($compile.Stderr + "`n" + $compile.Stdout)
                $lineage.EnvKind = $envKind
                $lineage.Detail = (($compile.Stderr + "`n" + $compile.Stdout).Trim())
                if ($envKind) {
                    $problems.Add([pscustomobject]@{
                        Code    = $envKind
                        Message = "the compiler could not link its own output through the real lineage: $envKind"
                        Fix     = if ($envKind -eq 'NO_TMP') {
                            'Rerun with the harness-managed TMP (default) or set TMP to a writable directory inside the checkout'
                        } else {
                            'Enter the VS developer environment (vcvars64) or rerun with -EnvMode auto'
                        }
                    })
                    $evidence.Add("control: failed with $envKind")
                } else {
                    $evidence.Add('control: compile failed for a reason that is not environmental -- reported as a defect')
                }
            }
        }
    }

    # Not $Mode: PowerShell variable names are case-insensitive, so assigning the
    # verdict here would collide with the [ValidateSet('auto','require','off')]
    # parameter of the same name and fail at run time.
    $verdict = if ($problems.Count -eq 0) { 'Ready' } else { 'Unready' }
    return [pscustomobject]@{
        Mode          = $verdict
        EnvMode       = $Mode
        Problems      = $problems
        Env           = $injection
        EnvUnset      = $unset
        VcvarsPath    = $vcvarsPath
        TmpDir        = $tmpDir
        LinkScriptClang = $linkClang
        LineageControl  = $lineage
        Evidence      = $evidence
    }
}

function Write-MikoEnvReport {
    <#
    .SYNOPSIS
    Print what was discovered, and one runnable command per problem.
    #>
    param($Env, [string]$Prefix = 'env')

    foreach ($line in $Env.Evidence) { Write-Host ("{0}: {1}" -f $Prefix, $line) -ForegroundColor DarkGray }
    if ($Env.Mode -eq 'Ready') { return }
    foreach ($problem in $Env.Problems) {
        Write-Host ("{0}: ENV_UNREADY({1}): {2}" -f $Prefix, $problem.Code, $problem.Message) -ForegroundColor Yellow
        Write-Host ("{0}:   fix: {1}" -f $Prefix, $problem.Fix) -ForegroundColor Yellow
    }
}
