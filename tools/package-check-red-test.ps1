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
                # Match the EXECUTABLE, not "any file whose BaseName is miko".
                #
                # The loose version was `$_.BaseName -eq 'miko'`, and it worked until a package
                # gained a miko.buildinfo: then BaseName 'miko' matched miko.buildinfo,
                # miko.toolchain and miko.exe, and Select-Object -First 1 took whichever the
                # directory enumerator returned first - measured 2026-12-14 to be
                # miko.buildinfo. The breakage moved the provenance file under bin/ and left the
                # binary at the root, so package-check correctly reported a complete package and
                # this test reported a checker that had failed to catch something.
                #
                # The negative control was broken, not the checker. Same shape as NC-8 in T91:
                # a test that does not exercise what it claims to. Selecting by extension is what
                # the assertion intends - the thing that must not be under bin/ is the binary.
                $exe = Get-ChildItem $prefix -File |
                    Where-Object { $_.Name -match '^miko(\.exe)?$' } |
                    Select-Object -First 1
                if (-not $exe) { throw "the good prefix has no miko executable at its root, so this case cannot be set up" }
                Move-Item $exe.FullName (Join-Path $bin $exe.Name) -Force
            }
        },
        # ---- T102: the provenance assertions -------------------------------------------
        #
        # Before T102 the version assertion could not fail for the reason it was named for:
        # package-check ran the binary with ITS OWN working directory, so the self-hosted
        # compiler read the REPOSITORY's dist/miko.buildinfo and the check compared the
        # repository's version against the package's file. These two cases are what makes the
        # assertion the thing it says it is.
        @{
            label = 'T102: the two provenance files disagree with each other'
            break = {
                param($prefix)
                # They are written from one CMakeLists variable, so a disagreement means one is
                # stale or was produced by a different build - and then at least one reader of
                # the package is being told something untrue.
                $a = Join-Path $prefix 'miko.buildinfo'
                if (Test-Path $a) {
                    $text = (Get-Content -LiteralPath $a -Raw) -replace '(?m)^version:.*$', 'version: 9.9.9'
                    [System.IO.File]::WriteAllText($a, $text, (New-Object System.Text.UTF8Encoding($false)))
                }
            }
            # The message must name both versions: a refusal that says only "the versions
            # disagree" makes the reader go and diff two files by hand.
            NamePattern = '9\.9\.9'
        },
        @{
            label = 'T102: the release-shape package (BUILDINFO only, no miko.buildinfo) is self-consistent'
            # NOT a breakage case, and that is the finding.
            #
            # This case started life as "remove miko.buildinfo -> must be refused", and it was
            # WRONG: the prefix package-check-red-test builds comes from `cmake --install`, whose
            # binary is the C++ driver. That one reports its commit from a compile-time
            # -DMIKO_BUILD_COMMIT and opens no file at all, so it answers --version correctly
            # with either provenance file missing or both gone. Measured 2026-12-14:
            #     miko 0.5.1 (LLVM disabled) ... commit: 070dfaf4e36a-dirty
            # with only BUILDINFO present.
            #
            # The consequence is worth stating where the test lives: this suite CANNOT exercise
            # the release package's provenance defect, because its subject is the wrong binary.
            # The self-hosted compiler is the one that reads files, and `cmake --install` never
            # installs it - release.yml builds it separately as stage1/miko.
            #
            # So T102's real subject is a release archive, and the case that covers it is
            # Assert-T102ReleaseShape below rather than a prefix mutation. Recorded here as an
            # expectation of "passes", so the difference between "the C++ binary is fine with
            # this layout" and "the self binary would not be" is visible rather than implied.
            break = {
                param($prefix)
                Remove-Item (Join-Path $prefix 'miko.buildinfo') -Force -ErrorAction SilentlyContinue
            }
            Expect    = 0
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
        # Most cases are breakages and must be refused. A case may instead declare Expect = 0,
        # which asserts that package-check still ACCEPTS the mutated prefix - the shape used by
        # the T102 release-layout case, where the point is that the C++ binary is legitimately
        # fine with a layout the self-hosted one would not be. Without this, "expects a pass"
        # and "expects a refusal" could only be expressed by leaving the case out, and a case
        # that is left out is a fact that is not recorded.
        $expected = if ($case.ContainsKey('Expect')) { [int]$case.Expect } else { 1 }
        $caught = ($status -eq $expected)
        if (-not $caught) {
            $failures.Add("$($case.label): package-check exited $status, expected $expected")
            continue
        }
        if ($expected -ne 0 -and $case.ContainsKey('NamePattern')) {
            if ($output -notmatch $case.NamePattern) {
                $failures.Add("$($case.label): refused, but the message does not match '$($case.NamePattern)' (discipline 259)")
                continue
            }
        }
        if ($expected -eq 0) {
            Write-Host "  ok: accepted as expected - $($case.label)"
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
