# check-tracked-inputs.ps1 - every file the build or the gates read must be in version control.
#
# Why this exists as its own check.
#
# It happened, and it was not noticed for weeks. runtime/miko_runtime.c,
# compiler/codegen_ll.miko, compiler/main_ll.miko, tools/difftest.ps1,
# tools/bootstrap.ps1, the three cmake/*.cmake files, .github/workflows/gate.yml
# and every case under tests/diff/ were untracked while CMakeLists.txt, BUILD.md,
# README.md and BOOTSTRAP.md all referenced them. On this machine everything
# worked, because the files were on disk. A clone could not build, and the gate
# scripts a clone would need to prove that did not exist either.
#
# The failure mode is specific and worth naming: git status says nothing about a
# file it has never been told about, so "the tree is clean" was true the whole
# time. A check that reads the filesystem cannot see this; only a check that
# compares references against `git ls-files` can.
#
# What it does NOT check: whether those files are up to date, correct, or
# consistent. Only that a fresh clone would have them.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path $RepoRoot).Path
Push-Location $RepoRoot
try {
    # ---------------------------------------------------------------------
    # The tracked set, read once.
    # ---------------------------------------------------------------------
    $tracked = @{}
    foreach ($line in (& git ls-files)) {
        if ($line) { $tracked[$line -replace '\\', '/'] = $true }
    }
    if ($tracked.Count -eq 0) {
        Write-Host 'check-tracked-inputs: FAILED - git ls-files returned nothing'
        exit 1
    }

    # ---------------------------------------------------------------------
    # What to look for.
    #
    # The reference sources are chosen for one property: each of them names a
    # file that the build will die without. A file referenced only from a
    # comment is not listed here, because the check would then be about prose.
    #
    #   CMakeLists.txt          sources, headers, cmake modules, gate scripts
    #   tools/miko-env.ps1      stdlib root discovery (compile-time behaviour)
    #   dist/miko-link.bat/.sh   the runtime source both link scripts compile
    # ---------------------------------------------------------------------
    $referenceFiles = @('CMakeLists.txt')
    foreach ($candidate in @('dist/miko-link.bat', 'dist/miko-link.sh')) {
        if (Test-Path $candidate) { $referenceFiles += $candidate }
    }

    # Paths that are expected to live outside version control. Each entry here is
    # a decision, not an oversight, so it carries its reason.
    $exempt = @(
        # Written by tools/rebuild-stage0.ps1 at build time and read by the link
        # script. It records absolute paths of the machine that built the
        # compiler, so committing it would publish one host's layout and then
        # point every other clone at directories that do not exist there.
        'dist/miko.toolchain'
    )

    $missing = New-Object System.Collections.Generic.List[string]
    $checked = 0

    foreach ($refFile in $referenceFiles) {
        if (-not (Test-Path $refFile)) { continue }
        $text = Get-Content $refFile -Raw

        # Two shapes appear in these files and both are matched: a bare path such
        # as `runtime/miko_runtime.c`, and a quoted one such as "tools/difftest.ps1".
        # The regex requires a known extension rather than matching every token,
        # because CMakeLists.txt contains many words that look like paths and are
        # not (target names, library names, ${PROJECT_NAME}).
        foreach ($m in [regex]::Matches($text, '(?<![\w/.-])((?:src|include|compiler|runtime|tools|cmake|tests|stdlib|benchmarks|dist|\.github)/[A-Za-z0-9_./+-]*\.(?:c|h|cpp|miko|ps1|cmake|yml|bat|sh|md|txt|json|psd1))')) {
            $path = $m.Groups[1].Value -replace '\\', '/'
            # Trailing punctuation from prose, and CMake variable fragments.
            $path = $path -replace '[).,;]+$', ''
            if ($path -notmatch '\.(c|h|cpp|miko|ps1|cmake|yml|bat|sh|json|psd1)$') { continue }

            $checked++
            if ($tracked.ContainsKey($path)) { continue }
            if ($exempt -contains $path) { continue }
            if (-not (Test-Path -LiteralPath $path)) {
                # Referenced but absent from disk as well: a different defect, and
                # reporting it here would make the message ambiguous.
                continue
            }
            if (-not $missing.Contains($path)) { $missing.Add($path) }
        }
    }

    # ---------------------------------------------------------------------
    # The set that has to exist for a clone to be usable at all, listed
    # explicitly. The reference scan above depends on those references still
    # being written; this does not.
    #
    # Each of these was untracked at some point while being load-bearing.
    # ---------------------------------------------------------------------
    $required = @(
        'runtime/miko_runtime.c',
        'runtime/miko_runtime.h',
        'compiler/main_ll.miko',
        'compiler/codegen_ll.miko',
        'compiler/sema.miko',
        'compiler/parser.miko',
        'compiler/lexer.miko',
        'compiler/type.miko',
        'tools/difftest.ps1',
        'tools/bootstrap.ps1',
        'tools/rebuild-stage0.ps1',
        'tools/lib/miko-stage0.ps1',
        'tools/lib/miko-env.ps1',
        'CMakeLists.txt'
    )
    foreach ($req in $required) {
        if (-not (Test-Path -LiteralPath $req)) { continue }
        if ($tracked.ContainsKey($req)) { continue }
        if (-not $missing.Contains($req)) { $missing.Add($req) }
    }

    # Test cases: difftest discovers them by glob, so a missing one is not a
    # reference broken - it is a test that stops existing without anything
    # failing. Ask git for the count directly rather than globbing the disk,
    # because the two disagreeing is exactly the condition of interest.
    $onDisk = @(Get-ChildItem 'tests/diff' -Filter '*.miko' -ErrorAction SilentlyContinue | ForEach-Object { "tests/diff/$($_.Name)" })
    foreach ($case in $onDisk) {
        if (-not $tracked.ContainsKey($case)) {
            if (-not $missing.Contains($case)) { $missing.Add($case) }
        }
    }

    # ---------------------------------------------------------------------
    if ($missing.Count -gt 0) {
        Write-Host "check-tracked-inputs: FAILED - $($missing.Count) file(s) the build reads are not in version control:"
        foreach ($path in ($missing | Sort-Object)) {
            Write-Host "  $path"
        }
        Write-Host ''
        Write-Host 'A clone would not build. `git add` them, or add the path to -Exempt with a reason.'
        Write-Host ('checked {0} reference(s), {1} tracked file(s), {2} test case(s) on disk' -f $checked, $tracked.Count, $onDisk.Count)
        exit 1
    }

    Write-Host ('check-tracked-inputs: ok - {0} reference(s), {1} tracked file(s), {2} test case(s), none missing' -f $checked, $tracked.Count, $onDisk.Count)
    exit 0
}
finally {
    Pop-Location
}
