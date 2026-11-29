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
# The thresholds are >= 2 rather than an exact number on purpose. An exact count has to be
# edited whenever a test is added, and the edit is made by whoever is adding a test, so it
# decays in the direction of whatever they did. A floor of two per label catches the
# realistic failure - one test silently dropped, or a label typo'd so its member lands
# nowhere - without needing maintenance.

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
$labels = [ordered]@{
    'packaging'       = 2
    'harness-selftest' = 2
}

$failures = New-Object System.Collections.Generic.List[string]

foreach ($label in $labels.Keys) {
    $ctestArgs = @('-N', '-L', $label)
    if ($Config) { $ctestArgs = @('-C', $Config) + $ctestArgs }
    $output = & ctest @ctestArgs 2>&1 | Out-String
    $status = $LASTEXITCODE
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
