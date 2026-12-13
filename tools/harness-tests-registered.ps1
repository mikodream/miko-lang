# harness-tests-registered.ps1 - assert that the harness self-tests are actually registered.
#
# This is the test about the tests. Three scripts in tools/ exist to catch defects in the
# instruments, and a script that is not registered is a script that does not run: absent
# while looking present. So rather than trusting the add_test() calls in CMakeLists, this
# asks ctest what it can see and counts.
#
#   pwsh -NoProfile -File tools/harness-tests-registered.ps1 -BuildDir <build>
#
# Exit codes: 0 both labels have at least two tests, 1 they do not, or ctest could not be
# asked (a missing build directory is a failure, not a skip - see the note below).
#
# No 78 anywhere: ctest renders 78 as "Skipped" and returns 0, so a prerequisite that is
# missing would leave this green having counted nothing, and a counting test that cannot
# count is the exact defect it exists to catch.
#
# The thresholds are the current counts, not a token floor.
#
# Until this round they were 2 per label, on the argument that an exact count has to be edited
# whenever a test is added, by whoever is adding one, so it decays toward whatever they did. The
# first half of that is true and the second half is the reason to do it anyway: a floor of 2
# cannot notice two of four tests disappearing, which is precisely the shape of defect this
# file exists to catch. The argument for the low floor was an argument for a guard that cannot
# fire.
#
# What an exact count costs is one edited digit when a test is added. What it buys is that the
# number in this file has to be restated by whoever changes it - registration is a fact worth
# re-asserting at the moment it changes, not a threshold to slide under.
#
# `perf` is listed here for the same reason it exists in CMakeLists at all: a label that no
# assertion names is a label that can empty itself out and still look populated.

[CmdletBinding()]
param(
    [string]$BuildDir = '',
    # Required in practice on a multi-config generator (Visual Studio, Xcode). Without -C,
    # ctest cannot decide which configuration's tests to list, marks them NOT_AVAILABLE, and
    # a label filter then matches nothing - so "0 registered" here would mean "I did not ask
    # correctly", not "nobody registered them". Single-config generators (Ninja) ignore it.
    [string]$Config = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'harness-tests-registered.ps1 - assert ctest sees the harness self-tests.'
    Write-Host ''
    Write-Host 'Exit codes: 0 the labels are populated, 1 they are not or ctest could not be asked.'
    exit 0
}

if (-not $BuildDir -or -not (Test-Path $BuildDir)) {
    Write-Host "harness-tests-registered: EX_CONFIG: no build directory at '$BuildDir'"
    Write-Host '  configure first: cmake -S . -B <build>'
    exit 1
}

# The labels and their floors. Keeping them in one place means adding a label is a one-line
# change here rather than a second copy of the policy in the assertion below.
#
# The floors are the current counts, not the historical minimum. A floor of 2 cannot notice
# two of four tests disappearing, which is the same "guard that cannot fire" shape this file
# exists to catch. Raising them costs a line each time a test is added, and that line is the
# point: registration is a fact worth re-stating whenever it changes.
$labels = [ordered]@{
    # T102 added miko_release_provenance to this label: 4 -> 5. That label's semantic is
    # "needs no compiler, only a packaged tree" - and the new test needs dist/miko, which
    # packaging tests already read, so the semantic holds.
    'packaging'             = 5
    # 21 -> 22: T91b added miko_link_sdk_diagnosis. That label's semantic holds - the test
    # injects stub compilers and needs no build tree.
    'harness-selftest'      = 22
    'perf'                  = 5
    'bootstrap-c'           = 18
    'fast'                  = 18
    # T91. Its own label rather than part of harness-selftest, because that label's semantic is
    # "needs no compiler" and this pair needs dist/miko.exe plus a C toolchain. Two members:
    # the gate (~412 s measured) and its negative controls.
    'package-selfbootstrap' = 2
}

$failures = New-Object System.Collections.Generic.List[string]

foreach ($label in $labels.Keys) {
    # Anchored. `ctest -L` is a *regular expression*, so `-L bootstrap-c` also matches a test
    # labelled `bootstrap-c-text` - a label that merely starts with another label's name silently
    # enlarges the count, and the floor then passes on a number that includes tests it was not
    # written for. Measured: with the unanchored form, bootstrap-c reported 23 when 15 carry that
    # label and the other 8 carry bootstrap-c-text.
    $ctestArgs = @('-N', '-L', "^$label$")
    if ($Config) { $ctestArgs = @('-C', $Config) + $ctestArgs }
    # Must run *inside* the build directory. ctest discovers tests from the CTestTestfile in its
    # working directory, so from the repository root it reports "Total Tests: 0" for every label,
    # and this script reads that as "zero registered" and fails. -BuildDir was checked for existence
    # and then never used, so the script only worked when the caller happened to have changed into
    # the build directory first. A parameter that is validated and then not used is worse than no
    # parameter: it tells the caller the location was specified when it was not.
    Push-Location $BuildDir
    try {
        $output = & ctest @ctestArgs 2>&1 | Out-String
        $status = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($status -ne 0) {
        $failures.Add("ctest -N -L $label exited $status, so the count is unknown")
        continue
    }
    # ctest -N lists 'Test #1: name' lines. Counting those rather than counting lines keeps
    # the header text ("Test project ...") out of the number.
    $count = ([regex]::Matches($output, '(?m)^\s*Test\s+#\d+:')).Count
    Write-Host "  $label : $count registered (floor $($labels[$label]))"
    if ($count -lt $labels[$label]) {
        $failures.Add("$label has $count registered test(s), expected at least $($labels[$label])")
        # Show what ctest actually said, because "zero" here usually means a label typo and
        # the raw output makes the typo visible.
        Write-Host '  ctest -N said:'
        ($output -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { Write-Host "    $_" })
    }
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host "harness-tests-registered: FAILED: $failure" }
    Write-Host 'harness-tests-registered: an unregistered test and a silently skipped test are the same thing'
    exit 1
}

Write-Host 'harness-tests-registered: both labels are populated'
exit 0


