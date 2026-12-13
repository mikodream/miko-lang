[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # A registry file replaces the built-in list. It exists so the validation below can be exercised
    # by a test: a constraint nobody can trigger is a constraint nobody is enforcing.
    [string]$RegistryPath = '',
    # Validate the registry and stop. Used by the self-test to check registration errors without
    # spending a compile.
    [switch]$ValidateOnly
)

# Short and accurate can both be wanted at once. Pick lines with Select-String; do not
# cut characters out of a line. A truncated number still looks like a number, and it is
# indistinguishable afterwards from a number that was never right.
#
# This was not hypothetical here: a report once trimmed alloc_total_bytes with
# .Substring(0, 155) and turned 384184800000 into 38418480000, exactly a factor of ten because the
# cut length was fixed. Two commit messages then described a 10x deviation that never existed. The
# output looked tidier afterwards, and its tidiness had nothing to do with whether it was true.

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
    # The same source with a live set held, which is the axis the two runs above cannot see. At
    # live == 0 the adaptive threshold max(2*live, floor) evaluates to the floor, so a collector
    # whose threshold follows the live set and one whose threshold is constant are the SAME
    # function there - indistinguishable by construction, not by luck.
    #
    # This entry exists because three defects in runtime/miko_runtime.c were verified only
    # against live-set-free workloads and all three read as healthy: MIKO_GC_STRESS stopped
    # meaning "collect on every allocation" once the live set was non-zero, the address index and
    # the hash-set fallback disagreed about a vec header, and docs/PERF_FINDINGS.md F1 reported
    # the adaptive threshold as missing when it had been present since e0b1b262. (That last one
    # was a documentation error, not a code regression - the code never lost it.) So this is not
    # a third shape of the same test; it is the only entry in this list that can see the
    # live-set axis at all.
    #
    # hold = 100000 sits above the crossover at live = 4 MB, where 2*live clears the 8 MB floor.
    # Below it the two collectors agree and the assertion passes for both. Measured here:
    # adaptive 4 collections, fixed-threshold negative control 13, stable over three runs each.
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_cost_split.c'); Env = @{ MIKO_GC_COST_SPLIT_HOLD = '100000' } }
    # A structural assertion rather than a timing one: every block must be hashed once per
    # collection, so rehash work per insert must stay at 1.05. This is the gate that catches a
    # lookup grown into instead of reserved, and unlike a timing it does not move with the machine.
    # It ran red before the lookup was sized (2.56 hashes per insert) and green after (1.00).
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_set_sizing.c') }
    # The size-class table, checked exhaustively over every request from 1 to the largest chunk
    # rather than by sampling. A boundary error here hands out a chunk smaller than the request and
    # corrupts memory later instead of failing here, which is exactly the kind of bug sampling does
    # not find. The waste bound was calibrated against two measurements - the hybrid granule's worst
    # case up to 8KB is 5.8%, the doubling scheme it replaced is 47.3% - so 10% separates them
    # instead of expressing a preference. It was verified able to fail: run against the doubling
    # scheme it reports nine failures at request 1025.
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_class.c') }
    # What a released block looks like, and what a reused chunk must not contain. Three separate
    # claims so that none of them can carry the others: the poison was actually written (observed
    # directly, not inferred from a new block looking clean), no previous owner's bytes reached a new
    # block, and a chunk released this cycle is still pending rather than reusable. The last one is
    # what keeps miko_str_resize's move safe, since the collector's address lookup is only rebuilt at
    # the start of a collection.
    #
    # Before the free lists this was red under MIKO_GC_STRESS only: 200 of 200 fresh blocks carried
    # the previous owner's bytes. With the free lists, reuse is the normal case rather than a
    # curiosity, so both modes are listed - an assertion that holds in one mode describes that mode.
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_poison.c') }
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_poison.c'); Env = @{ MIKO_GC_STRESS = '1' } }
    # miko_str_resize, tested directly because nothing else reaches it.
    #
    # It is called only when fread returns short - never on an ordinary file read - so when it was
    # rewritten from realloc() to "allocate, copy, splice, release" the entire suite stayed green
    # without running a line of it. That is the same shape as the four other vacuous passes this
    # round: a green reading about code that never executed.
    #
    # SelfContained: this test #includes runtime/miko_runtime.c so it can call the static function,
    # so it must be compiled on its own or every symbol is defined twice.
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_resize.c'); SelfContained = $true }
    # The two runtime entry points a backend needs to implement a vec without calling malloc:
    # miko_vec_new and miko_vec_reserve. Small enough that a field written at the wrong offset
    # would still allocate and still reserve, so the test reads the header by offset rather
    # than through the runtime's own struct - a struct change must not move the assertion with
    # it.
    #
    # It also asserts that a header from miko_vec_new is NOT on the collector's list. That is
    # the property that makes tier A safe (nothing to mark, so nothing must be collected), and
    # without the assertion a future change routing it through miko_gc_alloc_object would pass
    # every other check while introducing a use-after-free.
    #
    # SelfContained because it needs the collector's internals to ask that question.
    @{ Path = (Join-Path $RepoRoot 'tests/runtime_gc_vec_alloc.c'); SelfContained = $true }
)
if ($RegistryPath) {
    if (-not (Test-Path -LiteralPath $RegistryPath)) { throw "runtime-resource: no registry at $RegistryPath" }
    $tests = @(Get-Content -LiteralPath $RegistryPath -Raw | ConvertFrom-Json | ForEach-Object {
        $e = @{ Path = $_.Path }
        if ($_.Env) { $h = @{}; foreach ($p in $_.Env.PSObject.Properties) { $h[$p.Name] = $p.Value }; $e.Env = $h }
        if ($null -ne $_.SelfContained) { $e.SelfContained = [bool]$_.SelfContained }
        if ($_.Defines) { $e.Defines = @($_.Defines) }
        if ($_.ExpectFail) { $e.ExpectFail = $true }
        if ($_.ExpectFailReason) { $e.ExpectFailReason = [string]$_.ExpectFailReason }
        $e
    })
}

# --- registry validation, before anything is compiled.
#
# ExpectFail means "this case is expected to fail". On its own that is satisfied by a case that fails
# to compile, or whose #include cannot be found, or whose macro name is misspelled - so a registration
# with ExpectFail and no ExpectFailReason would stay green forever while the thing it guards quietly
# stopped existing. Discipline: an expect-failure case that asserts only "failure" is indistinguish-
# able from a case that does not build.
#
# ExpectFailReason matches the text of the assertion that is expected to go red, not the exit code.
# Matching the exit code would assert nothing: every failure exits non-zero.
#
# Every ExpectFail entry also needs a twin - the same source with no Defines and no ExpectFail - which
# must pass under a normal build. The pair is what shows the detector is alive: the red one alone does
# not show it passes when it should, and the green one alone does not show it can ever fire.
$registrationProblems = New-Object System.Collections.Generic.List[string]
for ($i = 0; $i -lt $tests.Count; $i++) {
    $t = $tests[$i]
    $hasExpect = $t.ContainsKey('ExpectFail') -and $t.ExpectFail
    $hasReason = $t.ContainsKey('ExpectFailReason') -and $t.ExpectFailReason
    if ($hasExpect -and -not $hasReason) {
        $registrationProblems.Add("entry $i ($($t.Path)): ExpectFail without ExpectFailReason - a case expected to fail for any reason is indistinguishable from a case that does not build")
    }
    if ($hasReason -and -not $hasExpect) {
        $registrationProblems.Add("entry $i ($($t.Path)): ExpectFailReason without ExpectFail - the reason would be recorded and never checked")
    }
    if ($hasExpect) {
        $twins = @($tests | Where-Object {
            $_ -ne $t -and $_.Path -eq $t.Path -and -not $_.ContainsKey('Defines') -and -not ($_.ContainsKey('ExpectFail') -and $_.ExpectFail)
        })
        if ($twins.Count -eq 0) {
            $registrationProblems.Add("entry $i ($($t.Path)): ExpectFail with no twin registration - nothing shows this case passes under a normal build, so nothing shows the detector is alive")
        }
    }
}
if ($registrationProblems.Count -gt 0) {
    foreach ($p in $registrationProblems) { Write-Host "runtime-resource: REGISTRATION: $p" }
    Write-Host "runtime-resource: $($registrationProblems.Count) registration problem(s); nothing was compiled"
    exit 1
}
if ($ValidateOnly) {
    Write-Host "runtime-resource: registry valid, $($tests.Count) entry(ies), nothing compiled (-ValidateOnly)"
    exit 0
}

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
    # Entries marked SelfContained include the runtime's own source, so linking runtime/miko_runtime.c
    # beside them would define every symbol twice.
    $arguments = @('-std=c11', '-O2', '-I', (Join-Path $RepoRoot 'runtime'), $source)
    # Extra defines for this entry only. A perturbed build is how a check that normally stays quiet is
    # made to speak, and it must not leak into the entry listed after it.
    if ($tests[$i].ContainsKey('Defines')) { $arguments += @($tests[$i].Defines) }
    if (-not $tests[$i].ContainsKey('SelfContained')) { $arguments += $runtime }
    $arguments += @('-o', $exe)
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
        # Capture the output whole. Whole lines, never a character slice: a truncated line still looks
        # like output, and afterwards it is indistinguishable from output that was never right. The
        # reason match below is also why this must not be cut - the text is the assertion.
        $runOutput = (& $exe 2>&1 | Out-String)
        $runExit = $LASTEXITCODE

        if ($tests[$i].ContainsKey('ExpectFail') -and $tests[$i].ExpectFail) {
            $reason = [string]$tests[$i].ExpectFailReason
            if ($runExit -eq 0) {
                throw "runtime-resource: test $i was expected to fail ($reason) but exited 0 - the condition it guards no longer fires"
            }
            if ($runOutput -notlike "*$reason*") {
                # The distinct failure this whole key exists for: it failed, but not for the reason
                # registered. A compile error or a missing include would land here.
                throw "runtime-resource: test $i failed but not for the registered reason`n  expected to contain: $reason`n  actual output (whole):`n$runOutput"
            }
            Write-Host "runtime-resource: test $i failed as registered (reason matched)"
        } else {
            if ($runExit -ne 0) { throw "runtime-resource: test $i failed with exit code $runExit`n$runOutput" }
        }
    } finally {
        foreach ($name in $saved.Keys) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name])
        }
    }
}
