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

function Get-MikoLlvmSearchDirs {
    <#
    .SYNOPSIS
    Directories that may hold LLVM tools, most specific first.

    The configured toolchain comes before PATH on purpose. A dwarfdump from a
    different LLVM major than the clang that produced the artifact will happily read
    it and return a confident wrong answer, and PATH is the least controlled place to
    find one. Nothing here searches the filesystem broadly: every entry is derived
    from something the caller can point at - an environment variable, the CMake
    cache, or the clang the link step will actually use.

    Reported with the reason it was included, because "not found" is useless without
    "and here is everywhere I looked".
    #>
    param([Parameter(Mandatory)][string]$RepoRoot)

    $result = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    $push = {
        param([string]$Dir, [string]$Via)
        if ([string]::IsNullOrWhiteSpace($Dir)) { return }
        $key = $Dir.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { return }
        $seen[$key] = $true
        $result.Add([pscustomobject]@{ Dir = $Dir; Via = $Via })
    }

    if ($env:MIKO_LLVM_DIR) {
        & $push $env:MIKO_LLVM_DIR 'MIKO_LLVM_DIR'
        & $push (Join-Path $env:MIKO_LLVM_DIR 'bin') 'MIKO_LLVM_DIR/bin'
    }

    # LLVM_DIR is what CMake was configured with; it names lib/cmake/llvm, so the
    # tools sit two levels up in bin. Read from the environment first, then from the
    # build tree, so a machine that was configured once keeps working without the
    # variable being exported in every shell.
    $llvmDir = $env:LLVM_DIR
    $llvmVia = 'LLVM_DIR'
    if (-not $llvmDir) {
        foreach ($cache in @('build-vs-llvm', 'build')) {
            $cachePath = Join-Path $RepoRoot (Join-Path $cache 'CMakeCache.txt')
            if (-not (Test-Path $cachePath)) { continue }
            $hit = Select-String -Path $cachePath -Pattern '^LLVM_DIR:[^=]*=(.+)$' | Select-Object -First 1
            if ($hit) {
                $llvmDir = $hit.Matches[0].Groups[1].Value.Trim()
                $llvmVia = "CMake cache ($cache)"
                break
            }
        }
    }
    if ($llvmDir) {
        $root = ($llvmDir -replace '[\\/]+', '/') -replace '/+lib/cmake/llvm/?$', ''
        & $push (Join-Path $root 'bin') "$llvmVia -> bin"
        & $push $root $llvmVia
    }

    # The clang that links the artifact is the authority on which LLVM major is in
    # use, so its own directory is a candidate before PATH is.
    $linkClang = Get-LinkScriptClang -RepoRoot $RepoRoot
    if ($linkClang.Clang) { & $push (Split-Path -Parent $linkClang.Clang) 'the clang the link step uses' }

    return $result
}

function Resolve-MikoDwarfDump {
    <#
    .SYNOPSIS
    Find a usable llvm-dwarfdump, or explain every place that was searched.

    Also validates the major version against the expected one. This is not
    decoration: reading 22.x output with a 23.x dwarfdump can succeed and mislead,
    and a version gate that lives only in a wiki page is not a gate.

    Returns Path='' when nothing usable was found, with Searched holding one line per
    location examined. The caller turns that into EX_CONFIG rather than a pass.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$Explicit = '',
        [int]$ExpectedMajor = 0
    )

    $searched = New-Object System.Collections.Generic.List[string]
    $exeSuffixLocal = Get-MikoExeSuffix
    $names = @("llvm-dwarfdump$exeSuffixLocal")
    if ($exeSuffixLocal -ne '') { $names += 'llvm-dwarfdump' } else { $names += 'llvm-dwarfdump.exe' }

    # Every existing candidate is collected, then the one whose major matches is
    # preferred. Stopping at the first file that exists would be wrong in a way that
    # costs the reader real time: a machine can easily have a 23.x first on PATH and
    # the pinned 22.x in the configured directory, and the useful answer there is
    # "use the other one", not "version mismatch".
    $candidates = New-Object System.Collections.Generic.List[object]
    $addCandidate = {
        param([string]$Path, [string]$Via)
        if ([string]::IsNullOrWhiteSpace($Path)) { return }
        if (-not (Test-Path $Path)) { return }
        $full = (Resolve-Path $Path).Path
        foreach ($existing in $candidates) { if ($existing.Path -eq $full) { return } }
        $candidates.Add([pscustomobject]@{ Path = $full; Via = $Via })
    }

    # A configured source that does not resolve is an error, not a hint to go looking
    # elsewhere. Naming a tool is how CI pins one specific build, so a typo or a file
    # that moved must shout: silently substituting whatever else the search finds is
    # precisely the failure this resolver exists to stop. The error is recorded rather
    # than thrown, and the search still runs, so the report can say both what was
    # asked for and what would have been picked instead.
    $configErrors = New-Object System.Collections.Generic.List[string]

    # 1. An explicit path is a statement of intent and is tried first, but it is not
    #    exempt from the version check, and it does not stop the search.
    if ($Explicit) {
        $searched.Add("explicit -DwarfDump: $Explicit")
        if (Test-Path $Explicit) {
            & $addCandidate $Explicit 'explicit -DwarfDump'
        } else {
            $configErrors.Add("the path you named does not exist: $Explicit")
        }
    }

    # 2. Environment override, for machines where the tool lives somewhere unusual.
    #    Checked as strictly as the explicit path: an environment variable is easier to
    #    leave stale in CI than a command line, and nobody reads it in the log.
    if ($env:MIKO_DWARFDUMP) {
        $searched.Add("MIKO_DWARFDUMP: $env:MIKO_DWARFDUMP")
        if (Test-Path $env:MIKO_DWARFDUMP) {
            & $addCandidate $env:MIKO_DWARFDUMP 'MIKO_DWARFDUMP'
        } else {
            $configErrors.Add("MIKO_DWARFDUMP names a path that does not exist: $($env:MIKO_DWARFDUMP)")
        }
    }

    # 3. The configured LLVM directories, most specific first.
    foreach ($entry in (Get-MikoLlvmSearchDirs -RepoRoot $RepoRoot)) {
        foreach ($name in $names) {
            $candidate = Join-Path $entry.Dir $name
            $label = "$candidate ($($entry.Via))"
            if ($searched -notcontains $label) { $searched.Add($label) }
            & $addCandidate $candidate $entry.Via
        }
    }

    # 4. PATH. Reported as a count plus any directory that actually held the tool:
    #    dumping every entry of a developer PATH buries the part a reader can act on,
    #    and the LLVM directories above are the actionable ones.
    foreach ($name in @('llvm-dwarfdump', 'llvm-dwarfdump.exe')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd) { & $addCandidate $cmd.Source 'PATH' }
    }
    $pathEntries = @($env:PATH -split [IO.Path]::PathSeparator | Where-Object { $_ })
    $pathHits = 0
    foreach ($dir in $pathEntries) {
        foreach ($name in $names) {
            if (Test-Path (Join-Path $dir $name)) { $pathHits++; break }
        }
    }
    if ($pathHits -gt 0) {
        $searched.Add("PATH: $pathHits of $($pathEntries.Count) directories hold a copy")
    } else {
        $searched.Add("PATH: $($pathEntries.Count) directories scanned, none held llvm-dwarfdump")
    }

    # 5. The usual install roots, named so the report shows them even when absent.
    $roots = @()
    if ($env:OS -eq 'Windows_NT') {
        $roots += 'C:/Program Files/LLVM/bin'
        if ($env:ProgramFiles) { $roots += (Join-Path $env:ProgramFiles 'LLVM/bin') }
    } else {
        $roots += '/usr/bin', '/usr/local/bin', '/opt/homebrew/opt/llvm/bin', '/usr/lib/llvm-22/bin', '/usr/lib/llvm-21/bin'
    }
    $rootSeen = @{}
    foreach ($root in $roots) {
        $rootKey = ($root -replace '[\\/]+', '/').ToLowerInvariant()
        if ($rootSeen.ContainsKey($rootKey)) { continue }
        $rootSeen[$rootKey] = $true
        foreach ($name in $names) {
            $candidate = Join-Path $root $name
            $searched.Add("$candidate (common install root)")
            & $addCandidate $candidate 'common install root'
        }
    }

    # Version is read for every candidate before any of them is trusted with a
    # comparison.
    foreach ($candidate in $candidates) {
        $candidate | Add-Member -NotePropertyName Version -NotePropertyValue '' -Force
        $candidate | Add-Member -NotePropertyName Major -NotePropertyValue 0 -Force
        try {
            $out = (& $candidate.Path --version 2>&1 | Out-String)
            if ($out -match '(?i)LLVM version\s+(\d+(?:\.\d+)*)') {
                $candidate.Version = $Matches[1]
            } elseif ($out -match '(?i)version\s+(\d+(?:\.\d+)*)') {
                $candidate.Version = $Matches[1]
            }
            if ($candidate.Version) { $candidate.Major = [int]($candidate.Version -split '\.')[0] }
        } catch {
            $candidate.Version = ''
        }
    }

    # Selection. An explicit path wins outright when it exists: naming a tool is a
    # statement about which one to use, and silently substituting a different build
    # would make -DwarfDump mean "a hint, unless I disagree". It is still version
    # checked, so pointing it at the wrong major fails loudly with the reason.
    #
    # For the automatic search the opposite rule applies: prefer the candidate whose
    # major matches, because a machine can carry several LLVM installs and the useful
    # answer is to use the right one rather than to report that the first one found
    # was wrong.
    $explicitCandidate = $null
    if ($Explicit) { $explicitCandidate = $candidates | Where-Object { $_.Via -eq 'explicit -DwarfDump' } | Select-Object -First 1 }

    $chosen = $null
    if ($explicitCandidate) {
        $chosen = $explicitCandidate
    } elseif ($ExpectedMajor -gt 0) {
        $chosen = $candidates | Where-Object { $_.Major -eq $ExpectedMajor } | Select-Object -First 1
    }
    # Nothing matched the expected major: keep the first readable one so the caller can
    # name what it found instead of only saying nothing worked.
    if (-not $chosen) { $chosen = $candidates | Select-Object -First 1 }

    $mismatch = ($chosen -and $ExpectedMajor -gt 0 -and $chosen.Major -gt 0 -and $chosen.Major -ne $ExpectedMajor)

    # One line per location. The same file can be reached from two directions (the
    # clang directory and a common install root, say), and repeating it reads as two
    # separate attempts that both failed.
    $uniqueSearched = New-Object System.Collections.Generic.List[string]
    $seenLine = @{}
    foreach ($line in $searched) {
        $key = ($line -replace '\s+\([^()]*\)$', '').Trim().ToLowerInvariant()
        if (-not $key.StartsWith('path:') -and -not $key.StartsWith('explicit') -and -not $key.StartsWith('miko_dwarfdump')) {
            if ($seenLine.ContainsKey($key)) { continue }
            $seenLine[$key] = $true
        }
        $uniqueSearched.Add($line)
    }

    return [pscustomobject]@{
        Path          = if ($chosen) { $chosen.Path } else { '' }
        Via           = if ($chosen) { $chosen.Via } else { '' }
        Version       = if ($chosen) { $chosen.Version } else { '' }
        Major         = if ($chosen) { $chosen.Major } else { 0 }
        ExpectedMajor = $ExpectedMajor
        Mismatch      = $mismatch
        Candidates    = $candidates
        ConfigErrors  = $configErrors
        Searched      = $uniqueSearched
    }
}

function New-MikoProcessStartInfo {    <#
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
        # DANGEROUS. THIS TURNS OFF THE ONLY DETECTOR, SO YOU GET A CONFIDENT READING IN A BROKEN
        # ENVIRONMENT INSTEAD OF A REFUSAL.
        #
        # The control probe - compile one trivial program through the real lineage and watch it
        # succeed - is the only thing that distinguishes "the environment was prepared" from "the
        # environment was reported as prepared". Everything else here is configuration checking:
        # it can say VcvarsPath is set and TMP is writable while clang still cannot find stdio.h.
        #
        # The one legitimate use is a caller that is about to *create* the compiler (the rebuild
        # path): the probe needs a working compiler to drive, so demanding one there would deadlock
        # the recovery with its own diagnosis. Everything except the probe still runs, so a missing
        # SDK or clang is still reported before any work starts.
        #
        # The second legitimate use is a caller that never enters the lineage at all: dwarfcheck
        # -IROnly compiles with --emit-ir and stops. Probing clang-and-linker there demanded
        # machinery the mode does not use, and the Windows verify jobs died in exit 78 before
        # reaching the IR assertions they exist to make.
        #
        # Any other caller wants the probe. A runner about to *use* the compiler especially wants
        # it: run-in-vs-env.ps1 passed this switch for a while, and as a result it ran harnesses
        # under a broken environment and reported their failures as harness defects. Nothing
        # looked wrong - the wrapper printed a readiness report and proceeded.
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
        # Loud on purpose. A caller that reaches this line has just disabled the only check that
        # can tell a prepared environment from a described one, and the natural failure mode of
        # that mistake is not an error - it is a plausible reading.
        $evidence.Add('control: SKIPPED BY REQUEST - the environment was NOT proven; readiness here means "configuration looks right", not "compiling works"')
        Write-Warning ('Get-MikoEnv -SkipControl: the lineage control probe was skipped, so this verdict does not prove the C toolchain works. Anything measured under it can be an environment failure wearing the costume of a defect. Legitimate only when the caller is about to build the compiler.')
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
