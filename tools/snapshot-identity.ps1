# snapshot-identity.ps1 - what exactly was measured.
#
# Read-only. Prints the identity of the object under measurement so a later reading can be
# attributed to a specific artefact rather than to "the tree, sometime that afternoon".
#
# Why every column exists
# -----------------------
# Two readings of bootstrap diverged this session - one red in 406 s, two green in 390 s - with the
# binary and the test script unchanged as far as anyone could show. We could not settle it, because
# no reading had recorded what it was actually measuring. The remedy is not more care; it is that a
# reading without this block attached is not admissible.
#
#   mtime is deliberately absent. It is not identity: copying a file preserves it (so a rebuilt
#   binary can look untouched) and touching a file changes it (so an untouched binary can look
#   rebuilt). Both directions have already produced false conclusions here.
#
# On "per-directory commit"
# ------------------------
# This repository is a single git working tree. runtime/, compiler/ and stdlib/ do NOT have their
# own commits; they are paths inside one HEAD. So this reports:
#
#     HEAD                 the one commit everything is at
#     <dir> dirty list     git status --porcelain -- <dir>, restricted to that path
#
# and says so explicitly in the output, because a field that reads "runtime/ 9c8bad1" would be read
# by the next person as "the runtime directory has a version called 9c8bad1", and it does not.
#
# Every dirty file also gets its sha256. "dirty = M runtime/miko_runtime.c" cannot detect that the
# dirty file was edited again during the window; a hash can.
#
#   pwsh -NoProfile -File tools/snapshot-identity.ps1 [-RepoRoot .] [-Binary dist/miko.exe]
#
# Exit codes: 0 snapshot printed, 1 the repository could not be read.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Binary = 'dist/miko.exe'
)

$ErrorActionPreference = 'Stop'

function Invoke-Git([string[]]$Arguments) {
    $output = & git -C $RepoRoot @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($output | Out-String).Trim()
}

$head = Invoke-Git @('rev-parse', 'HEAD')
if (-not $head) {
    Write-Host 'snapshot-identity: EX_CONFIG: cannot read HEAD - is this a git working tree?'
    exit 1
}
$headShort = (Invoke-Git @('rev-parse', '--short', 'HEAD'))
$branch = Invoke-Git @('rev-parse', '--abbrev-ref', 'HEAD')
$describe = Invoke-Git @('describe', '--always', '--dirty')

Write-Host '# measurement identity'
Write-Host ''
Write-Host 'This repository is ONE git working tree. runtime/, compiler/ and stdlib/ have no'
Write-Host 'per-directory commits - they are paths inside the single HEAD below. A line reading'
Write-Host '"runtime/ <sha>" anywhere else means "this path was dirty at HEAD <sha>", not "this'
Write-Host 'directory has a version".'
Write-Host ''

Write-Host '## HEAD'
Write-Host ("  commit      {0}" -f $head)
Write-Host ("  short       {0}" -f $headShort)
Write-Host ("  describe    {0}" -f $describe)
Write-Host ("  branch      {0}" -f $branch)
Write-Host ''

Write-Host '## the artefact'
Write-Host '  mtime is not identity and is not reported.'
$binaryPath = if ([System.IO.Path]::IsPathRooted($Binary)) { $Binary } else { Join-Path $RepoRoot $Binary }
if (Test-Path -LiteralPath $binaryPath) {
    $item = Get-Item -LiteralPath $binaryPath
    $hash = (Get-FileHash -LiteralPath $binaryPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-Host ("  {0}" -f $Binary)
    Write-Host ("    sha256    {0}" -f $hash)
    Write-Host ("    size      {0}" -f $item.Length)
} else {
    Write-Host ("  {0}  ABSENT" -f $Binary)
}
Write-Host ''

Write-Host '## per-path state at the commit above'
# The dirty list is per path, and each dirty file carries its own hash so that a second edit during
# a measurement window is detectable rather than invisible.
foreach ($dir in @('runtime', 'compiler', 'stdlib', 'tools', 'src', 'examples', 'packages', 'tests')) {
    $path = Join-Path $RepoRoot $dir
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Host ("  {0,-10}  absent" -f $dir)
        continue
    }
    $status = Invoke-Git @('status', '--porcelain', '--', $dir)
    if (-not $status) {
        Write-Host ("  {0,-10}  clean at {1}" -f $dir, $headShort)
        continue
    }
    $lines = @($status -split "`r?`n" | Where-Object { $_.Trim() })
    Write-Host ("  {0,-10}  DIRTY at {1}  ({2} path(s))" -f $dir, $headShort, $lines.Count)
    foreach ($line in $lines) {
        # porcelain format: XY<space>path
        $code = $line.Substring(0, 2).Trim()
        $file = $line.Substring(3).Trim().Trim('"')
        $filePath = Join-Path $RepoRoot $file
        if (Test-Path -LiteralPath $filePath -PathType Leaf) {
            $fileHash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToLowerInvariant()
            $size = (Get-Item -LiteralPath $filePath).Length
            Write-Host ("    {0,-3} {1}" -f $code, $file)
            Write-Host ("        sha256 {0}  size {1}" -f $fileHash, $size)
        } else {
            Write-Host ("    {0,-3} {1}   (absent - deleted)" -f $code, $file)
        }
    }
}
Write-Host ''

# A whole-tree dirty count, so the snapshot itself can be judged: if this number is large, the
# per-path sections above are the place to look and the reading is against a modified tree.
$allDirty = Invoke-Git @('status', '--porcelain')
$allCount = if ($allDirty) { @($allDirty -split "`r?`n" | Where-Object { $_.Trim() }).Count } else { 0 }
Write-Host '## whole tree'
Write-Host ("  dirty paths  {0}" -f $allCount)
if ($allCount -gt 0) {
    Write-Host '  A reading taken with a dirty tree describes that tree, not the commit. Say so when'
    Write-Host '  reporting it, or the next reader will attribute it to the commit named above.'
}
Write-Host ''
Write-Host '## environment'
Write-Host ("  pwsh         {0}" -f $PSVersionTable.PSVersion)
Write-Host ("  os           {0}" -f [System.Environment]::OSVersion.VersionString)
Write-Host ("  cpu          {0}" -f [System.Environment]::ProcessorCount)
exit 0
