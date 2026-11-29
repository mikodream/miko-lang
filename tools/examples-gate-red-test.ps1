# examples-gate-red-test.ps1 - prove the examples gate can report a failure.
#
# A check that says "all examples verified" has to be able to say "one did not". The standard
# library seat measured what happens when it cannot: a coverage script used Select-String and
# read $Matches - which only -match fills - so it printed "0 exports, none missing" and made
# "the documentation omits 57 functions" and "the script cannot extract names" look like the
# same result. A green that cannot be red is not a measurement.
#
# So this builds a scratch repository with a few tiny examples and drives the real gate against
# it, one defect at a time. Every case below must make the gate exit non-zero, and the message
# must name the case - failing for some other reason would be a different red, which is the
# failure mode this project keeps meeting.
#
#   no marker            an example nobody decided about
#   wrong .expected      the comparison is real, not decorative
#   empty output         an empty .expected against empty output compares two absences
#   pattern mismatch     the shape assertion is a real assertion
#   empty glob           zero examples must not read as "all examples passed"
#   bad compileonly      a compile-only marker with no reason, and one that does not compile
#
#   pwsh -NoProfile -File tools/examples-gate-red-test.ps1 -Compiler <miko>
#
# Exit codes: 0 the gate went red for each of the six reasons, 1 one of them did not.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Compiler,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [switch]$KeepScratch,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'examples-gate-red-test.ps1 - prove the examples gate can go red.'
    Write-Host ''
    Write-Host 'Exit codes: 0 all six red proofs held, 1 one did not.'
    exit 0
}

$gate = Join-Path $RepoRoot 'tools/examples-gate.ps1'
if (-not (Test-Path -LiteralPath $gate)) {
    Write-Host "examples-gate-red-test: EX_CONFIG: no gate at $gate"
    exit 1
}
if (-not (Test-Path -LiteralPath $Compiler -PathType Leaf)) {
    Write-Host "examples-gate-red-test: EX_CONFIG: no compiler at $Compiler"
    exit 1
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
$failures = New-Object System.Collections.Generic.List[string]

# A scratch repository: the gate takes -RepoRoot, so it can be pointed at one. examples/ must be
# non-empty (the empty-glob case below deliberately breaks that) and packages/ must exist.
function New-ScratchRepo {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-exred-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path (Join-Path $dir 'examples') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $dir 'packages/acme/src') | Out-Null
    # A packaged library module, compile-only, so the packages glob is satisfied in every case.
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages/acme/src/lib.miko'),
        "fn helper(): i64 {`n    return 7;`n}`n", $utf8)
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages/acme/src/lib.compileonly'),
        "reason: a library module with no main`n", $utf8)
    return $dir
}

function Add-Example([string]$Repo, [string]$Name, [string]$Source, [string]$Expected, [string]$Pattern, [string]$CompileOnly) {
    [System.IO.File]::WriteAllText((Join-Path $Repo "examples/$Name.miko"), $Source, $utf8)
    if ($null -ne $Expected) {
        [System.IO.File]::WriteAllText((Join-Path $Repo "examples/$Name.expected"), $Expected, $utf8)
    }
    if ($Pattern) {
        [System.IO.File]::WriteAllText((Join-Path $Repo "examples/$Name.pattern"), $Pattern, $utf8)
    }
    if ($CompileOnly) {
        [System.IO.File]::WriteAllText((Join-Path $Repo "examples/$Name.compileonly"), $CompileOnly, $utf8)
    }
}

function Invoke-Gate([string]$Repo) {
    $text = & pwsh -NoProfile -File $gate -RepoRoot $Repo -Compiler $Compiler 2>&1 | Out-String
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Text = $text }
}

# The healthy source every broken case starts from: prints one line.
$goodSource = "fn main() {`n    print(`"hello`");`n}`n"

try {
    # ---- baseline: the scratch repository must be GREEN first ----------------
    # Without this, every case below could "fail" simply because the gate never works, and the
    # suite would pass while proving nothing.
    $repo = New-ScratchRepo
    Add-Example $repo 'good' $goodSource "hello`n"
    $result = Invoke-Gate $repo
    if ($result.Exit -ne 0) {
        Write-Host $result.Text
        Write-Host 'examples-gate-red-test: FAILED: the healthy scratch repository is already red, so the cases below prove nothing'
        exit 1
    }
    Write-Host '  ok: a healthy scratch repository passes (so a red below is about the defect)'
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    # ---- 1: an example with no marker ---------------------------------------
    $repo = New-ScratchRepo
    Add-Example $repo 'good' $goodSource "hello`n"
    Add-Example $repo 'undecided' "fn main() {`n    print(`"x`");`n}`n" $null
    $result = Invoke-Gate $repo
    if ($result.Exit -eq 0) {
        $failures.Add('an example with neither .expected nor .compileonly did not fail the gate')
    } elseif ($result.Text -notmatch 'undecided') {
        $failures.Add("the gate failed but did not name 'undecided'")
    } else {
        Write-Host '  ok: an example nobody decided about is a failure, and it is named'
    }
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    # ---- 2: a wrong .expected -----------------------------------------------
    $repo = New-ScratchRepo
    Add-Example $repo 'good' $goodSource "hello, world`n"
    $result = Invoke-Gate $repo
    if ($result.Exit -eq 0) {
        $failures.Add('a .expected that does not match the output did not fail the gate')
    } elseif ($result.Text -notmatch 'good') {
        $failures.Add("the gate failed but did not name 'good'")
    } else {
        Write-Host '  ok: a mismatched .expected fails, so the comparison is real'
    }
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    # ---- 3: an example whose output is empty --------------------------------
    # The "arm is not measuring anything" shape: an empty .expected against empty output is a
    # comparison that cannot fail. This is the case that is easiest to get wrong, because the
    # gate's own "at least one non-empty expectation" rule is satisfied by the other example.
    $repo = New-ScratchRepo
    Add-Example $repo 'good' $goodSource "hello`n"
    Add-Example $repo 'silent' "fn main() {`n    let x = 1;`n}`n" ""
    $result = Invoke-Gate $repo
    if ($result.Exit -eq 0) {
        $failures.Add('an example with empty output and an empty .expected did not fail the gate')
    } elseif ($result.Text -notmatch 'silent') {
        $failures.Add("the gate failed but did not name 'silent'")
    } else {
        Write-Host '  ok: empty output against an empty .expected fails, so two absences are not a match'
    }
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    # ---- 4: a pattern that does not match -----------------------------------
    $repo = New-ScratchRepo
    Add-Example $repo 'good' $goodSource "hello`n"
    Add-Example $repo 'shaped' "fn main() {`n    print(`"abc`");`n}`n" $null '^[0-9]+$'
    $result = Invoke-Gate $repo
    if ($result.Exit -eq 0) {
        $failures.Add('a .pattern that does not match the output did not fail the gate')
    } elseif ($result.Text -notmatch 'shaped') {
        $failures.Add("the gate failed but did not name 'shaped'")
    } else {
        Write-Host '  ok: a shape assertion that does not match fails'
    }
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    # ---- 5: no examples at all ----------------------------------------------
    # The guard that matters most: "0 of 0 passed" and "everything passed" print the same way.
    $repo = New-ScratchRepo
    $result = Invoke-Gate $repo
    if ($result.Exit -eq 0) {
        $failures.Add('an examples directory with no examples did not fail the gate - zero must not read as success')
    } elseif ($result.Text -notmatch 'matched nothing') {
        $failures.Add('the gate failed on the empty glob but did not say the glob matched nothing')
    } else {
        Write-Host '  ok: an empty glob fails and says so'
    }
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    # ---- 6: scripted stdin reaches the program ------------------------------
    # An interactive example is only really executed if its input arrives. Without .stdin this
    # program reads EOF and prints nothing, so the expectation below can match only when the
    # script was actually delivered. That makes this a check of the delivery, not of the program.
    $repo = New-ScratchRepo
    Add-Example $repo 'good' $goodSource "hello`n"
    Add-Example $repo 'asks' "fn main() {`n    let s = input();`n    print(s);`n}`n" "fed`n"
    [System.IO.File]::WriteAllText((Join-Path $repo 'examples/asks.stdin'), "fed`n", $utf8)
    $result = Invoke-Gate $repo
    if ($result.Exit -ne 0) {
        $failures.Add('a .stdin-fed example did not pass, so scripted input is not reaching the program')
        Write-Host $result.Text
    } else {
        Write-Host '  ok: scripted stdin is delivered to the example'
    }
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    # ---- 7: compile-only markers with no reason, and that do not compile -----
    $repo = New-ScratchRepo
    Add-Example $repo 'good' $goodSource "hello`n"
    Add-Example $repo 'silentlib' "fn helper(): i64 {`n    return 1;`n}`n" $null $null 'no reason line here'
    $result = Invoke-Gate $repo
    if ($result.Exit -eq 0) {
        $failures.Add('a .compileonly with no "reason:" line did not fail the gate')
    } elseif ($result.Text -notmatch 'silentlib') {
        $failures.Add("the gate failed but did not name 'silentlib'")
    } else {
        Write-Host '  ok: a compile-only marker without a reason fails'
    }
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    $repo = New-ScratchRepo
    Add-Example $repo 'good' $goodSource "hello`n"
    Add-Example $repo 'brokenlib' "fn oops() -> i64 {`n    return 1`n" $null $null "reason: claims to compile but does not`n"
    $result = Invoke-Gate $repo
    if ($result.Exit -eq 0) {
        $failures.Add('a compile-only example that does not compile did not fail the gate')
    } elseif ($result.Text -notmatch 'brokenlib') {
        $failures.Add("the gate failed but did not name 'brokenlib'")
    } else {
        Write-Host '  ok: a compile-only example that does not compile fails'
    }
    if (-not $KeepScratch) { Remove-Item -Recurse -Force $repo -ErrorAction SilentlyContinue }

    if ($failures.Count -gt 0) {
        Write-Host ''
        foreach ($failure in $failures) { Write-Host "examples-gate-red-test: FAILED: $failure" }
        exit 1
    }
    Write-Host ''
    Write-Host 'examples-gate-red-test: the examples gate reports every one of the seven ways it can be wrong'
    exit 0
} finally {
    if ($KeepScratch) { Write-Host "examples-gate-red-test: scratch repositories kept under $env:TEMP" }
}
