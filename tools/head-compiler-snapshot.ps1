# head-compiler-snapshot.ps1 - export the compiler sources at a git commit into a scratch directory.
#
#   pwsh -NoProfile -File tools/head-compiler-snapshot.ps1 -RepoRoot . [-Commit HEAD] [-OutDir out/head-compiler]
#
# Why this exists.
#
# T38-B requires three inputs for every codegen assertion: (1) the defective product, (2) the product
# after the fix, (3) the defective product with the defect injected by hand. (1) and (3) are only
# obtainable while the defect exists. The moment the fix lands, a validation that builds its inputs
# from the working tree can never be replayed - and a regression test that cannot be replayed is not a
# regression test.
#
# So the defective input is pinned to a commit instead: `-Commit` names the tree, and the exported
# sources are byte-identical every time. A test that uses this snapshot records the commit sha in its
# assertion message, so a failure says which tree produced the expected output.
#
# Four properties, each one deliberate:
#
#   1. Deterministic. Two exports of the same commit are byte-identical, and that is *asserted* by
#      -Verify rather than claimed here.
#   2. Read from git only (`git show <commit>:<path>`), never from the working tree. Reading the
#      working tree would mix in whatever another seat is halfway through editing - which is exactly
#      the situation that produced this tool: compiler/codegen_c.miko was mid-edit and did not
#      compile, so "the defective product" was momentarily unavailable.
#   3. Written under out/ (git-ignored). This is the legitimate shape of a git-ignored input: it is
#      generated deterministically from a committed tree, so it is reproducible. The illegitimate
#      shape is a file that exists on one machine and is required by a gate (docs/ENVIRONMENT.md §14).
#   4. Carries its own provenance: MANIFEST.txt records the commit sha, the path list and each
#      file's sha256, so a reader can tell which tree they are looking at without asking anyone.
#
# Exit: 0 exported (and verified, with -Verify), 1 verification failed, 78 EX_CONFIG when git cannot
# answer for the requested commit.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$Commit = 'HEAD',
    [string]$OutDir = '',
    [string[]]$Path = @('compiler'),
    [switch]$Verify,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'head-compiler-snapshot.ps1 - export compiler sources at a commit, deterministically.'
    Write-Host ''
    Write-Host '  -Commit HEAD|sha   which tree to export (default HEAD)'
    Write-Host '  -OutDir <dir>      where to write (default out/head-compiler)'
    Write-Host '  -Verify            export twice and compare sha256 of every file'
    Write-Host ''
    Write-Host 'Exit: 0 ok, 1 verification failed, 78 no repository or unknown commit.'
    exit 0
}

if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }
if (-not (Test-Path (Join-Path $RepoRoot '.git'))) {
    Write-Host "head-compiler-snapshot: EX_CONFIG: no git repository at '$RepoRoot'"
    exit 78
}

# Resolve the commit to a full sha first. Recording "HEAD" in a manifest is recording a moving target;
# recording the sha is recording a tree.
$sha = (& git -C $RepoRoot rev-parse "$Commit^{commit}" 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or -not $sha) {
    Write-Host "head-compiler-snapshot: EX_CONFIG: cannot resolve '$Commit' to a commit in $RepoRoot"
    exit 78
}

if (-not $OutDir) { $OutDir = Join-Path $RepoRoot 'out/head-compiler' }
if (-not [System.IO.Path]::IsPathRooted($OutDir)) { $OutDir = Join-Path $RepoRoot $OutDir }

# Guard: the destination must not be inside a tracked path. A snapshot written into the working tree
# would be picked up by `git status` and by anyone running a gate over the tree, and the whole point
# of requirement 2 is that the working tree never enters this measurement.
# Compare on rooted paths so the check works whether the caller passed a relative or an absolute
# directory. Substring on the length of the repository path assumed the destination was longer than
# it, which is false for a default like "out/head-compiler".
$rootFull = (Resolve-Path $RepoRoot).Path.TrimEnd('\', '/')
$outFull = if ([System.IO.Path]::IsPathRooted($OutDir)) { [System.IO.Path]::GetFullPath($OutDir) } else { [System.IO.Path]::GetFullPath((Join-Path $rootFull $OutDir)) }
$rel = if ($outFull.Length -gt $rootFull.Length) { $outFull.Substring($rootFull.Length).TrimStart('\', '/') } else { '' }
if (-not $rel.StartsWith('out')) {
    Write-Host "head-compiler-snapshot: EX_CONFIG: -OutDir must be under out/ (got '$outFull')"
    Write-Host '  a snapshot inside a tracked path would be mixed into gate readings.'
    exit 78
}
$OutDir = $outFull

function Export-Snapshot {
    param([string]$Destination)
    if (Test-Path $Destination) { Remove-Item -LiteralPath $Destination -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null

    $paths = & git -C $RepoRoot ls-tree -r --name-only $sha -- @Path
    if ($LASTEXITCODE -ne 0 -or -not $paths) {
        Write-Host "head-compiler-snapshot: EX_CONFIG: '$($Path -join ',')' has no files at $sha"
        exit 78
    }

    $manifest = New-Object System.Collections.Generic.List[string]
    $manifest.Add("# compiler sources exported from git, not from the working tree")
    $manifest.Add("commit: $sha")
    $manifest.Add("requested: $Commit")
    $manifest.Add("paths: $($Path -join ',')")
    $manifest.Add('')

    foreach ($p in $paths) {
        # `git show` on the blob is the only reader here. Not Get-Content, not Copy-Item from the
        # working tree: both would see whatever is currently on disk.
        $blob = & git -C $RepoRoot show ("${sha}:" + $p)
        if ($LASTEXITCODE -ne 0) {
            Write-Host "head-compiler-snapshot: EX_CONFIG: cannot read ${sha}:$p"
            exit 78
        }
        $leaf = Split-Path $p -Leaf
        $target = Join-Path $Destination $leaf
        [System.IO.File]::WriteAllText($target, ($blob -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))
        $h = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifest.Add(("{0}  {1}  {2}" -f $h, $p, (Get-Item $target).Length))
    }

    [System.IO.File]::WriteAllLines((Join-Path $Destination 'MANIFEST.txt'), $manifest, (New-Object System.Text.UTF8Encoding($false)))
    return @($paths)
}

$files = Export-Snapshot -Destination $OutDir
Write-Host "head-compiler-snapshot: exported $($files.Count) file(s) from $sha to $OutDir"

if ($Verify) {
    # Requirement 1, asserted rather than promised: export a second time into a sibling directory and
    # compare every file's sha256. Determinism is the property the three-input T38-B criterion rests
    # on, so it gets a check rather than a sentence.
    $second = $OutDir.TrimEnd('\', '/') + '-verify'
    $null = Export-Snapshot -Destination $second
    $diff = 0
    foreach ($p in $files) {
        $leaf = Split-Path $p -Leaf
        $a = (Get-FileHash -LiteralPath (Join-Path $OutDir $leaf) -Algorithm SHA256).Hash
        $b = (Get-FileHash -LiteralPath (Join-Path $second $leaf) -Algorithm SHA256).Hash
        if ($a -ne $b) { Write-Host "  DIFFERS: $leaf"; $diff++ }
    }
    $ma = (Get-FileHash -LiteralPath (Join-Path $OutDir 'MANIFEST.txt') -Algorithm SHA256).Hash
    $mb = (Get-FileHash -LiteralPath (Join-Path $second 'MANIFEST.txt') -Algorithm SHA256).Hash
    if ($ma -ne $mb) { Write-Host '  DIFFERS: MANIFEST.txt'; $diff++ }
    Remove-Item -LiteralPath $second -Recurse -Force -ErrorAction SilentlyContinue

    if ($diff -gt 0) {
        Write-Host "head-compiler-snapshot: FAILED: $diff file(s) differed between two exports of $sha"
        Write-Host '  a snapshot that is not deterministic cannot be used as a pinned test input'
        exit 1
    }
    Write-Host "head-compiler-snapshot: determinism verified - two exports of $sha are byte-identical"
}

Write-Host "head-compiler-snapshot: commit $sha"
exit 0
