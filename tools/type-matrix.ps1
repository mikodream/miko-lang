[CmdletBinding()]
param(
    [string]$RepoRoot = ".",
    [string]$CppCompiler = "",
    [string]$SelfCompiler = ""
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path $RepoRoot).Path
. (Join-Path $PSScriptRoot 'lib/miko-workdir.ps1')
. (Join-Path $PSScriptRoot 'lib/miko-env.ps1')
# Private per-invocation scratch. The old fixed out/type-matrix was recursively deleted
# on startup, which under concurrent runs removed another run's sources mid-compile.
$work = (New-HarnessWorkDir -RepoRoot $root -Name 'type-matrix').Path

if (-not $CppCompiler) {
    foreach ($candidate in @(
        (Join-Path $root "build-vs-llvm/Release/miko$((Get-MikoExeSuffix))"),
        (Join-Path $root "build-vs-llvm/miko$((Get-MikoExeSuffix))"),
        (Join-Path $root "build/miko$((Get-MikoExeSuffix))"),
        (Join-Path $root "dist/miko$((Get-MikoExeSuffix))")
    )) {
        if (Test-Path $candidate) { $CppCompiler = $candidate; break }
    }
}
if (-not $SelfCompiler) {
    foreach ($candidate in @(
        (Join-Path $root "dist/miko$((Get-MikoExeSuffix))")
    )) {
        if (Test-Path $candidate) { $SelfCompiler = $candidate; break }
    }
}
if (-not (Test-Path $CppCompiler)) { throw "type-matrix: C++ compiler not found" }
if (-not (Test-Path $SelfCompiler)) { throw "type-matrix: self-hosted compiler not found" }

# static15.ps1 is the single source for the fifteen diagnostic inputs. It writes
# the files without running a compiler when its output is redirected, so invoke it
# once to materialize the exact same cases used by the existing gates.
& pwsh -NoProfile -File (Join-Path $root 'tools/static15.ps1') $root -Compiler $SelfCompiler *> (Join-Path $work 'static15.log')
if ($LASTEXITCODE -ne 0) { throw 'type-matrix: static15 case generation or self check failed' }

function Invoke-Captured([string]$exe, [string[]]$arguments, [string]$name) {
    $stdout = Join-Path $work "$name.out"
    $stderr = Join-Path $work "$name.err"
    $process = Start-Process -FilePath $exe -ArgumentList $arguments -WorkingDirectory $root -NoNewWindow -PassThru -Wait -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Output = ((Get-Content $stdout -Raw -ErrorAction SilentlyContinue) + "")
        Error = ((Get-Content $stderr -Raw -ErrorAction SilentlyContinue) + "")
    }
}

$rows = @()
$failures = @()
$casesDir = Join-Path $root 'out/static15'
foreach ($source in (Get-ChildItem $casesDir -Filter '*.miko' | Sort-Object Name)) {
    $name = $source.BaseName
    $self = Invoke-Captured $SelfCompiler @($source.FullName, (Join-Path $work "$name.self")) "$name.self"
    $cpp = Invoke-Captured $CppCompiler @($source.FullName, '--compile', '--emit-ir', '-o', (Join-Path $work "$name.cpp.ll")) "$name.cpp"
    $selfReject = $self.ExitCode -ne 0
    $cppReject = $cpp.ExitCode -ne 0
    $selfText = $self.Output + $self.Error
    $cppText = $cpp.Output + $cpp.Error
    $selfHasPosition = $selfText -match ' --> .*:\d+:\d+'
    $cppHasPosition = $cppText -match '\.miko:\d+:\d+'
    $sameDecision = $selfReject -eq $cppReject
    $hasPosition = (-not $selfReject -or $selfHasPosition) -and (-not $cppReject -or $cppHasPosition)
    $status = if ($sameDecision -and $selfReject -and $hasPosition) { 'pass' } else { 'FAIL' }
    if ($status -eq 'FAIL') { $failures += "$name decision=$sameDecision position=$hasPosition" }
    $rows += [pscustomobject]@{
        Rule = $name
        Self = if ($selfReject) { 'reject' } else { 'accept' }
        Cpp = if ($cppReject) { 'reject' } else { 'accept' }
        Position = if ($hasPosition) { 'yes' } else { 'no' }
        Status = $status
    }
}
$rows | Format-Table -AutoSize | Out-String | Write-Host
Write-Host "type-matrix: $($rows.Count - $failures.Count) / $($rows.Count) rules agree and carry positions"
if ($failures.Count -gt 0) {
    Write-Host ('  failures: ' + ($failures -join ', '))
    exit 1
}
exit 0
