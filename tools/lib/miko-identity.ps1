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
    if ($Commit -match '-dirty$') { return $null }
    try {
        $out = (& git -C $RepoRoot rev-list --count "$Commit..HEAD" 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $out -match '^\d+$') { return [int]$out }
    } catch { }
    return $null
}