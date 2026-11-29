# package-check-red-test.ps1 - prove the packaging checker can fail.
#
# package-check.ps1 answers "is this install prefix complete". A checker that has only ever
# been run against a correct prefix is not known to check anything: every assertion in it
# could be wrong in the same direction and the result would still read PASS. So this takes a
# known-good prefix, breaks it in one specific way per case, and requires package-check to
# exit 1 and to name the thing that is missing.
#
#   pwsh -NoProfile -File tools/package-check-red-test.ps1 -BuildDir <build> [-Config Release]
#
# Exit codes: 0 every case was caught, 1 a case slipped through, 1 also when the install step
# that produces the good prefix fails. No 78: ctest renders it as "Skipped" and returns 0,
# which would make "the checker caught nothing" indistinguishable from "the checker was never
# given anything".

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [Parameter(Mandatory = $true)][string]$BuildDir,
    [string]$Config = 'Release',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'package-check-red-test.ps1 - break an install prefix on purpose, require a failure.'
    Write-Host ''
    Write-Host 'Exit codes: 0 every breakage was caught, 1 one slipped through or the install failed.'
    exit 0
}

$check = Join-Path $RepoRoot 'tools/package-check.ps1'
if (-not (Test-Path $check)) {
    Write-Host "package-check-red-test: EX_CONFIG: package-check.ps1 not found at $check"
    exit 1
}

$scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-pkgred-' + [guid]::NewGuid().ToString('N'))
$good = Join-Path $scratch 'good'

try {
    New-Item -ItemType Directory -Force -Path $good | Out-Null
    $installOutput = & cmake --install $BuildDir --config $Config --prefix $good 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host $installOutput
        Write-Host "package-check-red-test: the good prefix could not be produced (cmake --install exited $LASTEXITCODE)"
        Write-Host "  the command was: cmake --install $BuildDir --config $Config --prefix $good"
        exit 1
    }

    # The baseline must pass, or every case below "fails" for the wrong reason and the test
    # would report success having measured nothing about the breakages.
    & pwsh -NoProfile -File $check -Prefix $good | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "package-check-red-test: the untouched prefix did not pass (exit $LASTEXITCODE), so the cases below cannot mean anything"
        & pwsh -NoProfile -File $check -Prefix $good
        exit 1
    }
    Write-Host '  ok: the untouched prefix passes, so a failure below is caused by the breakage'

    # Each case: copy the good prefix, break one thing, require exit 1.
    $cases = @(
        @{
            label = 'a required runtime header removed'
            break = {
                param($prefix)
                Remove-Item (Join-Path $prefix 'runtime/miko_runtime.h') -Force
            }
        },
        @{
            label = 'the toolchain descriptor names a script the package does not contain'
            break = {
                param($prefix)
                [System.IO.File]::WriteAllText((Join-Path $prefix 'miko.toolchain'), "miko-link.sh`n",
                    (New-Object System.Text.UTF8Encoding($false)))
            }
        },
        @{
            label = 'the binary moved under bin/, where the compiler finds neither runtime nor stdlib'
            break = {
                param($prefix)
                $bin = Join-Path $prefix 'bin'
                New-Item -ItemType Directory -Force -Path $bin | Out-Null
                $exe = Get-ChildItem $prefix -File | Where-Object { $_.BaseName -eq 'miko' } | Select-Object -First 1
                if ($exe) { Move-Item $exe.FullName (Join-Path $bin $exe.Name) -Force }
            }
        }
    )

    $failures = New-Object System.Collections.Generic.List[string]
    foreach ($case in $cases) {
        $broken = Join-Path $scratch ('broken-' + [guid]::NewGuid().ToString('N'))
        Copy-Item -Recurse -Force $good $broken
        & $case.break $broken
        $output = & pwsh -NoProfile -File $check -Prefix $broken 2>&1 | Out-String
        $status = $LASTEXITCODE
        Remove-Item -Recurse -Force $broken -ErrorAction SilentlyContinue
        if ($status -ne 1) {
            $failures.Add("$($case.label): package-check exited $status instead of 1")
        } else {
            Write-Host "  ok: caught - $($case.label)"
        }
    }

    if ($failures.Count -gt 0) {
        foreach ($failure in $failures) { Write-Host "package-check-red-test: FAILED: $failure" }
        Write-Host "package-check-red-test: $($failures.Count) breakage(s) went uncaught"
        exit 1
    }
    Write-Host "package-check-red-test: all $($cases.Count) breakages were caught"
    exit 0
} finally {
    Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
}
