[CmdletBinding()]
param([string]$RepoRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$runtime = Join-Path $RepoRoot 'runtime/miko_runtime.c'
$tests = @(
    (Join-Path $RepoRoot 'tests/runtime_resource.c'),
    (Join-Path $RepoRoot 'tests/runtime_resource_threads.c'),
    (Join-Path $RepoRoot 'tests/runtime_mutex.c'),
    (Join-Path $RepoRoot 'tests/runtime_thread.c'),
    (Join-Path $RepoRoot 'tests/runtime_gc_threads.c'),
    (Join-Path $RepoRoot 'tests/runtime_gc_objects.c'),
    # The collector's byte counters must stay self-consistent: alloc - free == live. This
    # test asserts the identity from C, so a miscount is caught here rather than surfacing
    # as a mysterious benchmark number later.
    (Join-Path $RepoRoot 'tests/runtime_gc_stats.c')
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
    $exe = Join-Path $outDir "runtime-resource-$i$exeSuffix"
    $arguments = @('-std=c11', '-O2', '-I', (Join-Path $RepoRoot 'runtime'), $tests[$i], $runtime, '-o', $exe)
    if ($env:OS -ne 'Windows_NT') { $arguments = @('-pthread') + $arguments }
    & $cc @arguments
    if ($LASTEXITCODE -ne 0) { throw "runtime-resource: compile failed for test $i with exit code $LASTEXITCODE" }
    & $exe
    if ($LASTEXITCODE -ne 0) { throw "runtime-resource: test $i failed with exit code $LASTEXITCODE" }
}
