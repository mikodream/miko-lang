# miko-ir.ps1 - validate emitted LLVM IR without trusting the compiler.
#
# The compiler writes <prefix>.ll and prints "success" whether or not that text is
# valid LLVM (compiler/main_ll.miko:2913-2947). Exiting 0 therefore says nothing
# about the module, and the harness must check the artifact itself.
#
# Why clang -c and not llvm-as:
#   - clang is already the consumer of this IR on every path that ships, so
#     validating with it is validating the first gate a user meets;
#   - llvm-as is absent from this machine (measured: `llvm-as MISSING`), and from
#     the gate's llvm-mingw-only Windows path, so requiring it would turn an
#     environment gap into a verdict;
#   - clang -c runs the LLVM verifier, which is what catches the real defect class
#     here (measured: "'%t50' defined with type 'double' but expected 'i64'" for
#     `sub i64 0, %t50`);
#   - clang -c needs no Windows SDK, so IR validity stays decidable even where
#     linking cannot run (measured: exit 0 without vcvars).
#
# The line between INVALID and ENV_UNREADY is drawn on evidence, not convenience:
# text that means clang never got as far as reading the module is an environment
# failure; anything else it says about this module is a verdict.

function Test-MikoIr {
    <#
    .SYNOPSIS
    Check one .ll file. Returns State VALID, INVALID or ENV_UNREADY.
    #>
    param(
        [Parameter(Mandatory)][string]$Ir,
        [string]$Clang = '',
        [Parameter(Mandatory)][string]$ScratchDir,
        [string]$WorkingDirectory = '',
        [int]$TimeoutMs = 120000,
        $EnvInjection = $null,
        [string[]]$EnvUnset = @()
    )

    if (-not (Test-Path $Ir)) {
        return [pscustomobject]@{ State = 'INVALID'; Kind = 'NO_IR'; Detail = "no IR at $Ir"; ObjectPath = '' }
    }
    # Absolute paths on both sides of the clang invocation: a relative IR path combined
    # with a relative scratch directory resolves against the wrong base, and clang then
    # reports "no such file or directory", which is indistinguishable from a real
    # defect if the caller is reading only the verdict.
    $Ir = (Resolve-Path $Ir).Path

    $clangPath = $Clang
    if (-not $clangPath) {
        $found = Get-Command clang -ErrorAction SilentlyContinue
        if ($found) { $clangPath = $found.Source }
    }
    if (-not $clangPath -or -not (Test-Path $clangPath)) {
        return [pscustomobject]@{ State = 'ENV_UNREADY'; Kind = 'NO_CLANG'; Detail = 'clang not available to validate IR' }
    }

    New-Item -ItemType Directory -Force -Path $ScratchDir | Out-Null
    $ScratchDir = (Resolve-Path $ScratchDir).Path
    $object = Join-Path $ScratchDir ([IO.Path]::GetFileNameWithoutExtension($Ir) + '.ircheck.o')
    Remove-Item $object -ErrorAction SilentlyContinue

    $result = Invoke-MikoCaptured -Exe $clangPath `
        -Arguments @('-c', $Ir, '-o', $object, '-Wno-override-module') `
        -WorkingDirectory $WorkingDirectory `
        -TimeoutMs $TimeoutMs -EnvInjection $EnvInjection -EnvUnset $EnvUnset

    if ($result.TimedOut) {
        return [pscustomobject]@{ State = 'INVALID'; Kind = 'TIMEOUT'; Detail = 'IR validation timed out'; ObjectPath = '' }
    }
    if ($result.StartFailed) {
        return [pscustomobject]@{ State = 'ENV_UNREADY'; Kind = 'NO_CLANG'; Detail = $result.Stderr; ObjectPath = '' }
    }

    if ($result.ExitCode -eq 0) {
        # The object is left in place: the C++ backend links it as the next step of
        # its pipeline, and recompiling the same IR to prove it valid a second time
        # would be a second chance to disagree with the first answer.
        return [pscustomobject]@{ State = 'VALID'; Kind = ''; Detail = ''; ObjectPath = $object }
    }

    $envKind = Get-MikoEnvFailureKind ($result.Stderr + "`n" + $result.Stdout)
    if ($envKind) {
        return [pscustomobject]@{ State = 'ENV_UNREADY'; Kind = $envKind; Detail = $result.Stderr.Trim(); ObjectPath = '' }
    }

    $lines = @($result.Stderr -split "`r?`n" | Where-Object { $_ -match 'error' } | Select-Object -First 3)
    $detail = if ($lines.Count -gt 0) { $lines -join ' | ' } else { $result.Stderr.Trim() }
    return [pscustomobject]@{ State = 'INVALID'; Kind = 'IR_INVALID'; Detail = $detail; ObjectPath = '' }
}

function Get-MikoIrValidator {
    <#
    .SYNOPSIS
    Report which validator is in use, for the harness's header line.
    #>
    param([string]$Clang = '')

    $clangPath = $Clang
    if (-not $clangPath) {
        $found = Get-Command clang -ErrorAction SilentlyContinue
        if ($found) { $clangPath = $found.Source }
    }
    $llvmAs = (Get-Command llvm-as -ErrorAction SilentlyContinue).Source
    return [pscustomobject]@{
        Clang  = $clangPath
        LlvmAs = $llvmAs
        Note   = 'clang -c (LLVM verifier); llvm-as is not required'
    }
}
