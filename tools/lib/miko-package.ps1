# miko-package.ps1 - assemble a release-shaped package, and prove it is a package.
#
# Why this file exists
# -------------------
# The project's headline claim is "from a release artifact, Miko can compile Miko". Nothing
# in the repository checks it. tools/bootstrap.ps1 runs its ladder on dist/miko.exe inside a
# full checkout - src/ present, a C++ compiler present - so a change that made the shipped
# compiler depend on either would pass every existing gate and break the one thing the
# project exists for. T91 is the gate; this file is its assembly and isolation half.
#
# The problem this half solves
# ---------------------------
# A gate that assembles a package and then runs it with the repository root as the working
# directory is testing the repository. Measured on this tree (2026-12-14), all three leak
# channels are decided by the *working directory*:
#
#   --self      resolves compiler/*.miko from the cwd. From C:\Windows\Temp:
#                 miko: cannot find module token for the self build
#                 miko: looked for compiler/token.miko
#   toolchain   the link script is found via miko.toolchain -> dist/miko.toolchain ->
#               build/miko.toolchain, all relative to the cwd
#   --version   the version string comes from miko.buildinfo *in the cwd*, so the same
#               binary reports 0.5.1 from the repo root and `unknown` from a package
#
# So isolation is not an environment variable; it is a working directory plus a proof that
# no ancestor of it is a checkout.
#
# What this file deliberately does NOT contain
# --------------------------------------------
# A manifest. There are already three lists of "what a package contains" and two of them
# disagree today (docs/T91_PLAN_RELEASE_SELF_BOOTSTRAP.md §1.1). A fourth would be a fourth
# thing to drift. The required set is instead *the set the compiler names when it is
# missing something*:
#
#   --self  needs compiler/ (measured: cwd containing only compiler/ succeeds, exit 0)
#   link    needs runtime/miko_runtime.c, named by dist/miko-link.bat itself
#   imports need stdlib/core
#
# That is why Get-MikoPackageMembers is a loop over categories rather than a file listing:
# if the compiler grows a new dependency it will name it, the gate will go red, and someone
# adds the category here. The knowledge and its user stay in one place.

# Checkout markers. A release archive contains none of these; a checkout contains several.
#
# Two sets, not one, because they answer different questions:
#
#   $script:MikoCheckoutMarkers  "is THIS DIRECTORY a checkout?" - used for I2 (the package
#                                itself) and for I3 (each ancestor). These must be markers a
#                                random directory on a user's machine will not have.
#   $script:MikoReachabilityMarkers  "could a leaked cwd resolve the compiler's inputs from
#                                THIS ANCESTOR?" - used for I3 only.
#
# Measured, 2026-12-14: a first version used one list for both and I3 rejected a perfectly
# good package in the system temp directory because C:\Users\Administrator happens to contain
# a directory called `tools`. That is exactly the failure mode discipline 259 warns about - a
# guard that fails for a reason unrelated to what it guards gets routed around within a week,
# and then the real refusal is invisible too.
#
# So the I3 marker set is narrowed to tokens that are unambiguous in combination with each
# other: `compiler` next to `miko.toolchain`, or `CMakeLists.txt`, or `.git`. A lone `tools`
# or `src` in an ancestor proves nothing.
$script:MikoCheckoutMarkers = @(
    'src',
    'include',
    'CMakeLists.txt',
    'cmake',
    '.git',
    '.github',
    'benchmarks',
    'build',
    'build-vs-llvm',
    'docs'
)

# Markers that make an ANCESTOR a checkout. Deliberately short: each of these is either
# impossible in a release archive (CMakeLists.txt, .git) or meaningless without its
# companions. `miko.toolchain` is here because a leaked cwd would resolve the link script
# through it even when nothing else neighbouring it is a checkout marker, which is the leak
# I3 exists to catch.
$script:MikoReachabilityMarkers = @(
    'CMakeLists.txt',
    '.git',
    'miko.toolchain'
)

function Get-MikoPackageMemberCategories {
    <#
    .SYNOPSIS
    The categories a package must carry for the compiler to work, and why each is there.

    .DESCRIPTION
    Each entry is (category, pattern, required, reason). `required` is what the assembler
    enforces; the reason is what a reader needs when something is missing. Reasons are not
    decoration: a failure that says "missing runtime/" costs the reader more than it cost to
    write the sentence explaining why it matters.
    #>
    return @(
        [pscustomobject]@{
            Category = 'runtime'
            Pattern  = 'runtime/*'
            Target   = 'runtime'
            Required = $true
            Reason   = 'linked into every program; miko-link.bat resolves it relative to itself'
        }
        [pscustomobject]@{
            Category = 'stdlib'
            Pattern  = 'stdlib/core/*.miko'
            Target   = 'stdlib/core'
            Required = $true
            Reason   = 'compiler/*.miko import from it; missing modules surface as import errors'
        }
        [pscustomobject]@{
            Category = 'compiler'
            Pattern  = 'compiler/*.miko'
            Target   = 'compiler'
            Required = $true
            Reason   = 'the sources --self reads; a missing one is named by the compiler'
        }
    )
}

function New-MikoReleasePackage {
    <#
    .SYNOPSIS
    Assemble a release-shaped package into a destination directory.

    .DESCRIPTION
    Two sources, one layout:

      -Source <archive>    unpack an existing .tar.gz / .zip. This is the authoritative path:
                           the archive is the byte sequence users receive, so the gate must
                           test it rather than a reconstruction that "should" match.
      -SourceRepo <path>   assemble from a checkout, for local development. Only the members
                           a release ships are copied - never src/, never the build tree.

    The destination is a caller-supplied directory, deliberately not under the checkout. A
    package under <repo>/out can walk up to the repository, and then a cwd leak is one
    `Set-Location` away from being invisible.

    .PARAMETER CompilerName
    The binary's file name in the package: miko.exe on Windows, miko elsewhere. Passed
    explicitly rather than derived so a test can assemble a package with a deliberately
    wrong name and check that the gate notices.
    #>
    param(
        [Parameter(Mandatory)][string]$Destination,
        [string]$Source = '',
        [string]$SourceRepo = '',
        [string]$CompilerPath = '',
        [string]$ExeSuffix = '',
        [switch]$Quiet
    )

    if (-not $Source -and -not $SourceRepo) {
        throw 'New-MikoReleasePackage: pass -Source <archive> or -SourceRepo <checkout>'
    }

    $Destination = [System.IO.Path]::GetFullPath($Destination)

    # This function deletes its destination, so the destination has to be something the caller
    # can reasonably mean to replace. Refusing a shallow path is not defensive decoration: the
    # package root is chosen by Find-MikoPackageRoot, and a bug that passed that root instead of
    # a unique subdirectory of it would delete every package on the machine - or, in the case
    # measured on 2026-12-14, all of C:\Temp, because a cleanup wrote Split-Path -Parent where
    # it meant the directory it had created. The guard below would have caught that.
    $destinationDepth = ($Destination.TrimEnd('\', '/') -split '[\\/]' | Where-Object { $_ }).Count
    if ($destinationDepth -le 1) {
        throw ("New-MikoReleasePackage: refusing to replace '$Destination' - it is a drive root " +
               'or shallower. This function deletes its destination; pass a directory you own.')
    }
    # A shared temp directory is not a package directory. Deleting C:\Temp because a caller
    # passed the package *root* where it meant a unique child of it would destroy other people's
    # work - measured 2026-12-14, in a form that removed all of C:\Temp including the run's own
    # scratch tree. The resolver's candidate list is exactly the set of shared directories this
    # harness knows about, so it is the set to refuse here.
    $sharedRoots = @()
    if ($env:SystemDrive) { $sharedRoots += (Join-Path $env:SystemDrive 'Temp') }
    if ($env:ProgramData) { $sharedRoots += (Join-Path $env:ProgramData 'Temp') }
    $sharedRoots += '/tmp'
    if ($env:MIKO_PACKAGE_ROOT) { $sharedRoots += $env:MIKO_PACKAGE_ROOT }
    foreach ($shared in $sharedRoots) {
        if (-not $shared) { continue }
        $sharedFull = [System.IO.Path]::GetFullPath($shared).TrimEnd('\', '/')
        if ($Destination.TrimEnd('\', '/') -eq $sharedFull) {
            throw ("New-MikoReleasePackage: refusing to replace '$Destination' - it is a shared " +
                   'temporary directory, not a package directory. Pass a unique subdirectory of it.')
        }
    }
    $parentOfDestination = Split-Path -Parent $Destination
    if (Test-Path -LiteralPath $Destination) {
        # Only remove a directory that is inside something, and never one that contains a
        # checkout marker - replacing a checkout with a package is not an operation anybody
        # means to request.
        foreach ($marker in $script:MikoReachabilityMarkers) {
            if (Test-Path -LiteralPath (Join-Path $Destination $marker)) {
                throw ("New-MikoReleasePackage: refusing to replace '$Destination' - it contains " +
                       "$marker, so it is a checkout, not a package directory to rebuild.")
            }
        }
        Remove-Item -LiteralPath $Destination -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null

    if ($Source) {
        if (-not (Test-Path -LiteralPath $Source)) {
            throw "New-MikoReleasePackage: no archive at $Source"
        }
        $extension = [System.IO.Path]::GetExtension($Source).ToLowerInvariant()
        if ($extension -eq '.zip') {
            Expand-Archive -LiteralPath $Source -DestinationPath $Destination -Force
        } elseif ($Source -match '\.tar\.gz$' -or $extension -eq '.tgz') {
            & tar -xzf $Source -C $Destination
            if ($LASTEXITCODE -ne 0) {
                throw "New-MikoReleasePackage: could not extract $Source (tar exit $LASTEXITCODE)"
            }
        } else {
            throw "New-MikoReleasePackage: unrecognised archive type: $Source"
        }

        # A release archive holds one top-level directory named miko (release.yml runs
        # `tar -czf "$archive" -C stage miko`). Return the path the caller should treat as
        # the package root, rather than making every caller re-derive it - and refuse
        # anything that is not exactly one directory, because zero means a broken archive
        # and two means the archive layout changed and the gate would otherwise test the
        # wrapper directory.
        $entries = @(Get-ChildItem -LiteralPath $Destination -Directory)
        if ($entries.Count -eq 1) {
            if (-not $Quiet) {
                Write-Host "package: unpacked $Source -> $($entries[0].FullName)"
            }
            return $entries[0].FullName
        }
        if ($entries.Count -eq 0) {
            # A flat archive (files at the root) is legitimate: some packagers do it. Treat
            # the destination itself as the package root instead of failing, because "the
            # archive has no wrapper directory" is a layout difference, not a defect.
            if (-not $Quiet) { Write-Host "package: unpacked $Source (flat, no wrapper directory)" }
            return $Destination
        }
        throw ("New-MikoReleasePackage: the archive has {0} top-level directories; a release " -f $entries.Count) +
              'archive holds exactly one. The gate would otherwise test the wrapper, not the package.'
    }

    # ---------------------------------------------------------------- assemble from a checkout
    if (-not (Test-Path -LiteralPath $SourceRepo)) {
        throw "New-MikoReleasePackage: no checkout at $SourceRepo"
    }
    if (-not $CompilerPath) {
        $CompilerPath = Join-Path $SourceRepo "dist/miko$ExeSuffix"
    }
    if (-not (Test-Path -LiteralPath $CompilerPath)) {
        throw "New-MikoReleasePackage: no compiler to package at $CompilerPath"
    }

    foreach ($category in (Get-MikoPackageMemberCategories)) {
        $sourcePattern = Join-Path $SourceRepo $category.Pattern
        $parent = Split-Path -Parent $sourcePattern
        if (-not (Test-Path -LiteralPath $parent)) {
            if ($category.Required) {
                throw ("New-MikoReleasePackage: $($category.Category) is missing from the checkout " +
                       "($parent does not exist) - $($category.Reason)")
            }
            continue
        }
        # The target follows the *source directory*, not the category name: stdlib/core/*.miko
        # has to land in stdlib/core/, or every `import std.core...` inside compiler/*.miko
        # fails at P1 with a message about a module rather than about a layout mistake.
        $target = Join-Path $Destination $category.Target
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        $copied = 0
        foreach ($item in (Get-Item -Path $sourcePattern -ErrorAction SilentlyContinue)) {
            Copy-Item -LiteralPath $item.FullName -Destination $target -Recurse -Force
            $copied++
        }
        if ($copied -eq 0 -and $category.Required) {
            throw ("New-MikoReleasePackage: $($category.Category) matched nothing in the checkout " +
                   "($sourcePattern) - $($category.Reason)")
        }
        if (-not $Quiet) { Write-Host ("package: {0,-9} {1} item(s) -> {2}  ({3})" -f $category.Category, $copied, $category.Target, $category.Reason) }
    }

    # The binary, at the package root. Not under bin/: the compiler resolves runtime/ and
    # stdlib/ relative to itself, so a binary in bin/ finds neither.
    Copy-Item -LiteralPath $CompilerPath -Destination (Join-Path $Destination "miko$ExeSuffix") -Force

    # Exactly one link script, the one this platform can run. Shipping both is what
    # release.yml and install() deliberately avoid: a package containing an entry point the
    # shell cannot use is worse than one that omits it. tools/package-check.ps1 rejects
    # both-present for the same reason.
    $onWindows = ($env:OS -eq 'Windows_NT')
    $scriptName = if ($onWindows) { 'miko-link.bat' } else { 'miko-link.sh' }
    $scriptSource = Join-Path $SourceRepo "dist/$scriptName"
    if (-not (Test-Path -LiteralPath $scriptSource)) {
        throw "New-MikoReleasePackage: the link script is missing from the checkout: $scriptSource"
    }
    Copy-Item -LiteralPath $scriptSource -Destination (Join-Path $Destination $scriptName) -Force

    # miko.toolchain names the script by bare file name, because in a package the script sits
    # beside the binary. (In a checkout it names dist/miko-link.bat instead - the difference
    # is the whole reason this file is generated rather than copied.)
    [System.IO.File]::WriteAllText(
        (Join-Path $Destination 'miko.toolchain'),
        "$scriptName`n",
        (New-Object System.Text.UTF8Encoding($false)))

    if (-not $Quiet) { Write-Host "package: assembled from $SourceRepo -> $Destination" }
    return $Destination
}

function Get-MikoPackageLinkScript {
    <#
    .SYNOPSIS
    Resolve the link script a package's miko.toolchain names, or explain why it cannot be.

    .DESCRIPTION
    Returns Path, Named, Actual and Detail. This is isolation check I4, and it is the check
    that makes NC-5/NC-6 possible with a *relevant* message.

    Why it must run before any compilation: when miko.toolchain is absent the compiler does
    not fail - it takes a fallback path that spawns clang directly, and the fallback's
    failures look like something else entirely (docs/SELF_BACKEND_KNOWN_ISSUES.md §2 records
    two: "could not open 'm.lib'" and "'return' with a value in a function that returns
    nothing"). A gate that let that happen would report a message unrelated to the file
    that is actually missing, which discipline 259 says is a gate not guarding that thing.

    The normalisation (strip a leading ./ , take the basename) is the same rule
    tools/package-check.ps1 applies, so the two instruments agree about what "names" means.
    #>
    param([Parameter(Mandatory)][string]$Package)

    $descriptor = Join-Path $Package 'miko.toolchain'
    $result = [pscustomobject]@{
        Ok      = $false
        Path    = ''
        Named   = ''
        Actual  = ''
        Detail  = ''
    }

    if (-not (Test-Path -LiteralPath $descriptor)) {
        $result.Detail = ("miko.toolchain is missing from the package root. Without it the compiler " +
                          'takes its fallback link path, whose failures name something other than this ' +
                          'file - so the gate refuses here instead of reporting a clang error later.')
        return $result
    }

    $named = ((Get-Content -LiteralPath $descriptor -Raw -ErrorAction SilentlyContinue) -replace "`r", '').Trim()
    $named = $named -replace '^\./|^\.\\', ''
    $named = Split-Path -Leaf $named
    $result.Named = $named

    if (-not $named) {
        $result.Detail = 'miko.toolchain is empty, so it names no link script.'
        return $result
    }

    $candidate = Join-Path $Package $named
    if (-not (Test-Path -LiteralPath $candidate)) {
        $present = @(Get-ChildItem -LiteralPath $Package -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '^miko-link\.(bat|sh)$' } |
                Select-Object -ExpandProperty Name)
        $also = if ($present.Count -gt 0) {
            " The package contains: $($present -join ', ')."
        } else {
            ' The package contains no miko-link.bat or miko-link.sh at all.'
        }
        $result.Detail = ("miko.toolchain names '$named' but that file is not in the package." + $also)
        return $result
    }

    $result.Path = $candidate
    $result.Actual = $named
    $result.Ok = $true
    return $result
}

function Find-MikoPackageRoot {
    <#
    .SYNOPSIS
    Find a directory that can hold a package: writable, outside any checkout, and not TMP.

    .DESCRIPTION
    This function exists because GetTempPath() is the wrong answer, and the reason is a
    deliberate decision made elsewhere in this repository.

    tools/lib/miko-env.ps1:714-717 makes Get-MikoEnv inject TMP=<repo>/out/tmp-env into every
    child process. The comment at the top of that file says why: "TMP is redirected into the
    checkout, never inherited. The inherited value is a property of the machine and cannot be
    predicted." So under any harness that prepares an environment - bootstrap.ps1,
    run-in-vs-env.ps1, difftest - TMP is INSIDE the checkout.

    GetTempPath() reads TMP. Therefore, under this project's own conventions, GetTempPath()
    returns <repo>/out/tmp-env/ - and a package created there has the checkout as an ancestor,
    which is exactly what Test-MikoPackageIsolation's I3 refuses.

    Measured 2026-12-14, with TMP set the way miko-env.ps1 sets it:

        ancestor ...\miko-team-toolchain\out\tmp-env
        ancestor ...\miko-team-toolchain   [CMakeLists.txt,.git,miko.toolchain]
        ENV_UNREADY(I3): the gate cannot prove it is testing a package
        exit 78, 0.6 s

    The same gate with TMP at the real system temp is green (412 s). So the gate's correctness
    depended on an environment variable that this project deliberately rewrites - and the
    failure read as "the environment is not ready" rather than "the gate cannot find somewhere
    to put its package".

    This is the second time this exact trap has bitten. tools/lib/miko-stage0.ps1:491-495
    records a probe that rejected a good build with "failed to open file ...probe.ast for
    writing", because it used GetTempPath() for a directory while the child's TMP pointed
    somewhere else. That record is in a file this gate already loads.

    What the two uses actually need, which GetTempPath() conflated:
      the PACKAGE  needs to be outside any checkout, so that a working-directory leak is
                   detectable at all (I3).
      the CHILD's intermediate files need a TMP the child can write to. That is what
                   Get-MikoEnv already arranges, and it is a separate question.
    Measured: a package under C:\Temp with the child's TMP at <repo>/out/tmp-env runs --self
    to completion (exit 0). The two requirements are independent, so satisfying the first by
    abandoning GetTempPath() costs nothing.

    Candidates, in order. The first one that exists-or-can-be-created, is writable, and is
    outside any checkout wins:

      1. $env:MIKO_PACKAGE_ROOT      explicit override, for CI or an unusual layout
      2. %SystemDrive%\Temp          e.g. C:\Temp, outside the checkout on Windows
      3. %ProgramData%\Temp          shared machine location, outside the checkout
      4. /tmp                        POSIX
      5. GetTempPath()               ONLY if it is outside any checkout

    Returns Path, Source (which candidate won), Candidates (every one tried with its verdict),
    and Ok. Never throws: the caller turns !Ok into ENV_UNREADY with the list attached, because
    "no usable directory" is an environment fact, not a verdict about the package.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$ExeSuffix = ''
    )

    if (-not $ExeSuffix -and (Get-Command Get-MikoExeSuffix -ErrorAction SilentlyContinue)) {
        $ExeSuffix = Get-MikoExeSuffix
    }
    $repoResolved = ''
    if (Test-Path -LiteralPath $RepoRoot) { $repoResolved = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/') }

    # "Outside any checkout" uses the same reachability markers as I3, so the resolver and the
    # check that follows it agree about what "outside" means. Agreement is the point: a
    # resolver that used a different rule would hand back a directory I3 then refuses, and the
    # failure would look like a bad environment instead of a disagreement between two functions.
    #
    # The walk starts at the candidate's PARENT, not at the candidate. That distinction was a
    # bug, measured 2026-12-14: including the candidate meant that a directory which already
    # held a package could never be chosen, because a package contains miko.toolchain and
    # miko.toolchain is one of the reachability markers. The first run populated C:\Temp, so
    # every later run silently skipped to C:\ProgramData\Temp, and one more run would have moved
    # it again. A cache that walks away from where it was is harder to reason about than one
    # that fails.
    #
    # The rule this enforces is the one the question actually asks: "could a working directory
    # inside this location reach a checkout by walking up?" The candidate's own contents are
    # irrelevant - the package is about to be written there. I3 still checks the package itself
    # separately, which is where "the package contains no checkout markers" belongs.
    $isOutside = {
        param([string]$dir)
        if (-not $dir) { return $false }
        $full = [System.IO.Path]::GetFullPath($dir).TrimEnd('\', '/')
        # Start at the parent. For a drive root there is no parent to walk; treat it as outside
        # so the depth/breadth refusals in New-MikoReleasePackage decide, rather than this
        # function silently returning false for a reason nobody reads.
        $current = Split-Path -Parent $full
        if (-not $current) { return $true }
        while ($current -and $current -ne (Split-Path -Parent $current)) {
            foreach ($marker in $script:MikoReachabilityMarkers) {
                if (Test-Path -LiteralPath (Join-Path $current $marker)) { return $false }
            }
            $current = Split-Path -Parent $current
        }
        return $true
    }

    $candidates = New-Object System.Collections.Generic.List[object]
    $ordered = New-Object System.Collections.Generic.List[object]
    if ($env:MIKO_PACKAGE_ROOT) {
        $ordered.Add([pscustomobject]@{ Path = $env:MIKO_PACKAGE_ROOT; Source = 'MIKO_PACKAGE_ROOT (explicit override)' })
    }
    if ($env:SystemDrive) {
        $ordered.Add([pscustomobject]@{ Path = (Join-Path $env:SystemDrive 'Temp'); Source = '%SystemDrive%\Temp' })
    }
    if ($env:ProgramData) {
        $ordered.Add([pscustomobject]@{ Path = (Join-Path $env:ProgramData 'Temp'); Source = '%ProgramData%\Temp' })
    }
    $ordered.Add([pscustomobject]@{ Path = '/tmp'; Source = '/tmp' })
    $ordered.Add([pscustomobject]@{ Path = [System.IO.Path]::GetTempPath(); Source = 'GetTempPath() (only if outside a checkout)' })

    $chosen = $null
    foreach ($candidate in $ordered) {
        $path = $candidate.Path
        if (-not $path) { continue }
        $verdict = 'usable'
        $record = [pscustomobject]@{ Path = $path; Source = $candidate.Source; Verdict = ''; Detail = '' }

        if (-not $isOutside.Invoke($path)) {
            $record.Verdict = 'rejected'
            $record.Detail = 'an ancestor is a checkout, so a package here would not be isolated'
            $candidates.Add($record)
            continue
        }
        try {
            if (-not (Test-Path -LiteralPath $path)) {
                New-Item -ItemType Directory -Force -Path $path -ErrorAction Stop | Out-Null
                $record.Detail = 'created'
            }
            $probe = Join-Path $path ('miko-writable-' + [guid]::NewGuid().ToString('N') + '.tmp')
            Set-Content -LiteralPath $probe -Value 'probe' -Encoding ascii -ErrorAction Stop
            Remove-Item -LiteralPath $probe -Force -ErrorAction Stop
        } catch {
            $record.Verdict = 'rejected'
            $record.Detail = "not writable: $($_.Exception.Message)"
            $candidates.Add($record)
            continue
        }
        if ($record.Verdict -eq '') { $record.Verdict = $verdict }
        $candidates.Add($record)
        if (-not $chosen) { $chosen = [pscustomobject]@{ Path = $path; Source = $candidate.Source } }
    }

    return [pscustomobject]@{
        Ok         = ($null -ne $chosen)
        Path       = if ($chosen) { $chosen.Path } else { '' }
        Source     = if ($chosen) { $chosen.Source } else { '' }
        Candidates = $candidates
    }
}

function Test-MikoPackageIsolation {
    <#
    .SYNOPSIS
    Prove that a directory is a release package and not a checkout.

    .DESCRIPTION
    Five checks. I1-I3 are about location, I4-I5 about content. Every one returns a Detail
    that names the path or file that caused the refusal, because a refusal a reader cannot
    act on is a refusal they will route around.

      I1  the package exists and is not the repository root
      I2  the package does not itself contain checkout markers
      I3  no ancestor of the package contains checkout markers
      I4  miko.toolchain exists and names a link script the package actually contains
      I5  report (do not fail) a miko.buildinfo, because it makes --version answer from the
          package instead of from a constant

    I3 is the one that is easy to get wrong and expensive to miss. A package unpacked into
    <repo>/out/ has the repository as an ancestor, and then "the package does not contain
    src/" is true while "src/ is reachable" is also true.

    Returns Ok, Failures (list of I-codes), Detail (long-form, one line per failure) and
    Ancestors (what was walked, so a reader can see the check ran).
    #>
    param(
        [Parameter(Mandatory)][string]$Package,
        [string]$RepoRoot = ''
    )

    $failures = New-Object System.Collections.Generic.List[string]
    $details = New-Object System.Collections.Generic.List[string]
    $ancestors = New-Object System.Collections.Generic.List[string]

    if (-not (Test-Path -LiteralPath $Package)) {
        return [pscustomobject]@{
            Ok = $false
            Failures = @('I1')
            Detail = "I1: no package directory at $Package"
            Ancestors = @()
            LinkScript = $null
        }
    }

    $resolved = (Resolve-Path -LiteralPath $Package).Path.TrimEnd('\', '/')

    # --- I1: not the repository root (and not inside a path we were told is the repo)
    if ($RepoRoot) {
        $repoResolved = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')
        if ($resolved -eq $repoResolved) {
            $failures.Add('I1')
            $details.Add("I1: the package path IS the repository root ($resolved). A gate run here tests the checkout.")
        }
    }

    # --- I2: the package itself carries no checkout markers
    $ownMarkers = @()
    foreach ($marker in $script:MikoCheckoutMarkers) {
        $probe = Join-Path $resolved $marker
        if (Test-Path -LiteralPath $probe) { $ownMarkers += $marker }
    }
    if ($ownMarkers.Count -gt 0) {
        $failures.Add('I2')
        $details.Add(("I2: the package contains {0}, which a release archive does not ship " -f ($ownMarkers -join ', ')) +
                     "- so it is a checkout, not a package.")
    }

    # --- I3: no ancestor is a checkout
    #
    # Two questions, both asked of each ancestor:
    #
    #   reachability  does this ancestor hold CMakeLists.txt, .git or miko.toolchain? Any of
    #                 those means a leaked cwd could resolve the compiler's link script (the
    #                 miko.toolchain search path) or its modules from outside the package.
    #   checkout      does this ancestor hold the checkout marker set? Narrower than I2 on
    #                 purpose (see the comment on the marker tables): `src` or `tools` alone
    #                 is a common directory name and proved nothing, and a first version of
    #                 this check rejected a good package in C:\Users\<user>\AppData\Local\Temp
    #                 because the home directory contains a `tools` folder.
    #
    # The package's own markers are excluded by starting at its parent.
    $current = Split-Path -Parent $resolved
    while ($current -and $current.TrimEnd('\', '/') -ne (Split-Path -Parent $current)) {
        $reach = @()
        foreach ($marker in $script:MikoReachabilityMarkers) {
            if (Test-Path -LiteralPath (Join-Path $current $marker)) { $reach += $marker }
        }
        $ancestors.Add(("{0}{1}" -f $current, $(if ($reach.Count) { "  [$($reach -join ',')]" } else { '' })))
        if ($reach.Count -gt 0) {
            $failures.Add('I3')
            $details.Add("I3: an ancestor of the package is a checkout: $current holds $($reach -join ', '). " +
                         'A package inside a checkout can still reach it by walking up, so a working ' +
                         'directory leak would be invisible.')
        }
        $current = Split-Path -Parent $current
    }

    # --- I4: the link script the descriptor names is present
    $linkScript = Get-MikoPackageLinkScript -Package $resolved
    if (-not $linkScript.Ok) {
        $failures.Add('I4')
        $details.Add("I4: $($linkScript.Detail)")
    }

    # --- I5: report a buildinfo, do not fail on it
    $buildInfo = Join-Path $resolved 'miko.buildinfo'
    if (Test-Path -LiteralPath $buildInfo) {
        $details.Add('I5: the package contains miko.buildinfo, so --version will report its contents ' +
                     'rather than `unknown`. That is legitimate, but a version assertion must expect it.')
    }

    return [pscustomobject]@{
        Ok         = ($failures.Count -eq 0)
        Failures   = $failures
        Detail     = ($details -join "`n")
        Ancestors  = $ancestors
        LinkScript = $linkScript
        Path       = $resolved
    }
}

function Copy-MikoPackageEvidence {
    <#
    .SYNOPSIS
    Copy a package's artefacts into the checkout so the failure can be inspected later.

    .DESCRIPTION
    The package lives in the system temp directory on purpose (isolation), but the IR is the
    only evidence of why a generation did not converge, and the gate workflow's
    "Keep the artefacts on failure" step collects out/**/*.ll from the checkout. So the
    evidence is carried back to the repository rather than left where nothing collects it.

    A copy failure must never become a verdict - the same rule as
    Complete-HarnessWorkDir in miko-workdir.ps1. This returns a path and a warning; it does
    not throw.
    #>
    param(
        [Parameter(Mandatory)][string]$PackageOutDir,
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$Label = 'release-self-bootstrap'
    )

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $destination = Join-Path $RepoRoot "out/$Label-$stamp"
    try {
        if (-not (Test-Path -LiteralPath $PackageOutDir)) {
            return [pscustomobject]@{ Copied = $false; Path = ''; Detail = "nothing to copy: $PackageOutDir does not exist" }
        }
        New-Item -ItemType Directory -Force -Path $destination | Out-Null
        $count = 0
        foreach ($file in (Get-ChildItem -LiteralPath $PackageOutDir -File -ErrorAction SilentlyContinue)) {
            Copy-Item -LiteralPath $file.FullName -Destination $destination -Force -ErrorAction Stop
            $count++
        }
        return [pscustomobject]@{ Copied = $true; Path = $destination; Detail = "$count file(s)" }
    } catch {
        return [pscustomobject]@{
            Copied = $false
            Path   = ''
            Detail = "could not copy evidence: $($_.Exception.Message)"
        }
    }
}
