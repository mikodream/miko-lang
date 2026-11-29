[CmdletBinding()]
param([string]$RepoRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$runtime = Join-Path $RepoRoot 'runtime/miko_runtime.c'
# Each entry is a test plus the environment it must run under. A test that only makes sense
# with a knob set is listed twice - the same source, two conditions - rather than given a
# private back door, so the run that proves the knob works and the run that proves the
# default is sane come from identical code.
$tests = @(
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_resource.c') },
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_resource_threads.c') },
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_mutex.c') },
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_thread.c') },
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_threads.c') },
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_objects.c') },
    # The collector's byte counters must stay self-consistent: alloc - free == live. This
    # test asserts the identity from C, so a miscount is caught here rather than surfacing
    # as a mysterious benchmark number later.
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_stats.c') }
    # When marking cannot be trusted the collector must leak rather than free: a block
    # missing from a lookup set, or an empty root set, both look exactly like garbage. Both
    # states are unreachable on a machine with memory, so both are injected here and their
    # consequences asserted - no mis-free, degrades counted, leak visible, and degrades == 0
    # in the normal run so the guards cannot quietly turn the collector off. This is the only
    # place either safety net runs; if one is broken this is where it shows up, rather than at
    # the moment a real machine runs out of memory.
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_degrade.c') }
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_degrade.c'); Env = @{ MIKO_GC_SET_FAIL_AFTER = '1' } }
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_degrade.c'); Env = @{ MIKO_GC_NO_REGISTER = '1' } }
    # The collector's pause is three costs, not one, and they are reduced by three unrelated
    # changes. This test asserts the three shares have the shape the phases predict, and that
    # the shape differs between the two modes the collector has - if the two runs came out the
    # same, the timers would be measuring one thing three times. It also bounds the work that
    # falls outside all three phases, which is how a boundary in the wrong place gets caught.
    #
    # Both modes are listed because the shapes are near-mirror images and neither alone proves
    # the timers are on different work: normal mode is dominated by building the lookup, stress
    # mode by the stack scan. The expected shares were measured, not predicted; the guess made
    # before running had them the other way round.
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_cost_split.c') }
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_cost_split.c'); Env = @{ MIKO_GC_STRESS = '1' } }
    # A structural assertion rather than a timing one: every block must be hashed once per
    # collection, so rehash work per insert must stay at 1.05. This is the gate that catches a
    # lookup grown into instead of reserved, and unlike a timing it does not move with the machine.
    # It ran red before the lookup was sized (2.56 hashes per insert) and green after (1.00).
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_set_sizing.c') }
)
$outDir = Join-Path $RepoRoot 'out/runtime-resource'
$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$cc = $env:MIKO_CC
if (-not $cc) {
    $found = Get-Command clang -ErrorAction SilentlyContinue
    if ($found) { $cc = $found.Source }
}
if (-not $cc) {
    $found = Get-Command cc -ErrorAction SilentlyContinue
    if ($found) { $cc = $found.Source }
}
if (-not $cc) { throw 'runtime-resource: no C compiler found' }

for ($i = 0; $i -lt $tests.Count; $i++) {
    $source = $tests[$i].Path
    $exe = Join-Path $outDir "runtime-resource-$i$exeSuffix"
    $arguments = @('-std=c11', '-O2', '-I', (Join-Path $RepoRoot 'runtime'), $source, $runtime, '-o', $exe)
    if ($env:OS -ne 'Windows_NT') { $arguments = @('-pthread') + $arguments }
    & $cc @arguments
    if ($LASTEXITCODE -ne 0) { throw "runtime-resource: compile failed for test $i with exit code $LASTEXITCODE" }

    # Apply this entry's environment, then put it back: a knob leaking into the next test
    # would make later results depend on list order.
    $saved = @{}
    if ($tests[$i].ContainsKey('Env')) {
        foreach ($name in $tests[$i].Env.Keys) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $tests[$i].Env[$name])
        }
    }
    try {
        & $exe
        if ($LASTEXITCODE -ne 0) { throw "runtime-resource: test $i failed with exit code $LASTEXITCODE" }
    } finally {
        foreach ($name in $saved.Keys) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name])
        }
    }
}
