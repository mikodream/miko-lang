[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$CppCompiler = "",
    [string]$SelfCompiler = "",
    [string]$WorkDir = "",
    [int]$TimeoutMs = 120000
)

$ErrorActionPreference = "Stop"
$root = (Resolve-Path $RepoRoot).Path
$casesDir = Join-Path $root "tests/stdlib"
if (-not $WorkDir) { $WorkDir = Join-Path $root "out/stdlib-diff" }
$work = (New-Item -ItemType Directory -Force -Path $WorkDir).FullName
$logs = Join-Path $work "logs"
$stage = Join-Path $work "stage"
New-Item -ItemType Directory -Force -Path $logs, $stage | Out-Null

function Resolve-Compiler([string]$explicit, [string[]]$candidates, [string]$label) {
    if ($explicit) {
        if (Test-Path $explicit) { return (Resolve-Path $explicit).Path }
        throw "ENV_UNREADY: $label was requested but not found: $explicit"
    }
    foreach ($candidate in $candidates) {
        if (Test-Path $candidate) { return (Resolve-Path $candidate).Path }
    }
    throw "ENV_UNREADY: $label was not found"
}

try {
    $cpp = Resolve-Compiler $CppCompiler @(
        (Join-Path $root "build-vs-llvm/Release/miko.exe"),
        (Join-Path $root "build/miko.exe"),
        (Join-Path $root "build/miko")
    ) "C++ compiler"
    $self = Resolve-Compiler $SelfCompiler @(
        (Join-Path $root "dist/miko.exe"),
        (Join-Path $root "dist/miko")
    ) "self-hosted compiler"
} catch {
    Write-Host "ENV_UNREADY(78): $($_.Exception.Message)"
    exit 78
}

function Normalize([string]$text) {
    if ($null -eq $text) { return "" }
    $text = $text -replace "`r`n", "`n"
    return $text.TrimEnd("`n", "`r")
}

function Invoke-Captured([string]$exe, [string[]]$arguments, [string]$stdoutPath, [string]$stderrPath) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.WorkingDirectory = $root
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    foreach ($argument in $arguments) { [void]$psi.ArgumentList.Add($argument) }
    $process = [System.Diagnostics.Process]::Start($psi)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMs)) {
        try { $process.Kill($true) } catch { }
        $stdoutTask.GetAwaiter().GetResult() | Set-Content $stdoutPath -Encoding utf8
        $stderrTask.GetAwaiter().GetResult() | Set-Content $stderrPath -Encoding utf8
        return [pscustomobject]@{ ExitCode = -1; Stdout = ""; Stderr = "timeout"; TimedOut = $true }
    }
    $process.WaitForExit()
    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $stdout | Set-Content $stdoutPath -Encoding utf8
    $stderr | Set-Content $stderrPath -Encoding utf8
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Stdout = (Normalize $stdout); Stderr = (Normalize $stderr); TimedOut = $false }
}

function Read-Expectation([string]$path) {
    $kind = ""
    $stdout = ""
    foreach ($line in (Get-Content $path)) {
        if ($line -like "kind=*") { $kind = $line.Substring(5) }
        if ($line -like "stdout=*") { $stdout = $line.Substring(7) }
    }
    if ($kind -notin @("pass", "fail")) { throw "invalid expectation kind in $path" }
    return [pscustomobject]@{ Kind = $kind; Stdout = $stdout }
}

$cases = Get-ChildItem $casesDir -Filter "*.miko" | Sort-Object Name
if (-not $cases) { Write-Host "FAIL: no stdlib cases"; exit 1 }
$failures = 0
$rows = @()
foreach ($case in $cases) {
    $expect = Read-Expectation ([IO.Path]::ChangeExtension($case.FullName, ".expected"))
    $name = $case.BaseName
    $source = Join-Path $stage ($name + ".miko")
    Copy-Item $case.FullName $source -Force
    $caseLog = Join-Path $logs $name
    New-Item -ItemType Directory -Force -Path $caseLog | Out-Null
    $results = [ordered]@{}

    $interp = Invoke-Captured $cpp @("--run", $source) (Join-Path $caseLog "interp.stdout") (Join-Path $caseLog "interp.stderr")
    $interpOk = if ($expect.Kind -eq "pass") { $interp.ExitCode -eq 0 -and $interp.Stdout -eq $expect.Stdout } else { $interp.ExitCode -ne 0 -and $interp.Stderr -ne "" }
    $results["interp"] = if ($interpOk) { "PASS" } else { "FAIL" }

    $cppLl = Join-Path $caseLog "cpp.ll"
    $cppResult = Invoke-Captured $cpp @($source, "--compile", "--emit-ir", "-o", $cppLl) (Join-Path $caseLog "cpp.stdout") (Join-Path $caseLog "cpp.stderr")
    $cppOk = if ($expect.Kind -eq "pass") { $cppResult.ExitCode -eq 0 -and (Test-Path $cppLl) } else { $cppResult.ExitCode -ne 0 -and $cppResult.Stderr -ne "" }
    $results["cpp-llvm"] = if ($cppOk) { "PASS" } else { "FAIL" }

    $selfLl = Join-Path $caseLog "self.ll"
    $selfResult = Invoke-Captured $self @("--emit-ir", $source, $selfLl) (Join-Path $caseLog "self.stdout") (Join-Path $caseLog "self.stderr")
    $selfOk = if ($expect.Kind -eq "pass") { $selfResult.ExitCode -eq 0 -and (Test-Path $selfLl) } else { $selfResult.ExitCode -ne 0 -and $selfResult.Stderr -ne "" }
    $results["self-llvm"] = if ($selfOk) { "PASS" } else { "FAIL" }

    $status = if ($interpOk -and $cppOk -and $selfOk) { "PASS" } else { "FAIL" }
    if ($status -eq "FAIL") { $failures++ }
    $rows += [pscustomobject]@{ Case = $name; Expected = $expect.Kind; Interp = $results["interp"]; CppLLVM = $results["cpp-llvm"]; SelfLLVM = $results["self-llvm"]; Status = $status }
}

$rows | Format-Table -AutoSize | Out-String -Width 180 | Write-Host
Write-Host "stdlib-diff: $($rows.Count - $failures) / $($rows.Count) cases PASS"
if ($failures -gt 0) { exit $failures }
exit 0
