# miko-identity.ps1 - say which artifact a reading was taken from, without ever throwing.
#
# Why this is a library and not three lines inside difftest.ps1.
#
# The first attempt at this feature was inlined into the summary path and took the whole script down:
# a path variable was still $null at that point, `Split-Path $null` threw under
# $ErrorActionPreference='Stop', and difftest printed no summary line at all. The result did not say
# "I do not know what I measured" - the result ceased to exist. A diagnostic must never be able to
# destroy the finding it is attached to.
#
# So every component here is computed independently and falls back to `unknown`. `unknown` is printed,
# never omitted: an omitted field reads as agreement, and the whole point of the line is to distinguish
# agreement from ignorance.
#
# States, named rather than described:
#
#   current       the binary's commit is HEAD
#   STALE-BUILD   the binary's commit is not HEAD: expected after a commit, not a failure
#   INCONSISTENT  BUILDINFO and --version disagree: the file was refreshed after the binary was built,
#                 so no provenance claim about the binary can be trusted
#   unknown       not measured

function Get-MikoCommitFromVersion {
    <#
    .SYNOPSIS
    The commit string a binary prints, or 'unknown'. Never throws.
    #>
    param([string]$Exe)
    if (-not $Exe -or -not (Test-Path -LiteralPath $Exe)) { return 'unknown' }
    try {
        $out = (& $Exe --version 2>&1 | Out-String)
        $m = [regex]::Match($out, 'commit:\s*(\S+)')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch { }
    return 'unknown'
}

function Get-MikoCommitFromBuildInfo {
    <#
    .SYNOPSIS
    The commit string recorded in a BUILDINFO file, or 'unknown'. Never throws.
    #>
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return 'unknown' }
    try {
        $m = [regex]::Match((Get-Content -LiteralPath $Path -Raw -ErrorAction Stop), '(?m)^\s*commit:\s*(\S+)')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch { }
    return 'unknown'
}

function Get-MikoHeadCommit {
    <#
    .SYNOPSIS
    HEAD of a repository as a short sha, or 'unknown'. Never throws.
    #>
    param([string]$RepoRoot)
    if (-not $RepoRoot -or -not (Test-Path -LiteralPath $RepoRoot)) { return 'unknown' }
    try {
        $out = (& git -C $RepoRoot rev-parse --short=12 HEAD 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $out -match '^[0-9a-f]{7,}$') { return $out }
    } catch { }
    return 'unknown'
}

function Get-MikoBuildState {
    <#
    .SYNOPSIS
    One of current / STALE-BUILD / INCONSISTENT / unknown, from two commits and HEAD.

    .DESCRIPTION
    INCONSISTENT outranks STALE-BUILD: if the file and the binary disagree, the binary's recorded
    origin is not a fact at all, and reporting "merely stale" would understate it. Both unknown
    commits produce unknown rather than a guess, because "they differ" cannot be concluded from
    "one of them is missing".
    #>
    param([string]$VersionCommit, [string]$BuildInfoCommit, [string]$Head)

    $clean = { param($c) if (-not $c) { 'unknown' } else { $c -replace '-dirty$', '' } }
    $v = & $clean $VersionCommit
    $b = & $clean $BuildInfoCommit
    $h = & $clean $Head

    if ($v -eq 'unknown' -or $b -eq 'unknown') { return 'unknown' }
    if ($v -ne $b) { return 'INCONSISTENT' }
    if ($h -eq 'unknown') { return 'unknown' }
    if ($h.StartsWith($v) -or $v.StartsWith($h)) { return 'current' }
    return 'STALE-BUILD'
}

function Get-MikoIdentityLine {
    <#
    .SYNOPSIS
    The one line to print beside a result: what was measured, and whether it is HEAD.

    .DESCRIPTION
    -HeadOverride exists so a test can move HEAD and require STALE-BUILD to appear without rebuilding
    anything. Without a seam like this, the STALE-BUILD branch is only reachable on the day the binary
    happens to be stale - which is to say, it is a check nobody has ever seen speak.

    Returns a string. It does not write to the host, so a caller cannot lose its own output to a
    failure in here, and does not throw.
    #>
    param(
        [string]$CppExe,
        [string]$RepoRoot,
        [string]$BuildInfoPath,
        [string]$SelfExe,
        [string]$IrValidator,
        [string]$HeadOverride
    )

    $head = if ($HeadOverride) { $HeadOverride } else { Get-MikoHeadCommit -RepoRoot $RepoRoot }
    $vCommit = Get-MikoCommitFromVersion -Exe $CppExe
    $bCommit = Get-MikoCommitFromBuildInfo -Path $BuildInfoPath
    $state = Get-MikoBuildState -VersionCommit $vCommit -BuildInfoCommit $bCommit -Head $head

    $cppName = if ($CppExe) { Split-Path -Leaf $CppExe } else { 'unknown' }
    $selfName = if ($SelfExe -and (Test-Path -LiteralPath $SelfExe)) {
        try { "{0}@{1}" -f (Split-Path -Leaf $SelfExe), (Get-FileHash -LiteralPath $SelfExe -Algorithm SHA256).Hash.Substring(0, 12).ToLower() }
        catch { 'unknown' }
    } else { 'unknown' }

    $irName = 'unknown'
    if ($IrValidator -and (Test-Path -LiteralPath $IrValidator)) {
        try {
            $first = (& $IrValidator --version 2>&1 | Select-Object -First 1 | Out-String)
            $m = [regex]::Match($first, 'clang version (\S+)')
            if ($m.Success) { $irName = "clang $($m.Groups[1].Value)" }
        } catch { }
    }

    return ("cpp={0} @{1} (HEAD {2}, {3}) . self={4} . ir={5}" -f $cppName, $vCommit, $head, $state, $selfName, $irName)
}

function Get-MikoBehindCount {
    <#
    .SYNOPSIS
    How many commits HEAD is ahead of the given commit, or $null when it cannot be counted.

    .DESCRIPTION
    "different" and "eight commits behind" are different situations: the first can be a commit made
    a minute ago, the second means every reading is against an older tree. A count is the difference
    between a warning and a number someone can act on.
    #>
    param([string]$RepoRoot, [string]$Commit)
    if (-not $RepoRoot -or -not $Commit -or $Commit -eq 'unknown') { return $null }
    # A -dirty commit must not silence the measurement. The dirty suffix says the tree differed from the
# commit when the binary was built; that makes the reading weaker, not unmeasurable, and dropping the
# whole staleness section because of it turned "harder to trust" into "nothing to report". Measured:
# a rebuilt binary stamped 3a22d89652d8-dirty made every count below return $null, and the identity line
# silently lost the section that exists to say how old the binary is.
    $Commit = $Commit -replace '-dirty$', ''
    try {
        $out = (& git -C $RepoRoot rev-list --count "$Commit..HEAD" 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $out -match '^\d+$') { return [int]$out }
    } catch { }
    return $null
}

function Get-MikoCmakeBuildLogicChanges {
    <#
    .SYNOPSIS
    Count changed lines in a CMakeLists diff that affect the build, as opposed to registering tests.

    .DESCRIPTION
    A stale binary is not one thing. If the commits between the binary and HEAD only touched test
    registration, every reading on that binary is still valid for the compiler's behaviour, and
    sending someone to rebuild for six minutes teaches them to ignore the warning. If they touched the
    build or the sources, the readings describe a tree that no longer exists.

    A prefix filter on file names cannot make that distinction, because CMakeLists.txt is where test
    registration lives too. And a keyword filter on lines cannot either: `add_test(` opens a block
    whose continuation lines contain no keyword at all, so a line-based scan classifies them as
    unclassified and a lenient default would call them build logic.

    So this walks the diff and tracks block depth: a change is registration when it lies inside an
    add_test / set_tests_properties block (or is a comment), and build logic otherwise.
    #>
    param([string]$DiffText)

    if (-not $DiffText) { return 0 }

    $depth = 0
    $inRegistration = $false
    $count = 0

    foreach ($line in ($DiffText -split "`r?`n")) {
        if ($line -notmatch '^[+-]' -or $line -match '^(\+\+\+|---)') { continue }
        $body = $line.Substring(1)
        $trimmed = $body.Trim()

        # Comments never affect the build.
        if ($trimmed.StartsWith('#')) { continue }

        if ($depth -eq 0) {
            if ($trimmed -match '^(add_test|set_tests_properties)\s*\(') { $inRegistration = $true }
            elseif ($trimmed -match '^(target_\w+|add_library|add_executable|add_custom_command|add_custom_target|add_dependencies|add_subdirectory|execute_process|set_target_properties|configure_file|install|include_directories|set\s*\(|option\s*\(|find_package|include\s*\()') { $inRegistration = $false; $count++; continue }
            else {
                # A bare continuation or closing line outside a registration block is part of whatever
                # block it sits in; treat it as build logic only if it carries a directive.
                if ($trimmed -match '[A-Za-z_]+\s*\(') { $count++ }
                continue
            }
        }

        # inside a block: track parentheses, and count only if it is build logic
        if (-not $inRegistration) { $count++ }
        $open = ([regex]::Matches($body, '\(')).Count
        $close = ([regex]::Matches($body, '\)')).Count
        $depth += ($open - $close)
        if ($depth -le 0) { $depth = 0; $inRegistration = $false }
        continue
    }
    return $count
}

function Get-MikoArtifactRelevantCount {
    <#
    .SYNOPSIS
    How many changed files between two commits can change what the compiler binary does.

    .DESCRIPTION
    Conservative on purpose: an unknown path counts as relevant, because the cost of an unnecessary
    rebuild is six minutes and the cost of a wrong "readings are valid" is every reading in the run.

    CMakeLists.txt is judged by tools/lib's Get-MikoCmakeBuildLogicChanges rather than by name: test
    registration in that file changes no artifact, so including it would make every test-only commit
    look like a reason to rebuild.
    #>
    param([string]$RepoRoot, [string]$FromCommit)

    if (-not $RepoRoot -or -not $FromCommit -or $FromCommit -eq 'unknown') { return $null }
        $FromCommit = $FromCommit -replace '-dirty$', ''


    $files = @()
    try {
        $files = @(& git -C $RepoRoot diff --name-only "$FromCommit..HEAD" 2>&1 | Where-Object { $_ -and $_ -notmatch '^\s*$' })
        if ($LASTEXITCODE -ne 0) { return $null }
    } catch { return $null }

    $relevant = 0
    foreach ($f in $files) {
        $path = $f.Trim()
        if ($path -eq 'CMakeLists.txt') {
            try {
                $diff = (& git -C $RepoRoot diff -U0 "$FromCommit..HEAD" -- CMakeLists.txt 2>&1 | Out-String)
                if ((Get-MikoCmakeBuildLogicChanges -DiffText $diff) -gt 0) { $relevant++ }
            } catch { $relevant++ }   # unknown counts as relevant
            continue
        }
        # Source and build inputs. docs/, tools/, tests/, examples/ cannot change the binary itself.
        if ($path -match '^(src|include|runtime|compiler|stdlib|cmake|packages)/' -or $path -match '^CMakeLists\.txt$') { $relevant++ }
    }
    return $relevant
}
function Get-MikoReadingRelevantCount {
    <#
    .SYNOPSIS
    How many changed files can change what a difftest reading means.

    .DESCRIPTION
    "artifact-relevant" without a subject is an incomplete claim, and this one gets quoted. difftest
    measures more than the driver binary:

      the cpp column      depends on src/ and include/ - what miko.exe does
      the generated program depends on runtime/ - what the program does once compiled
      the self column     depends on compiler/*.miko and dist/miko.exe - the bootstrap path
      the expectations    depend on tests/

    So a change to runtime/ leaves miko.exe's identity untouched while making every runtime-dependent
    reading stale. Reporting the driver's dependency set and calling the readings valid would be
    narrower than the sentence it appears in.
    #>
    param([string]$RepoRoot, [string]$FromCommit)

    if (-not $RepoRoot -or -not $FromCommit -or $FromCommit -eq 'unknown') { return $null }
        $FromCommit = $FromCommit -replace '-dirty$', ''


    $files = @()
    try {
        $files = @(& git -C $RepoRoot diff --name-only "$FromCommit..HEAD" 2>&1 | Where-Object { $_ -and $_ -notmatch '^\s*$' })
        if ($LASTEXITCODE -ne 0) { return $null }
    } catch { return $null }

    $relevant = 0
    foreach ($f in $files) {
        $path = $f.Trim()
        if ($path -eq 'CMakeLists.txt') {
            try {
                $diff = (& git -C $RepoRoot diff -U0 "$FromCommit..HEAD" -- CMakeLists.txt 2>&1 | Out-String)
                if ((Get-MikoCmakeBuildLogicChanges -DiffText $diff) -gt 0) { $relevant++ }
            } catch { $relevant++ }
            continue
        }
        if ($path -match '^(src|include|runtime|compiler|stdlib|cmake|packages|tests|examples)/') { $relevant++ }
    }
    return $relevant
}
