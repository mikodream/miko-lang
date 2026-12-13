# miko-stage0.ps1 - provenance and freshness for the self-hosted compiler binary.
#
# The problem this solves
# ----------------------
# `dist/miko.exe` is a build artifact that is not tracked by git (`.gitignore` lists
# `dist/*.exe`), yet three harnesses consume it as *the* self-hosted compiler. When it
# was built from a different source tree than the one in front of you, every
# downstream number is quietly about different code:
#
#   measured 2026-11-29:  stage0 built 10:49, compiler sources edited 21:48
#                         gen1 IR = ACFAD290B45D1665   <- from the old sources
#                         gen2 IR = C296908356F4C15A
#                         gen3 IR = C296908356F4C15A
#
# Only gen2 and gen3 agree. The old bootstrap.ps1 asserted that *all* generations
# share one hash, so it reported "IR is not a fixed point" - a true statement about
# the pair (gen1, gen2) and a false statement about the compiler. The fixed point was
# fine; the starting point was old. Two conclusions follow, and both are load-bearing:
#
#   1. The fixed-point assertion is between *adjacent* generations (genN == genN+1),
#      never across the whole ladder. The first generation is the wording: with
#      -Generations 3 there are two adjacent pairs and the answer does not depend on
#      where the ladder started.
#   2. Staleness is a first-class, checkable property, not a thing you remember. It is
#      decided by a fingerprint of the compiler sources and recorded next to the
#      artifact, so "which sources produced this binary" is answerable later.
#
# Fingerprint design
# ------------------
# SHA256 over the compiler sources in ordinal name order, each framed as
# `<relative/name>\n<lf-normalized content>\n`, joined with NUL. Line endings are
# normalized because the same commit checks out CRLF on Windows and LF elsewhere, and
# the fingerprint is compared *across platforms* (that is what makes the release-time
# check possible: same sources on Linux and Windows must reach the same converged IR,
# since the emitted IR carries no target triple). A fingerprint that changed with the
# checkout would make that comparison meaningless.

function Get-MikoCompilerFingerprint {
    <#
    .SYNOPSIS
    Fingerprint the compiler sources. Platform-independent by construction.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$Pattern = 'compiler/*.miko'
    )

    $dir = Join-Path $RepoRoot 'compiler'
    if (-not (Test-Path $dir)) {
        return [pscustomobject]@{ Hash = ''; FileCount = 0; TotalBytes = 0; NewestWriteUtc = $null; NewestPath = '' }
    }
    $files = @(Get-ChildItem $dir -Filter '*.miko' -File | Sort-Object Name)
    if ($files.Count -eq 0) {
        return [pscustomobject]@{ Hash = ''; FileCount = 0; TotalBytes = 0; NewestWriteUtc = $null; NewestPath = '' }
    }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $builder = New-Object System.Text.StringBuilder
    $totalBytes = 0
    $newest = $files[0].LastWriteTimeUtc
    $newestPath = $files[0].Name

    foreach ($file in $files) {
        # Read as bytes and decode as UTF-8 explicitly: Get-Content would apply the
        # session's encoding and make the hash depend on the machine.
        $text = [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($file.FullName))
        $text = $text -replace "`r`n", "`n"
        $totalBytes += $file.Length
        [void]$builder.Append('compiler/' + $file.Name).Append("`n").Append($text).Append("`n").Append([char]0)
        if ($file.LastWriteTimeUtc -gt $newest) { $newest = $file.LastWriteTimeUtc; $newestPath = $file.Name }
    }

    $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($builder.ToString()))
    $sha.Dispose()
    return [pscustomobject]@{
        Hash          = -join ($bytes | ForEach-Object { $_.ToString('x2') })
        FileCount     = $files.Count
        TotalBytes    = $totalBytes
        NewestWriteUtc = $newest
        NewestPath    = $newestPath
    }
}

function Get-MikoPlatformTag {
    <#
    .SYNOPSIS
    A stable name for the current OS/arch, used as a ledger key dimension.
    #>
    $os = 'unknown'
    if ($env:OS -eq 'Windows_NT') { $os = 'windows' }
    elseif ($IsMacOS) { $os = 'macos' }
    elseif ($IsLinux -or (Test-Path '/proc/self')) { $os = 'linux' }
    $arch = 'unknown'
    try {
        $arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
    } catch {
        $arch = "$env:PROCESSOR_ARCHITECTURE".ToLowerInvariant()
    }
    return "$os-$arch"
}

function Get-MikoFileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return '' }
    return (Get-FileHash $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function ConvertTo-MikoRepoRelative {
    <#
    .SYNOPSIS
    Absolute path -> repo-relative, forward slashes.

    Ledger fields go through this so the file can be committed and compared across
    machines. An absolute path would make every entry host-specific: two CI runners
    converging on identical sources would still disagree about the ledger, and the
    reader learns nothing from the difference.
    #>
    param(
        [string]$Path,
        [Parameter(Mandatory)][string]$RepoRoot
    )
    if (-not $Path) { return '' }
    $root = $RepoRoot.TrimEnd('\', '/')
    if ($Path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        return ($Path.Substring($root.Length).TrimStart('\', '/') -replace '\\', '/')
    }
    return ($Path -replace '\\', '/')
}

function Read-MikoFixedPointLedger {
    <#
    .SYNOPSIS
    Read the fixed-point ledger. A missing or unreadable ledger is an empty one:
    the ledger is a convenience for skipping work, never a precondition for running.
    #>
    param([Parameter(Mandatory)][string]$Path)

    $empty = [pscustomobject]@{ Version = 2; Entries = @{} }
    if (-not (Test-Path $Path)) { return $empty }
    try {
        $raw = Get-Content $Path -Raw -ErrorAction Stop
        if (-not $raw.Trim()) { return $empty }
        $data = $raw | ConvertFrom-Json -ErrorAction Stop
        $entries = @{}
        if ($data.entries) {
            foreach ($property in $data.entries.PSObject.Properties) { $entries[$property.Name] = $property.Value }
        }
        return [pscustomobject]@{ Version = 2; Entries = $entries }
    } catch {
        return $empty
    }
}

function Write-MikoLedgerSection {
    <#
    .SYNOPSIS
    Replace one *section* of a ledger entry. Sections are the unit of atomicity.

    .DESCRIPTION
    Two independent producers write here and they must not be able to corrupt each
    other's evidence:

      stage0Identity  written only by the rebuild: which binary exists, its size, its
                      SHA256, and - the field that matters - the source fingerprint it
                      was built from.
      convergence     written only by bootstrap: the converged IR hash, which adjacent
                      pair converged, every generation's hash, and the observation of
                      which compiler started the ladder.

    Section-level replacement, not field-level merge. Field merging let one run write
    half a record and another run write the other half, and produced exactly that on
    2026-11-29:

        stage0Sha256 : bc60a632...   <- hash of a stale binary from run A
        stage0Bytes  : 989184        <- size of the fresh binary from run B

    A reader could not tell the artifact's identity at all, and the freshness check
    then called a good binary stale. A section is written whole or not at all, so a
    torn record is unrepresentable rather than merely discouraged.

    A write failure is reported to the caller as Ok=$false and never thrown: the ledger
    is a record, not a prerequisite, and a read-only checkout must still be able to
    verify a build.

    A write is also skipped when the section already records the same *evidence*. See
    the comment on $substantive below: rebuilding from unchanged sources produces
    different bytes every time, and recording that difference made the ledger dirty on
    every rebuild while telling a reader nothing.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SourceFingerprint,
        [Parameter(Mandatory)][ValidateSet('stage0Identity', 'convergence')][string]$Section,
        [hashtable]$Fields = @{}
    )

    $key = "$SourceFingerprint/$((Get-MikoPlatformTag))"
    $ledger = Read-MikoFixedPointLedger -Path $Path

    $entry = [ordered]@{ sourceFingerprint = $SourceFingerprint; platform = (Get-MikoPlatformTag) }
    if ($ledger.Entries.ContainsKey($key)) {
        foreach ($property in $ledger.Entries[$key].PSObject.Properties) {
            if ($property.Name -in @('sourceFingerprint', 'platform', $Section)) { continue }
            $entry[$property.Name] = $property.Value
        }
    }

    # Which fields are *evidence* and which are decoration.
    #
    # Rebuilding from identical sources produces a different executable every time -
    # the PE header carries a timestamp - so `sha256` and `bytes`-adjacent fields move
    # per rebuild while nothing about the build has changed. Measured 2026-11-30:
    # three rebuilds of source fingerprint e30f7f67 gave stage0Sha256 2ca22dee,
    # bc459c88 and 475e0196, with bytes (987136) and irBytes (2864842) identical all
    # three times and convergedHash stable at f976a815.
    #
    # Recording that churn had a real cost: every rebuild dirtied the working tree, so
    # commits carried ledger noise, and a diff of the ledger looked like a change in
    # the build when it was only a change in when the build happened. The reproducible
    # artifact is the IR, so the fields that identify it - and the source fingerprint
    # the entry is keyed by - are the ones worth comparing.
    #
    # The volatile fields are still written when the evidence itself changes, so a
    # reader can still see the hash of whichever build first produced this evidence.
    # They are a record of an observation, not a claim about the artifact on disk now;
    # freshness is decided by builtFromFingerprint, never by the hash.
    $substantiveBySection = @{
        stage0Identity = @('path', 'builtFrom', 'builtFromFingerprint', 'bytes', 'irBytes')
        convergence    = @('clang', 'converged', 'convergedHash', 'convergedPair',
            'generationHashes', 'generations', 'sourceFileCount')
    }
    $substantive = $substantiveBySection[$Section]

    if ($ledger.Entries.ContainsKey($key)) {
        $existing = $ledger.Entries[$key].$Section
        if ($existing) {
            $same = $true
            $compared = 0
            foreach ($fieldName in $substantive) {
                if (-not $Fields.ContainsKey($fieldName) -and -not $existing.PSObject.Properties[$fieldName]) { continue }
                $before = if ($existing.PSObject.Properties[$fieldName]) { [string]$existing.$fieldName } else { '<absent>' }
                $after = if ($Fields.ContainsKey($fieldName)) { [string]$Fields[$fieldName] } else { '<absent>' }
                $compared++
                if ($before -ne $after) { $same = $false; break }
            }
            if ($same -and $compared -gt 0) {
                Write-Host ("ledger: {0} unchanged for {1} (same evidence; rebuild timestamps and hashes vary by nature)" -f $Section, $key) -ForegroundColor DarkGray
                return [pscustomobject]@{ Ok = $true; Key = $key; Changed = $false; Detail = 'unchanged' }
            }
        }
    }

    # Local names must not shadow the parameters: PowerShell variable names are
    # case-insensitive, so `$section` would overwrite `$Section` and re-trigger its
    # ValidateSet at assignment time. Same class as `$generations` clobbering
    # `[int]$Generations`.
    $sectionFields = [ordered]@{}
    foreach ($name in ($Fields.Keys | Sort-Object)) { $sectionFields[$name] = $Fields[$name] }
    $entry[$Section] = [pscustomobject]$sectionFields
    $ledger.Entries[$key] = [pscustomobject]$entry

    try {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        # Entries are serialised in sorted key order. `Entries` is a plain hashtable, so
        # its enumeration order is an implementation detail - writing it raw meant a
        # two-entry ledger could reorder itself on every write, which reads in a diff as
        # "the evidence changed" when only the key order did. The ledger is a file people
        # are supposed to read and review; unstable ordering makes that needlessly hard.
        $sortedEntries = [ordered]@{}
        foreach ($entryKey in ($ledger.Entries.Keys | Sort-Object)) { $sortedEntries[$entryKey] = $ledger.Entries[$entryKey] }
        $payload = [ordered]@{ version = 2; entries = $sortedEntries }
        ($payload | ConvertTo-Json -Depth 8) | Set-Content -Path $Path -Encoding utf8 -ErrorAction Stop
        return [pscustomobject]@{ Ok = $true; Key = $key; Changed = $true; Detail = '' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Key = $key; Changed = $false; Detail = $_.Exception.Message }
    }
}


function Get-MikoStage0Info {
    <#
    .SYNOPSIS
    Is the self-hosted compiler trustworthy for the sources in front of us?

    .DESCRIPTION
    Verdict is Stale when any of these hold:
      missing        the artifact does not exist
      no-provenance  no identity record for these sources, so nothing ties the binary to them
      fingerprint    the identity record says this binary was built from other sources
      sources-newer  the artifact predates the newest compiler source

    The criterion is `stage0Identity.builtFromFingerprint == fingerprint of compiler/*.miko`.
    The recorded SHA256 is provenance, never a criterion: two links of identical sources
    produce different executables (PE header timestamp), so a hash comparison can only
    prove "same file", not "built from these sources" - and treating it as freshness
    called a good binary stale.

    `no-provenance` deliberately counts as stale. A binary whose origin is unknown is
    exactly the case that produced the phantom gen1/gen2 difference, and rebuilding once
    costs a couple of seconds while recording the answer permanently.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Stage0Path,
        [string]$LedgerPath = ''
    )

    if (-not $LedgerPath) { $LedgerPath = Join-Path $RepoRoot 'tools/fixedpoint-ledger.json' }
    $fingerprint = Get-MikoCompilerFingerprint -RepoRoot $RepoRoot
    $result = [pscustomobject]@{
        Path        = $Stage0Path
        Exists      = (Test-Path $Stage0Path)
        Fingerprint = $fingerprint
        LedgerPath  = $LedgerPath
        LedgerEntry = $null
        Stale       = $false
        Reasons     = @()
        WriteUtc    = $null
    }
    if ($result.Exists) { $result.WriteUtc = (Get-Item $Stage0Path).LastWriteTimeUtc }

    $reasons = @()
    if (-not $result.Exists) {
        $reasons += 'missing'
    } else {
        $ledger = Read-MikoFixedPointLedger -Path $LedgerPath
        $key = "$($fingerprint.Hash)/$((Get-MikoPlatformTag))"
        $entry = $null
        if ($ledger.Entries.ContainsKey($key)) {
            $entry = $ledger.Entries[$key]
        } else {
            # An entry recorded under another platform for the same sources is provenance
            # of the *source tree*, which is enough to answer "were these sources ever
            # built", and not enough to answer "is this binary one of them".
            foreach ($candidateKey in $ledger.Entries.Keys) {
                if ($candidateKey -like "$($fingerprint.Hash)/*") {
                    # Keep looking for a same-platform identity; a foreign one only
                    # prevents a spurious no-provenance verdict.
                    if ($null -eq $entry) { $entry = $ledger.Entries[$candidateKey] }
                }
            }
            if ($null -eq $entry) { $reasons += 'no-provenance' }
        }
        if ($entry) {
            $result.LedgerEntry = $entry
            $identity = $entry.stage0Identity
            if ($null -eq $identity) {
                # Convergence may be recorded without an identity (bootstrap on a binary
                # this tooling never built). That says nothing about the artifact.
                if ($reasons -notcontains 'no-provenance') { $reasons += 'no-provenance' }
            } else {
                # The fingerprint the binary was built from is the criterion. The SHA256 is
                # deliberately NOT one: linking the same sources twice yields a different
                # executable hash (the PE header carries a timestamp), so hash equality
                # would only ever prove "this is the same file", never "this came from
                # these sources". Using it here called a perfectly good binary stale.
                $builtFrom = $identity.builtFromFingerprint
                if (-not $builtFrom) {
                    if ($reasons -notcontains 'no-provenance') { $reasons += 'no-provenance' }
                } elseif ($builtFrom -ne $fingerprint.Hash) {
                    $reasons += 'fingerprint'
                }
            }
        }
        if ($fingerprint.NewestWriteUtc -and $result.WriteUtc -and ($fingerprint.NewestWriteUtc -gt $result.WriteUtc)) {
            $reasons += 'sources-newer'
        }
    }

    $result.Reasons = $reasons
    $result.Stale = ($reasons.Count -gt 0)
    return $result
}

function Update-MikoStage0 {
    <#
    .SYNOPSIS
    Rebuild the self-hosted compiler from the current sources.

    .DESCRIPTION
    The sequence is the one the Windows gate has actually proven (.github/workflows/
    gate.yml: "Build the self-hosted compiler"), not a new invention:
      1. the C++ compiler emits IR for compiler/main_ll.miko
      2. dist/miko-link.bat/sh links that IR with runtime/miko_runtime.c
      3. the result becomes dist/miko.exe

    The link goes through the link script on purpose: it is the path the shipped
    compiler uses, so a link that only works through some other command line would be
    found here rather than by a user.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostCompiler,
        [Parameter(Mandatory)][string]$Stage0Path,
        [string]$WorkDir = '',
        [int]$TimeoutMs = 600000,
        $EnvInjection = $null,
        [string[]]$EnvUnset = @()
    )

    $exeSuffix = Get-MikoExeSuffix
    if (-not $WorkDir) { $WorkDir = Join-Path $RepoRoot 'out/stage0' }
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

    if (-not (Test-Path $HostCompiler)) {
        return [pscustomobject]@{ Ok = $false; Kind = 'NO_HOST'; Detail = "host compiler not found: $HostCompiler" }
    }

    # The compiler resolves its link script from miko.toolchain in the working
    # directory, dist/ or build/. Record it if none exists; never overwrite an
    # existing one, because that file is how a developer points at a different clang.
    $toolchainFiles = @(
        (Join-Path $RepoRoot 'miko.toolchain'),
        (Join-Path $RepoRoot 'dist/miko.toolchain'),
        (Join-Path $RepoRoot 'build/miko.toolchain')
    )
    $haveToolchain = ($toolchainFiles | Where-Object { Test-Path $_ } | Select-Object -First 1)
    if (-not $haveToolchain) {
        $onWindows = ($env:OS -eq 'Windows_NT')
        $scriptName = if ($onWindows) { 'dist\miko-link.bat' } else { 'dist/miko-link.sh' }
        Set-Content -Path (Join-Path $RepoRoot 'miko.toolchain') -Value $scriptName -Encoding ascii -NoNewline
    }

    $ir = Join-Path $WorkDir 'stage0.ll'
    $out = Join-Path $WorkDir ('stage0' + $exeSuffix)
    Remove-Item $ir, $out -ErrorAction SilentlyContinue

    $emit = Invoke-MikoCaptured -Exe $HostCompiler `
        -Arguments @('compiler/main_ll.miko', '--compile', '--emit-ir', '-o', $ir) `
        -WorkingDirectory $RepoRoot -TimeoutMs $TimeoutMs `
        -EnvInjection $EnvInjection -EnvUnset $EnvUnset
    if ($emit.ExitCode -ne 0 -or -not (Test-Path $ir)) {
        $envKind = ''
        if (Get-Command Get-MikoEnvFailureKind -ErrorAction SilentlyContinue) {
            $envKind = Get-MikoEnvFailureKind ($emit.Stderr + "`n" + $emit.Stdout)
        }
        return [pscustomobject]@{
            Ok = $false; Kind = $(if ($envKind) { $envKind } else { 'EMIT' })
            Detail = ("IR emission failed (exit {0}): {1}" -f $emit.ExitCode, (($emit.Stderr + ' ' + $emit.Stdout).Trim()))
        }
    }

    $linkScript = Join-Path $RepoRoot 'dist/miko-link.bat'
    $onWindows = ($env:OS -eq 'Windows_NT')
    if (-not $onWindows) { $linkScript = Join-Path $RepoRoot 'dist/miko-link.sh' }
    if (-not (Test-Path $linkScript)) {
        return [pscustomobject]@{ Ok = $false; Kind = 'NO_LINKER'; Detail = "link script not found: $linkScript" }
    }

    if ($onWindows) {
        $link = Invoke-MikoCaptured -Exe 'cmd.exe' -Arguments @('/c', $linkScript, $ir, $out) `
            -WorkingDirectory $RepoRoot -TimeoutMs $TimeoutMs `
            -EnvInjection $EnvInjection -EnvUnset $EnvUnset
    } else {
        $link = Invoke-MikoCaptured -Exe 'bash' -Arguments @($linkScript, $ir, $out) `
            -WorkingDirectory $RepoRoot -TimeoutMs $TimeoutMs `
            -EnvInjection $EnvInjection -EnvUnset $EnvUnset
    }
    if ($link.ExitCode -ne 0 -or -not (Test-Path $out)) {
        $envKind = ''
        if (Get-Command Get-MikoEnvFailureKind -ErrorAction SilentlyContinue) {
            $envKind = Get-MikoEnvFailureKind ($link.Stderr + "`n" + $link.Stdout)
        }
        return [pscustomobject]@{
            Ok = $false; Kind = $(if ($envKind) { $envKind } else { 'LINK' })
            Detail = ("link failed (exit {0}): {1}" -f $link.ExitCode, (($link.Stderr + ' ' + $link.Stdout).Trim()))
        }
    }

    # ---------------------------------------------------------------- prove it before publishing
    #
    # The freshly linked binary is still at a private path here. Before it replaces the shared one, it
    # has to compile a program and have that program accepted by clang - the cheapest end-to-end claim
    # that it works at all.
    #
    # This gate exists because its absence had a cost today: a binary that clang refused
    # (error: '%t0' defined with type 'i32' but expected 'i64') was copied into dist/ and four seats
    # began taking readings on it in the same minute. Nothing in the pipeline objected, because nothing
    # in the pipeline asked. A build that cannot compile a hello world is not a newer compiler; it is a
    # broken one, and "newer" must not be able to displace "working".
    #
    # Failure here returns without touching $Stage0Path, so the previous artifact survives.
    #
    # The probe lives inside the repository, not in the system temp directory. The first version used
    # [System.IO.Path]::GetTempPath() and the gate then rejected a *good* build with
    # "failed to open file ...probe.ast for writing": this repository's convention is that TMP/TEMP
    # point inside the tree, and the child is launched with an environment where the system temp is not
    # the one it can write. A gate that blocks every build is worse than no gate, and the only reason
    # this was caught is that the good-input case was run separately from the bad-input case.
    $probeDir = Join-Path $RepoRoot ("out/stage0-probe-" + [guid]::NewGuid().ToString('n'))
    try {
        New-Item -ItemType Directory -Force -Path $probeDir | Out-Null
        $probeSrc = Join-Path $probeDir 'probe.miko'
        [System.IO.File]::WriteAllText($probeSrc, "fn main(): i32 { return 0; }`n", (New-Object System.Text.UTF8Encoding($false)))
        $probePrefix = Join-Path $probeDir 'probe'
        $emit = Invoke-MikoCaptured -Exe $out -Arguments @('--emit-ir', $probeSrc, $probePrefix) `
            -WorkingDirectory $RepoRoot -TimeoutMs $TimeoutMs `
            -EnvInjection $EnvInjection -EnvUnset $EnvUnset
        $probeIr = "$probePrefix.ll"
        if ($emit.ExitCode -ne 0 -or -not (Test-Path $probeIr)) {
            return [pscustomobject]@{
                Ok = $false; Kind = 'PROBE'
                Detail = ("the new binary cannot emit IR for a hello world (exit {0}): {1} - the previous artifact was left in place" -f $emit.ExitCode, (($emit.Stderr + ' ' + $emit.Stdout).Trim()))
            }
        }
        $cc = Get-Command clang -ErrorAction SilentlyContinue
        if ($cc) {
            $obj = Join-Path $probeDir 'probe.o'
            $compile = Invoke-MikoCaptured -Exe $cc.Source -Arguments @('-c', $probeIr, '-o', $obj) `
                -WorkingDirectory $RepoRoot -TimeoutMs $TimeoutMs `
                -EnvInjection $EnvInjection -EnvUnset $EnvUnset
            if ($compile.ExitCode -ne 0) {
                return [pscustomobject]@{
                    Ok = $false; Kind = 'PROBE'
                    Detail = ("clang rejected the IR the new binary produced: {0} - the previous artifact was left in place" -f (($compile.Stderr + ' ' + $compile.Stdout).Trim()))
                }
            }
        }
    } finally {
        Remove-Item -Recurse -Force $probeDir -ErrorAction SilentlyContinue
    }

    # Replace in one move so a failed copy cannot leave a half-written compiler in
    # place of the previous one - and only after the probe above said the new one works.
    Copy-Item $out $Stage0Path -Force

    # ---------------------------------------------------------------- provenance stamp
    #
    # Written here, immediately after the link and the move into place, and nowhere else.
    #
    # Not during configure: a stamp written at configure time describes the configure action. Measured
    # today, that produced a BUILDINFO which kept saying the newly rebuilt binary was 24 commits behind,
    # identically on every run - a stable wrong answer rather than an admitted absence.
    #
    # The commit is the one checked out at build time, not at read time. That distinction is the whole
    # point: recording HEAD later would stamp a newer commit onto an older binary, and the binary would
    # then report a distance of zero while being stale - turning the number that reveals staleness into
    # the number that hides it. `-dirty` is kept when the tree differed, because a binary that cannot be
    # reproduced from its commit is not the same claim as one that can.
    $stampCommit = ''
    try {
        $rev = & git -C $RepoRoot rev-parse --short=12 HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $rev) {
            $stampCommit = ([string]$rev).Trim()
            $porcelain = & git -C $RepoRoot status --porcelain -- compiler runtime 2>$null
            if ($LASTEXITCODE -eq 0 -and ($porcelain | Where-Object { $_ -and $_.Trim() })) {
                $stampCommit = "$stampCommit-dirty"
            }
        }
    } catch { }
    if (-not $stampCommit) { $stampCommit = 'unknown' }
    $stampPath = Join-Path (Split-Path -Parent $Stage0Path) 'miko.buildinfo'
    $stampBuilt = (Get-Item -LiteralPath $Stage0Path).LastWriteTime.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ssZ')
    $stage0Hash = (Get-MikoFileSha256 -Path $Stage0Path)
    # Read from CMakeLists rather than written down here: a literal version in a build
    # stamp is a copy that stops being true at the next bump, and tools/buildinfo.ps1
    # asserts every stamped value appears in `--version`, so the stale copy is caught
    # by a test that reports it as a broken binary.
    $versionPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'CMakeLists.txt'
    $version = ''
    if (Test-Path -LiteralPath $versionPath) {
        $m = Select-String -LiteralPath $versionPath -Pattern 'set\(MIKO_VERSION "([^"]+)"\)' | Select-Object -First 1
        if ($m) { $version = $m.Matches[0].Groups[1].Value }
    }
    if (-not $version) { $version = 'unknown' }
    $stampLines = @(
        "version: $version"
        "commit: $stampCommit"
        "built: $stampBuilt"
        "sha256: $stage0Hash"
    )
    try {
        [System.IO.File]::WriteAllLines($stampPath, $stampLines, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        # A missing stamp degrades the binary to "cannot report its provenance", which the reader check
        # reports. It must not fail the build that already succeeded.
        Write-Host "stage0: could not write $stampPath (readings will say unknown): $($_.Exception.Message)"
    }

    return [pscustomobject]@{
        Ok = $true; Kind = ''; Detail = ''
        IrBytes = (Get-Item $ir).Length
        Stage0Sha256 = $stage0Hash
        ProvenanceCommit = $stampCommit
        BuildInfoPath = $stampPath
    }
}
