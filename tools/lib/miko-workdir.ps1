# miko-workdir.ps1 - per-invocation scratch directories for the harnesses.
#
# The defect this exists for
# -------------------------
# Every harness used a fixed scratch directory under out/ and cleared it on startup:
#
#   difftest.ps1:226   $WorkDir = <RepoRoot>/out/difftest
#   difftest.ps1:230   Get-ChildItem $WorkDir -File | Remove-Item -Force
#   difftest.ps1:365   per-backend artifact prefix $WorkDir/<name>.self
#
# Two concurrent runs therefore deleted each other's artifacts and read each other's
# compiler output. Observed on 2026-11-29: a full difftest reported
#
#   difftest: FAILED 09_escapes [self] DIFF: want [ABC
#   3] got [success]                                    exit 1
#
# and the same case passed in isolation seconds later on the same tree and the same
# stage0. `success` is what miko prints when it compiled something - the harness had
# read a foreign compiler's stdout as if it were the program's output.
#
# That is the exact failure mode this whole task exists to remove: a false verdict that
# looks like a compiler regression and sends someone to debug code that is fine. Shared
# working directories across seats, CI jobs and parallel acceptance runs are normal, so
# the fix has to be structural rather than a rule about who may run what.
#
# The rule: a harness may only ever delete a directory it created itself.
#
# Scope note - what this does NOT make safe
# -----------------------------------------
# Scratch directories are private now. Build *artifacts* are still shared on purpose:
# dist/miko.exe (read by difftest, written by rebuild-stage0/bootstrap) and
# tools/fixedpoint-ledger.json (written by both). Reading those concurrently is fine;
# writing them concurrently is not, and is documented as a one-at-a-time operation.
# Uniqueness here is about scratch state, not about claiming the build outputs.

function New-HarnessWorkDir {
    <#
    .SYNOPSIS
    Create a scratch directory that no other invocation can touch.

    .DESCRIPTION
    Returns an object with Path and Owned. Owned is true only when this call created the
    directory, and only owned directories are ever removed.

    When the caller passes -Explicit (a -WorkDir on the command line), the unique
    directory is created *inside* it. The caller still gets artifacts where it asked for
    them, but two runs pointed at the same explicit path cannot collide either.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Name,
        [string]$Explicit = '',
        [switch]$Keep,
        [switch]$Quiet
    )

    $stamp = '{0}-{1}-{2}' -f $PID, (Get-Date -Format 'yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N').Substring(0, 6))
    $parent = ''
    if ($Explicit) {
        $parent = $Explicit
        if (-not [System.IO.Path]::IsPathRooted($parent)) { $parent = Join-Path $RepoRoot $parent }
        if (-not $Quiet) {
            Write-Host ("{0}: using explicit work dir {1} (a unique subdirectory is created inside it, so concurrent runs stay separate)" -f $Name, $parent)
        }
    } else {
        $parent = Join-Path $RepoRoot "out/$Name"
    }

    $path = Join-Path $parent $stamp
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    return [pscustomobject]@{
        Path  = $path
        Owned = $true
        Kept  = [bool]$Keep
        Name  = $Name
    }
}

function Complete-HarnessWorkDir {
    <#
    .SYNOPSIS
    Remove a scratch directory, but only one this process created and only if not kept.

    Never recursive-deletes a path it did not create: that is the whole point.
    #>
    param($WorkDir, [switch]$Keep)

    if ($null -eq $WorkDir) { return }
    if (-not $WorkDir.Owned) { return }
    if ($WorkDir.Kept -or $Keep) { return }
    if (-not (Test-Path $WorkDir.Path)) { return }
    try {
        Remove-Item -Recurse -Force $WorkDir.Path -ErrorAction Stop
    } catch {
        # A leftover scratch directory is harmless: it lives under out/ (git-ignored) and
        # the next run uses a different name. Never turn cleanup into a verdict.
    }
}
