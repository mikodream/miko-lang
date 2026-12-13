# tools/xlang-record-split.ps1 - record the ratio baseline one benchmark at a time.
#
# Why this exists
# ---------------
# A full 9-round sweep takes about 4 minutes. On a host whose own agent session and
# browser are the CPU consumers, a 4-minute window below 10% load does not exist -
# measured: 2 quiet samples in 12 over a minute. Recording a baseline in one go
# therefore produced a reading that started at 1% load and finished at 59%, and whose
# ratios deviated from two known-quiet runs by up to 11.8%, outside the +/-10%
# tolerance. That baseline was deleted rather than kept.
#
# This script shortens the window per measurement: one benchmark per invocation, each
# 6-20 seconds, each waiting for quiet first.
#
# WHAT THIS BASELINE CANNOT DO
# ----------------------------
# Nine invocations ran in nine different windows, so the load differed between them.
# A ratio within one benchmark is still a ratio from one measurement. Ratios ACROSS
# benchmarks are not: comparing str_build's ratio with str_scan's would be comparing
# two different load conditions and calling it a difference between workloads.
#
# So a split baseline answers "did this benchmark's ratio move since we recorded it"
# and does not answer "is this benchmark slower than that one". The ledger entry
# records source=split-sweep and states this in its scope field, because the
# difference is invisible in the numbers themselves.
#
# An authoritative whole-sweep baseline needs a genuinely idle machine; that is a
# different task, not a longer run of this one.
#
#   pwsh -NoProfile -File tools/xlang-record-split.ps1 -RepoRoot .
#
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [int]$Rounds = 9,
    [int]$MaxLoadPercent = 10,
    [int]$WaitSeconds = 1800,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'xlang-record-split.ps1 - record the ratio baseline one benchmark per quiet window.'
    Write-Host 'Exit codes: 0 recorded, 1 a benchmark could not be recorded, 78 not runnable.'
    exit 0
}

$benchNames = @('int_loop', 'float_loop', 'str_build', 'str_scan', 'array_walk',
    'vec_growth', 'call_overhead', 'fib', 'perf_compare')
$harness = Join-Path $PSScriptRoot 'bench-xlang.ps1'
$ledgerPath = Join-Path $RepoRoot 'out/xlang/ledger.json'

if (-not (Test-Path -LiteralPath $harness)) {
    Write-Host 'xlang-record-split: EX_CONFIG: bench-xlang.ps1 not found'
    exit 1
}

function Get-Load {
    try { return [int](Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).LoadPercentage }
    catch { return $null }
}

# Fresh ledger: each benchmark is recorded independently, so a stale entry from a
# different configuration must not survive into this one.
if (Test-Path -LiteralPath $ledgerPath) {
    Write-Host "xlang-record-split: removing the previous ledger at $ledgerPath"
    Remove-Item -LiteralPath $ledgerPath -Force
}

$recorded = New-Object System.Collections.Generic.List[string]
$failed = New-Object System.Collections.Generic.List[string]
$loads = [ordered]@{}

foreach ($name in $benchNames) {
    # Wait for quiet. The check is repeated immediately before the run because a wait
    # loop can exit on a momentary dip, and the run is what has to be quiet.
    $waited = 0
    while ($waited -lt $WaitSeconds) {
        $load = Get-Load
        if ($null -eq $load -or $load -lt $MaxLoadPercent) { break }
        Start-Sleep -Seconds 10
        $waited += 10
    }
    $startLoad = Get-Load
    if ($null -ne $startLoad -and $startLoad -ge $MaxLoadPercent) {
        Write-Host ("xlang-record-split: {0,-14} SKIPPED - no quiet window in {1}s (load {2}%)" -f $name, $WaitSeconds, $startLoad)
        $failed.Add($name)
        continue
    }

    $output = & pwsh -NoProfile -File $harness -RepoRoot $RepoRoot -Rounds $Rounds -Only $name -Record 2>&1 | Out-String
    $status = $LASTEXITCODE
    $endLoad = Get-Load

    if ($status -ne 0) {
        # The harness refuses to record above 10%, and it measures the load again at its
        # own start. A refusal here means the window closed between this script's wait
        # loop and the harness's check - which is the common case on a host whose own
        # agent session is the load. Report the load the harness saw, not the one this
        # script saw, because the harness's is the one that decided.
        $reason = ($output -split "`n" | Where-Object { $_ -match 'REFUSING|FAILED|assertion|no benchmark' } | Select-Object -First 1)
        if (-not $reason) { $reason = 'no reason printed by the harness' }
        Write-Host ("xlang-record-split: {0,-14} NOT RECORDED (exit {1}) {2}" -f $name, $status, $reason.Trim())
        $failed.Add($name)
        continue
    }

    # A run that started quiet but finished loaded measured two conditions and reports
    # one number. The harness already refused if its own start was loaded; this checks
    # the other end.
    if ($null -ne $endLoad -and $endLoad -ge ($MaxLoadPercent * 3)) {
        Write-Host ("xlang-record-split: {0,-14} DISCARDED - started {1}% but finished {2}%; the window closed mid-run" -f $name, $startLoad, $endLoad)
        $failed.Add("$name (window closed: $startLoad% -> $endLoad%)")
        continue
    }

    $ratioCount = ([regex]::Match($output, 'recorded (\d+) ratio')).Groups[1].Value
    $recorded.Add($name)
    $loads[$name] = "$startLoad%->$endLoad%"
    Write-Host ("xlang-record-split: {0,-14} recorded {1} ratio(s), load {2}%->{3}%" -f $name, $ratioCount, $startLoad, $endLoad)
}

Write-Host ''
if ($failed.Count -gt 0) {
    foreach ($f in $failed) { Write-Host "xlang-record-split: FAILED $f" }
}
Write-Host ("xlang-record-split: recorded {0}/{1} benchmark(s)" -f $recorded.Count, $benchNames.Count)
if ($recorded.Count -gt 0) {
    Write-Host ("  loads: " + (($loads.Keys | ForEach-Object { "$_ $($loads[$_])" }) -join ', '))
}
if ($failed.Count -gt 0) { exit 1 }
Write-Host 'xlang-record-split: the baseline is source=split-sweep - valid per benchmark, not across benchmarks'
exit 0
