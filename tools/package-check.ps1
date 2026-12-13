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
#   pwsh -NoProfile -File tools/package-check.ps1 -Archive miko-0.4.0-Windows-AMD64.zip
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
    # Not GetTempPath(): tools/lib/miko-env.ps1 redirects TMP into the checkout, so a prefix
    # there is inside the repository. That does not break this check (it needs no isolation
    # between a package and a checkout - package-check never compiles the package's sources),
    # but the same trap has been recorded three times in this repository, and a fresh use of it
    # is how it gets recorded a fourth. The unpack directory only has to be writable and
    # disposable; GetTempPath() is acceptable *here* precisely because nothing depends on it
    # being outside anything. Stated so the next reader knows it was considered, not missed.
    $temp = Join-Path ([System.IO.Path]::GetTempPath()) ("miko-pkg-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $temp | Out-Null
    try {
        # Two archive types, because the release ships both: four Unix platforms publish
        # .tar.gz and two Windows platforms publish .zip. Expand-Archive handles only .zip, so
        # a check that knew only .zip could never be pointed at 4/6 of what is actually
        # published - and "the check passes on the two platforms CI happens to run it on" is
        # how a release-path gap survives.
        if ($Archive -match '\.(tar\.gz|tgz)$') {
            & tar -xzf $Archive -C $temp
            if ($LASTEXITCODE -ne 0) {
                Write-Host "package-check: FAILED: cannot extract $Archive (tar exited $LASTEXITCODE)"
                exit 1
            }
        } else {
            Expand-Archive -LiteralPath $Archive -DestinationPath $temp -Force
        }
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
#
# Provenance is NOT in this table, because it can arrive under either of two names and a
# table keyed by exact path can only express one. It is checked below, where the binary's
# own answer decides whether the name the package used was one the binary can read. Putting
# 'BUILDINFO' here is what produced T102: a package satisfied this table with a file the
# self-hosted compiler never opens, and reported `miko unknown` while the check said the
# versions agreed.
$required = [ordered]@{
    'miko.toolchain'         = 'tells the compiler which link script to drive'
    'runtime/miko_runtime.c' = 'linked into every program'
    'runtime/miko_runtime.h' = 'the runtime header the link script includes'
    'stdlib/core'            = 'the standard library the compiler imports from'
    'compiler'               = 'the sources --self reads'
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

    # Run the binary with its working directory set to the PREFIX, not inherited.
    #
    # This is not tidiness. The self-hosted compiler reads its provenance from a file found
    # relative to the *working directory* - compiler/main_ll.miko's build_info_field searches
    # "miko.buildinfo", "dist/miko.buildinfo", "build/miko.buildinfo", "dist/BUILDINFO",
    # "build/BUILDINFO". Without a working directory the child inherited this script's cwd,
    # which is the repository, so the binary read the REPOSITORY's dist/miko.buildinfo and
    # this check compared the repository's version against the package's BUILDINFO while
    # calling it "the binary agrees with its own".
    #
    # Measured 2026-12-14, and it is why this line exists: a package whose BUILDINFO said
    # 7.7.7 was reported as "binary says version 0.5.1, BUILDINFO says 7.7.7" - and 0.5.1 is
    # the repository's version, read from the repository file, by a binary living in the
    # package. The same binary run from the package reports `unknown`, because a release
    # package carries no file it can read.
    #
    # So this assertion had been passing for months against a subject it never ran on: the
    # C++ binary it was really pointed at (cmake --install) does not read any file - its
    # commit is a compile-time -D - so a cwd leak was invisible. The same shape as T81
    # (a self-hosted compiler standing in for the C++ front end) and as the four "a number
    # that measures something else" incidents in GLOBAL_QUEUE.
    try {
        # Push-Location rather than a ProcessStartInfo, because this script is otherwise a
        # plain synchronous script and introducing a second process-launch mechanism here
        # would mean two ways to run the binary. `&` inherits the current location, so the
        # location has to be changed around it.
        Push-Location -LiteralPath $Prefix
        try {
            $versionOut = & $binary --version 2>&1 | Out-String
            $versionExit = $LASTEXITCODE
        } finally {
            Pop-Location
        }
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

    # Two names, because two readers exist and neither can be taught the other's from here:
    #   BUILDINFO       what tools/buildinfo.ps1 and tools/difftest.ps1 read
    #   miko.buildinfo  what the self-hosted compiler itself reads
    #
    # BOTH are read when both are present, and they must agree with each other as well as with
    # the binary. Preferring one and ignoring the other was measured to be wrong on 2026-12-14:
    # miko.buildinfo=7.7.7 with BUILDINFO=8.8.8 passed, because only the first was read. Two
    # files that are supposed to carry the same content and disagree is exactly the drift this
    # whole check exists to catch - it just moved one layer down, from "binary vs file" to
    # "file vs file".
    $provenance = [ordered]@{}
    foreach ($candidateName in @('miko.buildinfo', 'BUILDINFO')) {
        $candidatePath = Join-Path $Prefix $candidateName
        if (-not (Test-Path -LiteralPath $candidatePath)) { continue }
        $version = $null
        $commit = $null
        foreach ($line in (Get-Content -LiteralPath $candidatePath)) {
            if ($line -match '^\s*version\s*:\s*(\S+)') { $version = $Matches[1] }
            if ($line -match '^\s*commit\s*:\s*(\S+)') { $commit = $Matches[1] }
        }
        $provenance[$candidateName] = [pscustomobject]@{ Path = $candidatePath; Version = $version; Commit = $commit }
    }

    # The version the package claims: whichever file reported one. If the two files disagree,
    # that is a failure in its own right and is reported below.
    $fromBuildInfo = $null
    $fromBuildInfoName = ''
    foreach ($name in $provenance.Keys) {
        if ($provenance[$name].Version) { $fromBuildInfo = $provenance[$name].Version; $fromBuildInfoName = $name; break }
    }

    if (-not $declared) {
        # `unknown` is the specific string the compiler returns when it found no provenance
        # file. It is worth naming, because the fix is different from "the binary is broken":
        # the package is missing a file (or has it under a name the compiler does not read).
        if ($versionOut -match 'miko\s+unknown') {
            $failures.Add(("the binary reports 'miko unknown': it found no provenance file in the " +
                           'package. It reads miko.buildinfo from the working directory; a package ' +
                           'carrying only a root BUILDINFO is unreadable to it.'))
        } else {
            $failures.Add('the binary does not report a version')
        }
    }
    if (-not $fromBuildInfo) {
        $failures.Add('the package carries no provenance record: neither miko.buildinfo nor BUILDINFO reports a version (what produced this binary)')
    }
    if ($declared -and $fromBuildInfo -and $declared -ne $fromBuildInfo) {
        $failures.Add("binary says version $declared, $fromBuildInfoName says $fromBuildInfo")
    }

    # The two provenance files must agree with each other. They are written from one variable in
    # CMakeLists, so a disagreement means one was edited, stale, or produced by a different
    # build - all of which make "this package can say what it is" untrue in at least one reader.
    if ($provenance.Contains('miko.buildinfo') -and $provenance.Contains('BUILDINFO')) {
        $a = $provenance['miko.buildinfo']
        $b = $provenance['BUILDINFO']
        if ($a.Version -and $b.Version -and $a.Version -ne $b.Version) {
            $failures.Add("miko.buildinfo says version $($a.Version) but BUILDINFO says $($b.Version); they are written from one variable and must agree")
        }
        if ($a.Commit -and $b.Commit -and $a.Commit -ne $b.Commit) {
            $failures.Add("miko.buildinfo says commit $($a.Commit) but BUILDINFO says $($b.Commit); they are written from one variable and must agree")
        }
    }

    # The commit the package claims must appear in what the binary prints. Version is checked
    # above by value; commit is checked by presence, because --version prints it as
    # "commit: <hash>" on its own line and a binary that cannot find its file prints "unknown".
    if ($declared) {
        foreach ($name in $provenance.Keys) {
            $commit = $provenance[$name].Commit
            if (-not $commit) { continue }
            if ($versionOut -notmatch [regex]::Escape($commit)) {
                $failures.Add("$name says commit $commit, and --version does not mention it")
            }
        }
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
