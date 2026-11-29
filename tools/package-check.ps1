# package-check.ps1 - is the installed tree complete, and does it agree with itself?
#
# An install test that only asks "does the file exist" answers a weaker question than it
# appears to. A zero-length runtime source, a link script truncated by a failed copy, a
# stdlib directory reduced to one file - all exist, and all produce a package that
# installs cleanly and then cannot compile anything. So this reads every file it checks
# and fails on an empty one.
#
# The expected list is not written here. install() in CMakeLists.txt derives the layout
# from MIKO_INSTALL_FILES and install() calls, and CPack archives that tree; a third list
# in this script would be a copy that drifts. Instead, this checks the properties that
# must hold whatever the list says, plus the specific files whose absence makes the
# binary inert.
#
#   pwsh -NoProfile -File tools/package-check.ps1 -Prefix <installed-dir>
#   pwsh -NoProfile -File tools/package-check.ps1 -Archive miko-0.2.0-Windows-AMD64.zip
#
# Exit codes: 0 complete and self-consistent, 1 a check failed OR could not run.
#
# Exit 78 is deliberately not used. ctest renders a 78 as Skipped and exits 0, so a missing
# prerequisite turns into a green run that measured nothing - the exact failure mode this
# project spent several rounds removing from difftest and dwarfcheck. A missing prerequisite
# is a failure here, and it names what to run next. Excluding this test is a decision made
# on the command line (ctest -LE packaging), which shows up in a log, rather than a return
# code, which does not.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Prefix = '',
    [string]$Archive = '',
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'package-check.ps1 - verify an installed miko tree is complete.'
    Write-Host ''
    Write-Host '  -Prefix <dir>    check an installed tree'
    Write-Host '  -Archive <file>  unpack an archive to a temporary directory and check that'
    Write-Host ''
    Write-Host 'Exit codes: 0 ok, 1 failed, 78 nothing to check (EX_CONFIG).'
    exit 0
}

$failures = New-Object System.Collections.Generic.List[string]
$temp = $null

if ($Archive) {
    if (-not (Test-Path -LiteralPath $Archive)) {
        Write-Host "package-check: EX_CONFIG: no archive at $Archive"
        Write-Host '  build one first: cd <build> && cpack -C Release'
        exit 1
    }
    $temp = Join-Path ([System.IO.Path]::GetTempPath()) ("miko-pkg-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $temp | Out-Null
    try {
        Expand-Archive -LiteralPath $Archive -DestinationPath $temp -Force
    } catch {
        Write-Host "package-check: FAILED: cannot expand $Archive : $($_.Exception.Message)"
        exit 1
    }
    # Archives contain a single top-level directory named after the package.
    $entries = @(Get-ChildItem -LiteralPath $temp -Directory)
    if ($entries.Count -ne 1) {
        $failures.Add("archive has $($entries.Count) top-level directories, expected 1")
        $Prefix = $temp
    } else {
        $Prefix = $entries[0].FullName
    }
}

if (-not $Prefix) {
    Write-Host 'package-check: EX_CONFIG: pass -Prefix or -Archive'
    Write-Host '  install first: cmake --install <build> --config Release --prefix <dir>'
    exit 1
}
if (-not (Test-Path -LiteralPath $Prefix)) {
    Write-Host "package-check: EX_CONFIG: no directory at $Prefix"
    Write-Host "  install first: cmake --install <build> --config Release --prefix $Prefix"
    exit 1
}

# ---- the files whose absence makes the binary inert -------------------------------
#
# Not a full manifest: these are the paths the compiler resolves relative to itself at
# run time. Miss one and the package installs without complaint and then fails on the
# first program the user tries, which is the worst time to discover it.
$required = [ordered]@{
    'miko.toolchain'         = 'tells the compiler which link script to drive'
    'runtime/miko_runtime.c' = 'linked into every program'
    'runtime/miko_runtime.h' = 'the runtime header the link script includes'
    'stdlib/core'            = 'the standard library the compiler imports from'
    'compiler'               = 'the sources --self reads'
    'BUILDINFO'              = 'what produced this binary'
}

foreach ($rel in $required.Keys) {
    $path = Join-Path $Prefix $rel
    if (-not (Test-Path -LiteralPath $path)) {
        $failures.Add("missing $rel ($($required[$rel]))")
        continue
    }
    $item = Get-Item -LiteralPath $path
    if ($item.PSIsContainer) {
        # A directory counts as present only if it holds something. An empty stdlib/core
        # passes Test-Path and fails every import.
        $children = @(Get-ChildItem -LiteralPath $path -Recurse -File)
        if ($children.Count -eq 0) {
            $failures.Add("$rel exists but is empty ($($required[$rel]))")
        }
    } elseif ($item.Length -eq 0) {
        $failures.Add("$rel exists but is zero bytes ($($required[$rel]))")
    }
}

# The link script and the binary have platform-dependent names, so they are located by
# shape rather than by a literal that would be wrong on one of the two platforms.
$linkScripts = @(Get-ChildItem -LiteralPath $Prefix -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^miko-link\.(bat|sh)$' })
if ($linkScripts.Count -eq 0) {
    $failures.Add('no miko-link.bat or miko-link.sh beside the binary')
} elseif ($linkScripts.Count -gt 1) {
    # Both present means the platform filter in install() did not apply, and one of them
    # is a script the shell on this platform cannot run.
    $failures.Add("both link scripts were installed: $($linkScripts.Name -join ', ')")
} else {
    $script = $linkScripts[0]
    if ($script.Length -eq 0) { $failures.Add("$($script.Name) is zero bytes") }
    # The toolchain descriptor must name the script that actually shipped. A package
    # whose miko.toolchain points at miko-link.sh while only the .bat was installed has
    # a descriptor that cannot be followed.
    $descriptor = Join-Path $Prefix 'miko.toolchain'
    if (Test-Path -LiteralPath $descriptor) {
        $named = (Get-Content -LiteralPath $descriptor -Raw).Trim()
        $named = $named -replace '^\./|^\.\\', ''
        $named = Split-Path -Leaf $named
        if ($named -ne $script.Name) {
            $failures.Add("miko.toolchain names '$named' but the package contains '$($script.Name)'")
        }
    }
}

# The binary sits at the package root, beside runtime/ and stdlib/, because the compiler
# resolves those relative to itself. Looking under bin/ would both miss a correct package
# and bless an incorrect one, so the expected location is asserted rather than searched.
$binaries = @(Get-ChildItem -LiteralPath $Prefix -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^miko(\.exe)?$' })
if ($binaries.Count -ne 1) {
    $failures.Add("expected exactly one miko binary at the package root, found $($binaries.Count)")
}
# A binary under bin/ means the install layout drifted from what the compiler expects.
$misplaced = @(Get-ChildItem -LiteralPath (Join-Path $Prefix 'bin') -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^miko(\.exe)?$' })
if ($misplaced.Count -gt 0) {
    $failures.Add("the binary is under bin/, where it cannot find runtime/ or stdlib/")
}

# ---- the package agrees with the binary about the version -----------------------
#
# CPACK_PACKAGE_VERSION is set from MIKO_VERSION, the same variable --version and
# BUILDINFO read. "The same variable" is a claim that can be tested, and the whole point
# of one source is that it stays true when someone bumps the version in a hurry.
if ($binaries.Count -eq 1) {
    $binary = $binaries[0].FullName
    try {
        $versionOut = & $binary --version 2>&1 | Out-String
        $versionExit = $LASTEXITCODE
    } catch {
        $failures.Add("$($binaries[0].Name) could not be run: $($_.Exception.Message)")
        $versionOut = ''
        $versionExit = 1
    }
    if ($versionExit -ne 0) {
        $failures.Add("$($binaries[0].Name) --version exited $versionExit")
    }

    $declared = $null
    if ($versionOut -match 'miko\s+(\d+(?:\.\d+)*)') { $declared = $Matches[1] }

    $fromBuildInfo = $null
    $buildInfoPath = Join-Path $Prefix 'BUILDINFO'
    if (Test-Path -LiteralPath $buildInfoPath) {
        foreach ($line in (Get-Content -LiteralPath $buildInfoPath)) {
            if ($line -match '^\s*version\s*:\s*(\S+)') { $fromBuildInfo = $Matches[1] }
        }
    }

    if (-not $declared) {
        $failures.Add('the binary does not report a version')
    }
    if (-not $fromBuildInfo) {
        $failures.Add('BUILDINFO does not report a version')
    }
    if ($declared -and $fromBuildInfo -and $declared -ne $fromBuildInfo) {
        $failures.Add("binary says version $declared, BUILDINFO says $fromBuildInfo")
    }

    # The archive name carries the version too, and it comes from CPack. When checking an
    # archive, that is the third consumer and it has to agree.
    if ($Archive -and $declared) {
        $archiveName = Split-Path -Leaf $Archive
        if ($archiveName -notmatch [regex]::Escape($declared)) {
            $failures.Add("archive name '$archiveName' does not contain version $declared")
        }
    }
}

if ($temp -and (Test-Path -LiteralPath $temp)) { Remove-Item -Recurse -Force $temp -ErrorAction SilentlyContinue }

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "package-check: FAILED: $f" }
    Write-Host "package-check: $($failures.Count) problems in $Prefix"
    exit 1
}

if ($Json) {
    [pscustomobject]@{
        prefix = $Prefix
        binary = $(if ($binaries.Count -eq 1) { $binaries[0].FullName } else { $null })
        ok     = $true
    } | ConvertTo-Json -Depth 3
} else {
    Write-Host "package-check: $($required.Count) required paths present and non-empty, link script consistent, version agrees"
    Write-Host "package-check:   prefix $Prefix"
}
exit 0
