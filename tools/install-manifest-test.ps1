# install-manifest-test.ps1 - the documented uninstall recipe has to actually work.
#
# docs/UNINSTALL.md tells a reader to delete what install_manifest.txt lists and then remove
# the empty directories, because CPack has no uninstall rule and a generated uninstall.cmake
# is worse than none. That recipe is only worth printing if three things hold:
#
#   1. every path in the manifest exists        no phantom entries
#   2. every file in the prefix is in it        no installed file missing from the record
#   3. deleting what it lists empties the tree  the recipe completes, leaving only directories
#
# (2) is the one that catches the family of defect this project keeps finding: an install rule
# that ships something the record does not know about. An unlisted file is a file the recipe
# cannot remove, and the reader is left with leftovers they were told would be gone.
#
# The manifest lives in the BUILD tree, not the prefix - measured, and the reason UNINSTALL.md
# was wrong the first time it was written. So the path is checked here too, because a test
# that looks in the wrong place would pass by finding nothing.
#
#   pwsh -NoProfile -File tools/install-manifest-test.ps1 -BuildDir <build> [-Config Release]
#
# Exit codes: 0 all three held, 1 one did not or the install could not be produced. No 78:
# see the note in tools/ctest-run.ps1.

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [Parameter(Mandatory = $true)][string]$BuildDir,
    [string]$Config = 'Release',
    [switch]$KeepScratch,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 'install-manifest-test.ps1 - assert the uninstall recipe in docs/UNINSTALL.md works.'
    Write-Host ''
    Write-Host 'Exit codes: 0 all assertions held, 1 one did not.'
    exit 0
}

if (-not (Test-Path $BuildDir)) {
    Write-Host "install-manifest-test: EX_CONFIG: no build directory at $BuildDir"
    Write-Host '  configure and build first: cmake -S . -B <build> && cmake --build <build> --target miko'
    exit 1
}

$prefix = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-manifest-' + [guid]::NewGuid().ToString('N'))
$failures = New-Object System.Collections.Generic.List[string]

try {
    New-Item -ItemType Directory -Force -Path $prefix | Out-Null
    $installOutput = & cmake --install $BuildDir --config $Config --prefix $prefix 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host $installOutput
        Write-Host "install-manifest-test: cmake --install exited $LASTEXITCODE, so there is nothing to check"
        exit 1
    }

    # The manifest is written beside the build tree's install script, not into the prefix.
    $manifest = Join-Path $BuildDir 'install_manifest.txt'
    if (-not (Test-Path $manifest)) {
        Write-Host "install-manifest-test: FAILED: no install_manifest.txt in the build tree ($manifest)"
        Write-Host '  docs/UNINSTALL.md tells readers to use this file; if the install no longer writes it,'
        Write-Host '  the documented uninstall recipe does not work'
        exit 1
    }

    $listed = @(Get-Content $manifest | Where-Object { $_.Trim() })
    Write-Host "  manifest: $manifest"
    Write-Host "  entries:  $($listed.Count)"

    if ($listed.Count -eq 0) {
        $failures.Add('the manifest is empty, so the recipe would remove nothing and report success')
    }

    # (1) no phantom entries
    $phantom = @($listed | Where-Object { -not (Test-Path $_) })
    if ($phantom.Count -gt 0) {
        $failures.Add("$($phantom.Count) manifest entr(y/ies) do not exist, e.g. $($phantom[0])")
    } else {
        Write-Host '  ok: every manifest entry exists'
    }

    # (2) no installed file missing from the record
    #
    # Both sides have to be normalised before they can be compared, and getting this wrong
    # makes the test lie in the expensive direction. The manifest writes
    # "<prefix>/./compiler/ast.miko" - forward slash, dot segment - while Get-ChildItem
    # returns "<prefix>\compiler\ast.miko". Compared as strings, that reports every single
    # installed file as unlisted: a completely red result about a completely correct install.
    # It did exactly that on the first run here. GetFullPath resolves "a/./b" to "a\b" on
    # Windows and leaves it alone on Unix, which is the comparison that was meant.
    $listedNormalized = @($listed | ForEach-Object { [System.IO.Path]::GetFullPath($_) })
    $actual = @(Get-ChildItem -Recurse -File $prefix | Where-Object { $_.Name -ne 'install_manifest.txt' })
    $unlisted = @($actual | Where-Object {
        $listedNormalized -notcontains [System.IO.Path]::GetFullPath($_.FullName)
    })
    if ($unlisted.Count -gt 0) {
        $failures.Add("$($unlisted.Count) installed file(s) are not in the manifest, e.g. $($unlisted[0].FullName)")
    } else {
        Write-Host "  ok: all $($actual.Count) installed files are listed"
    }

    # (3) the recipe completes. This is the assertion that makes the other two worth having:
    # a manifest can be complete and still not be a usable removal list.
    foreach ($entry in $listed) {
        if (Test-Path $entry) { Remove-Item $entry -Force -ErrorAction SilentlyContinue }
    }
    $leftover = @(Get-ChildItem -Recurse -File $prefix -ErrorAction SilentlyContinue)
    if ($leftover.Count -gt 0) {
        $failures.Add("after deleting everything the manifest lists, $($leftover.Count) file(s) remain, e.g. $($leftover[0].FullName)")
    } else {
        Write-Host '  ok: deleting what the manifest lists leaves no files behind'
    }

    if ($failures.Count -gt 0) {
        foreach ($failure in $failures) { Write-Host "install-manifest-test: FAILED: $failure" }
        exit 1
    }

    # The documented warning, asserted rather than trusted. docs/UNINSTALL.md tells readers
    # that the manifest describes the most recent install into that build tree, so a stale
    # manifest points at a different prefix and xargs would delete files there. That is a
    # claim about data destruction; it earns a assertion.
    #
    # Install a second time, to a different prefix, and require that the record now names only
    # the second one. If a future CMake stops overwriting the manifest, this is what notices -
    # and a manifest that accumulates both prefixes would make "delete what it lists" destroy
    # an install the reader was not uninstalling.
    $second = Join-Path ([System.IO.Path]::GetTempPath()) ('miko-manifest-b-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Force -Path $second | Out-Null
        $null = & cmake --install $BuildDir --config $Config --prefix $second 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Host "install-manifest-test: FAILED: the second install exited $LASTEXITCODE"
            exit 1
        }
        $afterSecond = @(Get-Content $manifest | Where-Object { $_.Trim() })
        $mentionsFirst = @($afterSecond | Where-Object { $_ -like "$prefix*" }).Count
        $mentionsSecond = @($afterSecond | Where-Object { $_ -like "$second*" }).Count
        if ($mentionsFirst -ne 0) {
            Write-Host "install-manifest-test: FAILED: after installing to a second prefix, the manifest still lists $mentionsFirst path(s) under the first one"
            Write-Host '  the documented recipe would delete files in a prefix the reader is not uninstalling'
            exit 1
        }
        if ($mentionsSecond -eq 0) {
            Write-Host 'install-manifest-test: FAILED: the manifest does not mention the prefix just installed to'
            exit 1
        }
        Write-Host "  ok: a second install replaces the record ($mentionsSecond entries name the new prefix, 0 name the old one)"
    } finally {
        Remove-Item -Recurse -Force $second -ErrorAction SilentlyContinue
    }

    Write-Host 'install-manifest-test: the documented uninstall recipe is accurate'
    exit 0
} finally {
    if ($KeepScratch) {
        Write-Host "install-manifest-test: kept $prefix"
    } else {
        Remove-Item -Recurse -Force $prefix -ErrorAction SilentlyContinue
    }
}
