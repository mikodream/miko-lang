# checksums-tamper-test.ps1 - a one-byte change to a published archive must be detectable.
#
# The release job writes SHA256SUMS beside the archives and calls it a provenance record. A
# record nobody can check is decoration, so the property that matters is: given the archives
# and the file, is a modified byte noticed - and noticed for the right archive.
#
# Platform neutrality is deliberate. The release job uses sha256sum because it runs on
# ubuntu-latest, and sha256sum prints "<hash>  <name>". Get-FileHash prints a two-column
# table with a "Hash" header and no file name in the same line. A test that compared those
# outputs would be testing the tools, not the checksums, and would break the first time it
# ran on the other platform. So verification here parses the SHA256SUMS format for
# (hash, name) pairs and recomputes each hash with the framework's own SHA256, which is the
# same algorithm in both places and produces the same digest for the same bytes.
#
# What is asserted
#   1. an untouched set verifies
#   2. flipping one byte in one archive fails, and the failure names that archive
#   3. the untouched archive in the same set still verifies - so the detection is targeted
#      rather than "something went wrong"
#   4. a line naming a file that is not there fails, instead of being skipped
#
# (3) and (4) are what separate a checksum gate from a checksum-shaped ritual. A verifier
# that fails everything it is shown would pass (2) while being useless.
#
#   pwsh -NoProfile -File tools/checksums-tamper-test.ps1
#
# Exit codes: 0 every assertion held, 1 one did not.

[CmdletBinding()]
param(
    [switch]$KeepScratch,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'checksums-tamper-test.ps1 - assert a one-byte change to an archive is detected.'
    Write-Host ''
    Write-Host 'Exit codes: 0 every assertion held, 1 one did not.'
    exit 0
}

# The verification under test. Parsed from the canonical "<hash>  <name>" line that sha256sum
# writes, with two spaces; one space is also accepted because some tools use it.
function Get-ChecksumLine([string]$Line) {
    if ($Line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$') {
        return [pscustomobject]@{ Hash = $Matches[1].ToLowerInvariant(); Name = $Matches[2] }
    }
    return $null
}

function Get-Sha256Hex([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            return (($sha.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') }) -join '')
        } finally {
            $stream.Dispose()
        }
    } finally {
        $sha.Dispose()
    }
}

# Returns the list of reasons the set does not verify. Empty means it verifies.
function Test-ChecksumFile([string]$Directory, [string]$ManifestName) {
    $problems = New-Object System.Collections.Generic.List[string]
    $manifestPath = Join-Path $Directory $ManifestName
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        $problems.Add("no $ManifestName beside the archives")
        return $problems
    }
    $lines = @(Get-Content -LiteralPath $manifestPath | Where-Object { $_.Trim() })
    if ($lines.Count -eq 0) {
        $problems.Add("$ManifestName is empty, so it vouches for nothing")
        return $problems
    }
    foreach ($line in $lines) {
        $entry = Get-ChecksumLine $line
        if (-not $entry) {
            $problems.Add("unparsable line: $line")
            continue
        }
        $target = Join-Path $Directory $entry.Name
        if (-not (Test-Path -LiteralPath $target)) {
            # A missing file is a failure, not a skip: the record claims it was published.
            $problems.Add("$($entry.Name) is listed but not present")
            continue
        }
        $actual = Get-Sha256Hex $target
        if ($actual -ne $entry.Hash) {
            $problems.Add("$($entry.Name) does not match: recorded $($entry.Hash), actual $actual")
        }
    }
    return $problems
}

$scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-sums-' + [guid]::NewGuid().ToString('N'))
$utf8 = New-Object System.Text.UTF8Encoding($false)
$failures = New-Object System.Collections.Generic.List[string]

try {
    New-Item -ItemType Directory -Force -Path $scratch | Out-Null

    # Two archives with distinct contents, so a hash collision or a name mix-up would show.
    $names = @('miko-1.0.0-Linux-x86_64.tar.gz', 'miko-1.0.0-Windows-AMD64.zip')
    foreach ($name in $names) {
        [System.IO.File]::WriteAllBytes((Join-Path $scratch $name),
            [System.Text.Encoding]::UTF8.GetBytes("contents of $name - " + ('x' * 64)))
    }

    # Written the way the release job writes it: sorted, "<hash>  <name>".
    $sumLines = foreach ($name in ($names | Sort-Object)) {
        '{0}  {1}' -f (Get-Sha256Hex (Join-Path $scratch $name)), $name
    }
    [System.IO.File]::WriteAllText((Join-Path $scratch 'SHA256SUMS'),
        (($sumLines -join "`n") + "`n"), $utf8)

    # (1) untouched set verifies
    $clean = @(Test-ChecksumFile $scratch 'SHA256SUMS')
    if ($clean.Count -eq 0) {
        Write-Host "  ok: an untouched set of $($names.Count) archives verifies"
    } else {
        $failures.Add('the untouched set did not verify: ' + ($clean -join '; '))
    }

    # (2) one byte flipped in one archive, (3) the other still matches
    $victim = $names[0]
    $bystander = $names[1]
    $victimPath = Join-Path $scratch $victim
    $bytes = [System.IO.File]::ReadAllBytes($victimPath)
    $bytes[0] = if ($bytes[0] -eq 0x41) { 0x42 } else { 0x41 }
    [System.IO.File]::WriteAllBytes($victimPath, $bytes)

    $tampered = @(Test-ChecksumFile $scratch 'SHA256SUMS')
    if ($tampered.Count -eq 0) {
        $failures.Add("flipping one byte in $victim changed its hash, but verification still passed")
    } elseif (-not ($tampered -join '; ').Contains($victim)) {
        $failures.Add("verification failed but did not name $victim - it failed for some other reason: $($tampered -join '; ')")
    } else {
        Write-Host "  ok: a one-byte change to $victim is detected and named"
    }
    if (($tampered -join '; ').Contains($bystander)) {
        $failures.Add("$bystander was reported as mismatched, but it was not touched - detection is not targeted")
    } else {
        Write-Host "  ok: $bystander still verifies, so detection is targeted rather than blanket"
    }

    # (4) a line whose file is absent fails instead of being skipped
    Remove-Item -LiteralPath (Join-Path $scratch $bystander) -Force
    $missing = @(Test-ChecksumFile $scratch 'SHA256SUMS')
    if (-not (($missing -join '; ').Contains($bystander))) {
        $failures.Add("$bystander was deleted but verification did not report it as listed-but-absent")
    } else {
        Write-Host "  ok: a listed archive that is not present fails rather than being skipped"
    }

    if ($failures.Count -gt 0) {
        foreach ($failure in $failures) { Write-Host "checksums-tamper-test: FAILED: $failure" }
        exit 1
    }
    Write-Host 'checksums-tamper-test: SHA256SUMS detects a modified archive, and only that archive'
    exit 0
} finally {
    if ($KeepScratch) {
        Write-Host "checksums-tamper-test: kept $scratch"
    } else {
        Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
    }
}
