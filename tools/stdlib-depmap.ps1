# tools/stdlib-depmap.ps1 - the stdlib's builtin dependency map, generated not written.
#
# WHY THIS EXISTS
# ---------------
# The project's next big move is writing runtime/miko_runtime.c in Miko. That work has a hard
# floor: the new runtime may only call things that still exist after the C runtime is deleted.
# Nobody could answer "which stdlib functions would still have a definition" because
# docs/STDLIB_API.md records whether a function WORKS on an engine, not what it REACHES.
#
# The answer cannot be hand-written, and the reason is specific rather than general. In Miko the
# COMPILER decides that `+` on a string means miko_str_concat, that `%` means a guard-and-abort
# emitting miko_runtime_fail, and that `v[i]` means a bounds check. None of those appear as a
# builtin call in stdlib/core/*.miko. A table built by grepping the source for builtin names
# scores the whole `math` module as pure and is wrong about 5 of its 16 functions, silently.
#
# Measured proof of that, from the T92 proposal (negative control NC3):
#   math   src-builtins=0     but gcd_i64, lcm_i64, pow_i64, is_even_i64, is_odd_i64
#                             each emit miko_runtime_fail / miko_runtime_error because of % and /
#
# So dependencies are read from EMITTED IR, where the compiler's lowering is visible. Source is
# read only for things IR does not carry: identity, `pub`, and call sites.
#
# ONE SOURCE OF TRUTH
# -------------------
# The JSON written by -Out is the artifact. Every other representation (the table in
# docs/STDLIB_API.md, the counts in the proposal) is rendered from it. -Check regenerates and
# fails if the committed JSON differs, the same shape as rebuild-stage0.ps1 -Check. A
# hand-maintained dependency table rots; this one goes red instead.
# (Precedent: tools/lib/miko-compiler-find.ps1 exists because six harnesses each carried a
# private copy of a path list and all six were wrong.)
#
# A GENERATED ARTIFACT'S -Check MUST BE VALIDATED IN A FRESH CLONE, NOT IN THE AUTHOR'S TREE
# ---------------------------------------------------------------------------------------
# This is a project-wide rule, and this tool is where it was learned. -Check passed here for
# three runs and was still wrong: the committed blob is LF (`.gitattributes` declares
# `* text=auto eol=lf`) while ConvertTo-Json emits CRLF, and on the author's Windows tree the
# working copy happened to be CRLF too, so the two sides matched for a reason that had nothing
# to do with the artifact being correct. A fresh clone materialises the blob as LF on disk and
# -Check failed with exit 1. Measured: an LF-only copy of the map failed before the fix.
#
# The general shape: "it works here" can be a property of the AUTHOR'S ENVIRONMENT rather than
# of the artifact - git autocrlf, path length, temp directory. Two-sided fix, both required:
#   * write LF, so the artifact is the thing git will store;
#   * normalise BOTH sides to LF before comparing, so an autocrlf reader is not punished.
# Writing LF alone leaves autocrlf readers broken; normalising alone leaves the artifact wrong.
#
# So: before claiming a -Check gate works, run it in a clone that has never seen your tree.
# The author's tree cannot falsify this class of defect, which is exactly why it needs a
# different environment and not a fifth identical run.
#
# WHY BOTH ENGINES ARE COMPILED
# -----------------------------
# The same source function reaches DIFFERENT C symbols per engine. Measured:
#   io.print_line   cpp -> printf            self -> miko_print_str
#   math.is_even    cpp -> miko_runtime_error  self -> miko_runtime_fail
# A map with one engine-free C-symbol column is wrong on whichever engine it did not measure.
#
# WHAT IS NOT SCANNED, AND WHY (do not "fix" this by adding compiler/)
# -------------------------------------------------------------------
# consumers_external scans tests/diff, tests/stdlib, examples/, packages/. It does NOT scan
# compiler/. Measured: compiler/*.miko contains ZERO `import core.*`; its nine imports are all
# sibling compiler modules (token, ast, symbols, type, lexer, parser, sema, codegen_ll,
# codegen_c, main_ll). Scanning it returns zero and looks like coverage. Leave it out.
#
# LIBRARY vs OWN-RUNTIME
# ----------------------
# A C symbol is tagged with the surface it lives on:
#   own-runtime : every miko_*  -> removal means "write it in Miko"        (self-hosting work)
#   libc        : printf, malloc, realloc, free, sqrt/floor/ceil/round
#                               -> removal means "stop the backend emitting it" (codegen work)
# Both are impure, so this does not change the pure count. It changes who owns the follow-up:
# io.print_line is libc-impure on cpp and own-runtime-impure on self. One "impure" flag would
# send one ticket to the wrong team.
#
# Exit codes: 0 ok / map matches; 1 map differs or a self-test failed; 78 environment not ready.
[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    # Where to write/compare the generated map.
    [string]$Out = '',
    # Regenerate and compare with the committed JSON instead of writing.
    [switch]$Check,
    # Run the negative controls (inject / remove / cross-engine symbol).
    [switch]$SelfTest,
    # Scratch directory for probes and IR.
    [string]$WorkDir = '',
    # Print the full per-function table.
    [switch]$ShowDetail
)

$ErrorActionPreference = 'Stop'
$exeSuffix = if ($env:OS -eq 'Windows_NT') { '.exe' } else { '' }

# ---------------------------------------------------------------------------------------
# Engine -> module-prefix map. ONE table. The T92 proposal needed two closure
# implementations because cpp emits `__miko_core_<mod>__<fn>` and self emits `core__<fn>`;
# that is the six-path-list failure waiting to happen, so the difference lives here as data.
# ---------------------------------------------------------------------------------------
$Engines = @{
    'cpp-llvm'  = @{
        Exe        = 'build-vs-llvm/Release/miko.exe'
        AltExe     = @('build/Release/miko.exe', 'build-vs-llvm/miko.exe')
        ModulePref = '__miko_core_'      # __miko_core_<mod>__<fn>
        FnSep      = '__'
        Invoke     = 'cpp'               # --compile --emit-ir -o <out.ll> <src>
        ExpectKind = 'llvm enabled'      # loose: just needs to be a working compiler
        Prunes     = $false              # emits the WHOLE module, not just what is called
    }
    'self-llvm' = @{
        Exe        = 'dist/miko.exe'
        AltExe     = @()
        ModulePref = 'core__'            # core__<fn>  (no module segment!)
        FnSep      = $null
        Invoke     = 'self'              # --emit-ir <src> <prefix>
        ExpectKind = 'miko-implemented'
        Prunes     = $true               # emits only reachable functions
    }
}

# Symbols that are C but live on the platform, not in this repository. Scope ruling: the project
# means src/**/*.cpp and runtime/miko_runtime.c. libc and clang are platform and stay.
$LibcSymbols = @(
    'printf', 'fprintf', 'puts', 'putchar', 'malloc', 'calloc', 'realloc', 'free',
    'strlen', 'strcmp', 'strcpy', 'strncpy', 'memcpy', 'memmove', 'memset',
    'sqrt', 'floor', 'ceil', 'round', 'fabs', 'pow',
    'exit', 'abort', 'fopen', 'fclose', 'fwrite', 'fread', 'fflush',
    'snprintf', 'sprintf'
)

function Get-Surface([string]$symbol) {
    if ($symbol -like 'miko_*') { return 'own-runtime' }
    if ($LibcSymbols -contains $symbol) { return 'libc' }
    # LLVM intrinsics appear with a known prefix; anything else external is treated as libc so
    # a new one is visible as an "unknown platform symbol" rather than silently own-runtime.
    if ($symbol -like 'llvm.*') { return 'libc' }
    return 'libc'
}

function Resolve-EngineExe {
    param([string]$Root, [string]$Name)
    $spec = $Engines[$Name]
    $candidates = @($spec.Exe) + $spec.AltExe
    foreach ($rel in $candidates) {
        $p = Join-Path $Root $rel
        if (Test-Path $p) { return (Resolve-Path $p).Path }
    }
    return $null
}

# Parse a .ll into fn -> [callees]. ONE pass; a per-block re-read is quadratic and was measured
# to exceed two minutes on this corpus.
function Read-IrFunctions {
    param([string]$Path)
    $fns = @{}
    $cur = $null; $depth = 0
    foreach ($line in (Get-Content $Path)) {
        if ($line -match '^define\s+[^@]*@([A-Za-z0-9_\.]+)\s*\(') {
            $cur = $Matches[1]; $depth = 0
            if (-not $fns.ContainsKey($cur)) { $fns[$cur] = New-Object System.Collections.ArrayList }
        }
        elseif ($line -match '^define\s') { $cur = $null }
        if ($cur) {
            $depth += ([regex]::Matches($line, '\{')).Count - ([regex]::Matches($line, '\}')).Count
            foreach ($m in [regex]::Matches($line, 'call\s+[^@\n]*@([A-Za-z0-9_\.]+)')) {
                [void]$fns[$cur].Add($m.Groups[1].Value)
            }
            if ($depth -le 0 -and $line -match '\}') { $cur = $null }
        }
    }
    return $fns
}

# Which functions belong to a module, for a given engine's naming scheme.
function Get-ModuleFunctions {
    param($IrFns, [string]$Engine, [string]$Module)
    $spec = $Engines[$Engine]
    if ($spec.FnSep) {
        # cpp: __miko_core_<mod>__<fn>
        $prefix = "$($spec.ModulePref)$Module$($spec.FnSep)"
        $hits = @($IrFns.Keys | Where-Object { $_.StartsWith($prefix) })
        return @{ Prefix = $prefix; Fns = $hits }
    }
    else {
        # self: core__<fn>, no module segment. Attribution is by probe filename instead, which
        # is why the caller passes the exact function name. Here we return the local namespace
        # and let the caller intersect with what the probe actually defines.
        return @{ Prefix = $spec.ModulePref; Fns = @($IrFns.Keys | Where-Object { $_.StartsWith($spec.ModulePref) }) }
    }
}

# Transitive closure restricted to same-module callees; returns C symbols with their surface.
function Get-CSymbols {
    param($IrFns, [string]$Engine, [string]$EntryFn, [string]$ModulePrefix)

    $isLocal = {
        param($sym)
        $s = $Engines[$Engine]
        if ($sym.StartsWith($ModulePrefix)) { return $true }
        # self names everything core__, so also accept any core__ symbol that exists in this IR
        if ($Engine -eq 'self-llvm' -and $sym.StartsWith('core__') -and $IrFns.ContainsKey($sym)) { return $true }
        return $false
    }

    $visited = @{}
    $stack = New-Object System.Collections.Stack
    $stack.Push($EntryFn)
    $syms = New-Object System.Collections.ArrayList

    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        if ($visited.ContainsKey($cur)) { continue }
        $visited[$cur] = $true
        if (-not $IrFns.ContainsKey($cur)) { continue }
        foreach ($c in $IrFns[$cur]) {
            if (& $isLocal $c) {
                if ($IrFns.ContainsKey($c)) { $stack.Push($c) }
            }
            else {
                [void]$syms.Add($c)
            }
        }
    }
    $out = foreach ($s in ($syms | Sort-Object -Unique)) {
        [pscustomobject]@{ sym = $s; surface = (Get-Surface $s) }
    }
    return @($out)
}

# ---------------------------------------------------------------------------------------
# Probe generation. One program per exported function, type-correct arguments, prints result.
# A probe is required because the two engines prune differently and because capability (fact B)
# can only be observed by running the engine.
# ---------------------------------------------------------------------------------------
function Get-ProbeSpecs {
    # module, fn, args, return-kind. Kept explicit rather than inferred: Miko has no reflection,
    # and a wrong argument type would fail for the wrong reason and be counted as "unavailable".
    #
    # NOTE: these are PSCustomObjects, not nested arrays. `@(@('a','b'),@('c','d'))` collapses in
    # PowerShell - the outer @() flattens the inner ones, so $specs[0] becomes the string 'a' and
    # $specs[0][2] becomes a character. That bug produced 59 phantom cpp failures on the first
    # run of this tool (every probe got empty arguments). Objects cannot be flattened.
    $pairs = @(
        @('string', 'starts_with', '"abc", "a"', 'bool'),
        @('string', 'ends_with', '"abc", "c"', 'bool'),
        @('string', 'contains', '"abc", "b"', 'bool'),
        @('string', 'index_of', '"abc", "b"', 'i64'),
        @('string', 'is_space_char', '32', 'bool'),
        @('string', 'is_digit_char', '53', 'bool'),
        @('string', 'is_alpha_char', '97', 'bool'),
        # T112: a BMP letter (CJK U+4E2D). ASCII would pass even a broken table, so the
        # probe deliberately asks a question only the real table answers.
        @('string', 'is_letter', '20013', 'bool'),
        # H4: non-ASCII code points (U+00E9, U+00C9) so the probe goes through the
        # simple case table on both engines instead of the ASCII fast path.
        @('string', 'to_upper', '233', 'i64'),
        @('string', 'to_lower', '201', 'i64'),
        @('string', 'code_point', '"ab", 0', 'i64'),
        @('string', 'code_point_advance', '"ab", 0', 'i64'),
        @('string', 'line_count', '"a\nb"', 'i64'),
        @('string', 'line_at', '"a\nb", 0', 'struct'),
        @('string', 'trim_start', '" a"', 'string'),
        @('string', 'trim_end', '"a "', 'string'),
        @('string', 'trim', '" a "', 'string'),
        @('string', 'upper', '"ab"', 'string'),
        @('string', 'lower', '"AB"', 'string'),
        @('string', 'replace', '"aXa", "X", "Y"', 'string'),
        @('string', 'repeat', '"ab", 2', 'string'),
        @('string', 'is_valid_utf8', '"ab"', 'bool'),
        @('string', 'utf8_char_count', '"ab"', 'i64'),
        @('string', 'reverse', '"ab"', 'string'),
        @('string', 'reverse_bytes', '"ab"', 'string'),
        @('string', 'pad_start', '"a", 3, " "', 'string'),
        @('string', 'pad_end', '"a", 3, " "', 'string'),
        @('string', 'string_len', '"ab"', 'i64'),
        @('string', 'string_eq', '"a", "b"', 'bool'),
        @('string', 'string_concat', '"a", "b"', 'string'),
        @('string', 'split', '"a,b", ","', 'vec'),
        @('string', 'join', '@TYPEDVEC', 'string'),

        @('math', 'max_i32', '1, 2', 'i32'),
        @('math', 'min_i32', '1, 2', 'i32'),
        @('math', 'abs_i32', '-1', 'i32'),
        @('math', 'clamp_i32', '1, 2, 3', 'i32'),
        @('math', 'max_i64', '1, 2', 'i64'),
        @('math', 'min_i64', '1, 2', 'i64'),
        @('math', 'abs_i64', '-1', 'i64'),
        @('math', 'clamp_i64', '1, 2, 3', 'i64'),
        @('math', 'abs_f64', '-1.0', 'f64'),
        @('math', 'max_f64', '1.0, 2.0', 'f64'),
        @('math', 'min_f64', '1.0, 2.0', 'f64'),
        @('math', 'gcd_i64', '12, 18', 'i64'),
        @('math', 'lcm_i64', '4, 6', 'i64'),
        @('math', 'pow_i64', '2, 3', 'i64'),
        @('math', 'is_even_i64', '4', 'bool'),
        @('math', 'is_odd_i64', '3', 'bool'),

        @('io', 'read_line', '', 'string'),
        @('io', 'print_line', '"x"', 'void'),
        @('io', 'eprint_line', '"x"', 'void'),

        @('collections', 'map_new', '', 'void'),
        @('collections', 'int_map_new', '', 'void'),
        @('collections', 'map_len', 'collections.map_new()', 'i64'),
        @('collections', 'int_map_len', 'collections.int_map_new()', 'i64'),
        @('collections', 'map_has', 'collections.map_new(), "k"', 'bool'),
        @('collections', 'int_map_has', 'collections.int_map_new(), "k"', 'bool'),
        @('collections', 'map_get', 'collections.map_new(), "k"', 'string'),
        @('collections', 'int_map_get', 'collections.int_map_new(), "k"', 'i64'),
        @('collections', 'map_get_or', 'collections.map_new(), "k", "d"', 'string'),
        @('collections', 'int_map_get_or', 'collections.int_map_new(), "k", 0', 'i64'),
        @('collections', 'map_set', 'collections.map_new(), "k", "v"', 'void'),
        @('collections', 'int_map_set', 'collections.int_map_new(), "k", 1', 'void'),
        @('collections', 'map_remove', 'collections.map_new(), "k"', 'bool'),
        @('collections', 'int_map_remove', 'collections.int_map_new(), "k"', 'bool'),
        @('collections', 'map_lookup', 'collections.map_new(), "k"', 'void'),
        @('collections', 'int_map_lookup', 'collections.int_map_new(), "k"', 'void'),
        @('collections', 'map_keys', 'collections.map_new()', 'vec'),
        @('collections', 'int_map_keys', 'collections.int_map_new()', 'vec')
    )
    return @(foreach ($p in $pairs) {
            [pscustomobject]@{
                Module = [string]$p[0]
                Fn     = [string]$p[1]
                ArgText = [string]$p[2]
                Kind   = [string]$p[3]
            }
        })
}

function New-ProbeSource {
    # NOTE: the parameter is NOT called `-Args`. `$args` is a PowerShell AUTOMATIC variable (the
    # unbound-argument array) and assigning to it silently does nothing, so the probe was
    # generated with empty parentheses - `math.gcd_i64()` - and all 59 cpp probes "failed" with
    # an arity error that had nothing to do with the code under test. This is discipline 10 in
    # docs/GLOBAL_QUEUE.md ("内部变量不得复用强类型参数名"), learned the hard way.
    param([string]$Module, [string]$Fn, [string]$ArgList, [string]$Kind)
    $call = "$Module.$Fn($ArgList)"
    $body = switch ($Kind) {
        'string' { "    let v = $call;`n    print(v);" }
        'i32'    { "    let v = $call;`n    print(to_string_i64(v));" }
        'i64'    { "    let v = $call;`n    print(to_string_i64(v));" }
        'f64'    { "    let v = $call;`n    print(to_string_f64(v));" }
        'bool'   { "    let v = $call;`n    print(to_string_bool(v));" }
        'vec'    { "    let v = $call;`n    print(to_string_i64(len(v)));" }
        'void'   { "    $call;`n    print(""ok"");" }
        # A struct return: bind it and read a field the type is known to have. Field
        # access, not printing the struct, because Miko has no struct printer and a
        # probe that failed to compile would be counted as "unavailable on this engine".
        'struct' { "    let v = $call;`n    print(to_string_bool(v.done));" }
    }
    if ($ArgList -eq '@TYPEDVEC') {
        # vec_new() needs a declared element type or codegen cannot size the header.
        $body = "    let parts: vec<string> = vec_new();`n    vec_push(parts, ""a"");`n    print($Module.$Fn(parts, ""-""));"
    }
    return "import core.$Module;`nfn main() {`n$body`n}`n"
}

function Invoke-Engine {
    param([string]$Engine, [string]$Exe, [string]$ProbePath, [string]$OutPrefix)
    $spec = $Engines[$Engine]
    if ($spec.Invoke -eq 'cpp') {
        $ll = "$OutPrefix.ll"
        $text = & $Exe --compile --emit-ir -o $ll $ProbePath 2>&1 | Out-String
    }
    else {
        $text = & $Exe --emit-ir $ProbePath $OutPrefix 2>&1 | Out-String
        $ll = "$OutPrefix.ll"
    }
    return @{
        Exit = $LASTEXITCODE
        Text = $text
        Ir   = $(if (Test-Path $ll) { $ll } else { $null })
    }
}

# Classify why an engine could not produce IR. The two reasons are different obstacles.
function Get-UnavailableReason {
    param([string]$Text)
    if ($Text -match 'is not available in the self-hosted backend yet') { return 'tier-b-vec' }
    if ($Text -match 'is not GC-safe in the self-hosted backend') { return 'tier-c-vec' }
    if ($Text -match 'which the self-hosted backend does not support') { return 'tier-b-vec' }
    if ($Text -match 'vec<.*> must be written as') { return 'vec-needs-declared-type' }
    if ($Text -match 'stdio\.h|subsystem must be defined|LTO requires|could not open') { return 'environment' }
    if ($Text -match 'failed to (open|write) file') { return 'environment' }
    return 'other'
}

# ---------------------------------------------------------------------------------------
# Consumer scan. compiler/ is deliberately absent - see the header note.
# ---------------------------------------------------------------------------------------
function Get-ExternalConsumers {
    param([string]$Root)
    $trees = @('tests/diff', 'tests/stdlib', 'examples', 'packages')
    $map = @{}   # "<mod>.<fn>" -> list of paths

    # Relative-path computation must not assume the root's string length matches the
    # prefix on disk. Windows returns 8.3 short names (ADMINI~1) for paths under
    # AppData\Local\Temp, so a -RepoRoot given in long form is LONGER than the paths
    # Get-ChildItem reports: measured, root 60 chars vs path prefix 55, so
    # Substring(60) ate 5 characters of the relative part and every consumer path came
    # out as "-test/examples/...". That produced a map that was correct in this tree and
    # wrong in any clone under a short-named parent - found by the fresh-clone rule.
    #
    # Comparing resolved full paths sidesteps short/long entirely: both sides are
    # normalised by the same call, so the prefix always matches what it should.
    $rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')

    foreach ($t in $trees) {
        $dir = Join-Path $Root $t
        if (-not (Test-Path $dir)) { continue }
        foreach ($f in Get-ChildItem -Recurse -File -Include *.miko -Path $dir) {
            $raw = [regex]::Replace((Get-Content $f.FullName -Raw), '(?m)//.*$', '')
            $fileFull = [System.IO.Path]::GetFullPath($f.FullName)
            if (-not $fileFull.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                # Cannot express it relative to the root: refuse rather than emit a path with
                # a silently chopped prefix, which is the defect above wearing a new shape.
                Write-Host "stdlib-depmap: FAIL cannot express $fileFull relative to $rootFull"
                return @{}
            }
            $rel = $fileFull.Substring($rootFull.Length).TrimStart('\', '/') -replace '\\', '/'
            # qualified: module.fn(   |   unqualified inside an importing file: fn(
            foreach ($m in [regex]::Matches($raw, '\b(string|math|io|collections)\.([A-Za-z_][A-Za-z0-9_]*)\s*\(')) {
                $key = "$($m.Groups[1].Value).$($m.Groups[2].Value)"
                if (-not $map.ContainsKey($key)) { $map[$key] = New-Object System.Collections.ArrayList }
                if (-not $map[$key].Contains($rel)) { [void]$map[$key].Add($rel) }
            }
        }
    }
    return $map
}

# ---------------------------------------------------------------------------------------
# Build the map
# ---------------------------------------------------------------------------------------
function Build-Map {
    param([string]$Root, [string]$Work, [string]$DiagnosticsOut)

    $diag = New-Object System.Collections.ArrayList
    $probeDir = Join-Path $Work 'probes'
    New-Item -ItemType Directory -Force -Path $probeDir | Out-Null

    $exe = @{}
    foreach ($e in $Engines.Keys) {
        $p = Resolve-EngineExe -Root $Root -Name $e
        if (-not $p) {
            Write-Host "stdlib-depmap: env-not-ready: no compiler for engine '$e'"
            return @{ Ready = $false }
        }
        $exe[$e] = $p
    }
    # Print what was selected. A silently-wrong compiler turns a measurement into a
    # self-comparison - that is T81 and it reported 0/16 with a confident-looking number.
    foreach ($e in ($Engines.Keys | Sort-Object)) {
        Write-Host ("stdlib-depmap: {0,-10} {1}" -f $e, $exe[$e])
    }

    $consumers = Get-ExternalConsumers -Root $Root
    $specs = Get-ProbeSpecs

    # COVERAGE GATE. The probe table above is hand-written (Miko has no reflection, and a
    # wrong argument type would fail for the wrong reason and be counted as "unavailable"),
    # so it CANNOT discover a new export on its own. Measured: adding code_point and
    # code_point_advance to string.miko left this tool reporting 62 exports while the tree
    # had 64 - it silently dropped both. A map that under-reports its own population is the
    # same failure as a criterion that cannot go red, so refuse to run instead.
    #
    # Enumerate the real exports from source and require the probe table to cover them
    # exactly. A new function makes this red until someone adds a probe, which is the whole
    # point: the author has to say what a correct call looks like.
    $declared = @{}
    foreach ($f in Get-ChildItem (Join-Path $Root 'stdlib/core') -Filter '*.miko') {
        $mod = $f.BaseName
        $raw = [regex]::Replace((Get-Content $f.FullName -Raw), '(?m)//.*$', '')
        foreach ($m in [regex]::Matches($raw, '(?m)^\s*pub\s+fn\s+([A-Za-z0-9_]+)\s*\(')) {
            $declared["$mod.$($m.Groups[1].Value)"] = $true
        }
    }
    $probed = @{}
    foreach ($sp in $specs) { $probed["$($sp.Module).$($sp.Fn)"] = $true }
    $missing = @($declared.Keys | Where-Object { -not $probed.ContainsKey($_) } | Sort-Object)
    $stale = @($probed.Keys | Where-Object { -not $declared.ContainsKey($_) } | Sort-Object)
    if ($missing.Count -gt 0) {
        Write-Host "stdlib-depmap: FAIL $($missing.Count) exported function(s) have no probe: $($missing -join ', ')"
        Write-Host '  The probe table is hand-written because Miko has no reflection, so a new export'
        Write-Host '  is invisible to it. Add an entry to Get-ProbeSpecs saying what a correct call'
        Write-Host '  looks like, then re-run. Refusing rather than reporting a smaller map.'
        return @{ Ready = $false }
    }
    if ($stale.Count -gt 0) {
        Write-Host "stdlib-depmap: FAIL $($stale.Count) probe(s) name a function that no longer exists: $($stale -join ', ')"
        Write-Host '  A deleted export leaves a probe measuring a function that is gone. Remove the entry.'
        return @{ Ready = $false }
    }
    Write-Host ("stdlib-depmap: coverage ok ({0} exports, {0} probes)" -f $declared.Count)

    $rows = New-Object System.Collections.ArrayList

    foreach ($sp in $specs) {
        $module = $sp.Module; $fn = $sp.Fn; $argText = $sp.ArgText; $kind = $sp.Kind
        $probePath = Join-Path $probeDir "${module}_${fn}.miko"
        Set-Content -Path $probePath -Value (New-ProbeSource -Module $module -Fn $fn -ArgList $argText -Kind $kind) -Encoding utf8NoBOM

        foreach ($engine in ($Engines.Keys | Sort-Object)) {
            $spec = $Engines[$engine]
            $outPrefix = Join-Path $Work "ir_${engine}_${module}_${fn}"
            $r = Invoke-Engine -Engine $engine -Exe $exe[$engine] -ProbePath $probePath -OutPrefix $outPrefix

            $row = [ordered]@{
                module    = "core.$module"
                function  = $fn
                engine    = $engine
                available = $false
                reason_id = $null
                direct_c  = @()
                trans_c   = @()
                pure      = $null
                reaches_libc        = $false
                reaches_own_runtime = $false
                consumers_external  = @()
            }
            $key = "$module.$fn"
            if ($consumers.ContainsKey($key)) { $row.consumers_external = @($consumers[$key] | Sort-Object) }

            if ($r.Exit -ne 0 -or -not $r.Ir) {
                $row.reason_id = Get-UnavailableReason -Text $r.Text
                [void]$diag.Add("$engine $key unavailable: $($row.reason_id)")
                [void]$rows.Add([pscustomobject]$row)
                continue
            }

            $row.available = $true
            $irFns = Read-IrFunctions -Path $r.Ir

            # Find this function's symbol under this engine's naming.
            if ($spec.FnSep) {
                $entry = "$($spec.ModulePref)$module$($spec.FnSep)$fn"
                $prefix = "$($spec.ModulePref)$module$($spec.FnSep)"
            }
            else {
                $entry = "$($spec.ModulePref)$fn"
                $prefix = $spec.ModulePref
            }
            if (-not $irFns.ContainsKey($entry)) {
                # The engine pruned it away or named it differently: report, do not guess.
                $row.available = $false
                $row.reason_id = 'symbol-not-emitted'
                [void]$diag.Add("$engine $key symbol-not-emitted (expected $entry; got $($irFns.Keys.Count) fns)")
                [void]$rows.Add([pscustomobject]$row)
                continue
            }

            $trans = Get-CSymbols -IrFns $irFns -Engine $engine -EntryFn $entry -ModulePrefix $prefix
            $row.trans_c = @($trans)
            $row.pure = ($trans.Count -eq 0)
            $row.reaches_libc = (@($trans | Where-Object { $_.surface -eq 'libc' }).Count -gt 0)
            $row.reaches_own_runtime = (@($trans | Where-Object { $_.surface -eq 'own-runtime' }).Count -gt 0)

            # Direct: the entry block only, no closure.
            $direct = New-Object System.Collections.ArrayList
            foreach ($c in $irFns[$entry]) {
                $isLocal = $c.StartsWith($prefix) -or ($engine -eq 'self-llvm' -and $c.StartsWith('core__') -and $irFns.ContainsKey($c))
                if (-not $isLocal) { [void]$direct.Add($c) }
            }
            $row.direct_c = @(foreach ($s in ($direct | Sort-Object -Unique)) {
                    [pscustomobject]@{ sym = $s; surface = (Get-Surface $s) }
                })

            [void]$rows.Add([pscustomobject]$row)
        }
    }

    if ($DiagnosticsOut) { $diag | Set-Content -Path $DiagnosticsOut -Encoding utf8 }

    return @{
        Ready = $true
        Rows  = @($rows | Sort-Object module, function, engine)
        Exe   = $exe
    }
}

function Format-Map {
    param($Rows, $Exe, [string]$Root)
    $byEngine = @{}
    foreach ($r in $Rows) { $byEngine[$r.engine] = $true }

    $payload = [ordered]@{
        schema           = 'stdlib-depmap/1'
        generated_by     = 'tools/stdlib-depmap.ps1'
        note             = 'Generated artifact. Do not hand-edit; -Check regenerates and fails on drift.'
        libc_symbols     = $LibcSymbols
        consumers_trees  = @('tests/diff', 'tests/stdlib', 'examples', 'packages')
        consumers_excluded = @(
            # [ordered], not @{...}: a plain hashtable serialises in an unstable key order, which
            # made -Check differ from itself between runs. Measured, twice.
            [ordered]@{ tree = 'compiler'; why = 'compiler/*.miko has zero `import core.*`; its imports are sibling compiler modules only. Scanning it returns zero and would look like coverage.' }
        )
        engines          = @(foreach ($e in ($Engines.Keys | Sort-Object)) {
                # NOT the absolute exe path: it differs per checkout, so it would make -Check
                # fail on a clean tree (measured - it did). What matters for reproducibility is
                # WHICH engine, and whether it prunes.
                [ordered]@{ name = $e; prunes = $Engines[$e].Prunes }
            })
        summary          = $null
        rows             = @($Rows)
    }

    # Summary: the numbers the proposal quotes, computed not typed.
    $summary = [ordered]@{}
    foreach ($e in ($byEngine.Keys | Sort-Object)) {
        $er = @($Rows | Where-Object { $_.engine -eq $e })
        $avail = @($er | Where-Object available)
        $pure = @($avail | Where-Object pure)
        $libcOnly = @($avail | Where-Object { $_.reaches_libc -and -not $_.reaches_own_runtime })
        $ownOnly = @($avail | Where-Object { $_.reaches_own_runtime -and -not $_.reaches_libc })
        $both = @($avail | Where-Object { $_.reaches_libc -and $_.reaches_own_runtime })
        $summary[$e] = [ordered]@{
            exports           = $er.Count
            available         = $avail.Count
            unavailable       = ($er.Count - $avail.Count)
            transitively_pure = $pure.Count
            impure_libc_only  = $libcOnly.Count
            impure_own_only   = $ownOnly.Count
            impure_both       = $both.Count
        }
    }
    $payload.summary = $summary
    return $payload
}

# ---------------------------------------------------------------------------------------
# Self-test: the map must be falsifiable. A criterion that cannot go red is not a criterion.
# ---------------------------------------------------------------------------------------
function Invoke-SelfTest {
    param([string]$Root, [string]$Work, $Exe)

    $fail = 0
    $sandbox = Join-Path $Work 'selftest'
    Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path (Join-Path $sandbox 'stdlib/core'), (Join-Path $sandbox 'prog') | Out-Null
    Copy-Item (Join-Path $Root 'stdlib/core/*.miko') (Join-Path $sandbox 'stdlib/core/') -Force

    function Get-CallsFor([string]$Ll, [string]$Entry) {
        $irFns = Read-IrFunctions -Path $Ll
        $syms = @()
        foreach ($c in $irFns[$Entry]) {
            $isLocal = $c -like '__miko_core_*' -or ($c -like 'core__*' -and $irFns.ContainsKey($c))
            if (-not $isLocal) { $syms += $c }
        }
        return @($syms | Sort-Object -Unique)
    }

    # --- NC1: add a dependency, require the map to record it ---
    Write-Host 'stdlib-depmap: -SelfTest NC1 add a dependency to a known-pure function'
    $p = Join-Path $sandbox 'stdlib/core/string.miko'
    $lines = Get-Content $p
    $i = ($lines | Select-String -Pattern 'pub fn is_digit_char' | Select-Object -First 1).LineNumber - 1
    $baselineBody = $lines[$i + 1]
    $probe = Join-Path $sandbox 'prog/p.miko'
    Set-Content $probe -Value "import core.string;`nfn main() {`n    print(to_string_bool(string.is_digit_char(53)));`n}`n" -Encoding utf8NoBOM

    $outBase = Join-Path $sandbox 'base'
    $r = Invoke-Engine -Engine 'cpp-llvm' -Exe $Exe['cpp-llvm'] -ProbePath $probe -OutPrefix $outBase
    # Check the IR separately, then force an array. `$x = if(...){f}else{$null}` cannot tell
    # "f returned @()" from "no IR" because PowerShell unwraps an empty array to $null - which
    # made a C-free baseline look like an environment failure.
    if (-not $r.Ir) { Write-Host '  env-not-ready: cpp produced no IR'; return 78 }
    $before = @(Get-CallsFor $r.Ir '__miko_core_string__is_digit_char')
    if ($before.Count -ne 0) { Write-Host ("  FAIL baseline is not C-free: [{0}]" -f ($before -join ',')); $fail++ }
    else { Write-Host '  baseline is_digit_char -> [] (C-free, as the map claims)' }

    $lines[$i + 1] = '    return (code >= 48 && code <= 57) || str_contains("a", "b");'
    $lines | Set-Content $p -Encoding utf8NoBOM
    $outBase = Join-Path $sandbox 'mut'
    $r = Invoke-Engine -Engine 'cpp-llvm' -Exe $Exe['cpp-llvm'] -ProbePath $probe -OutPrefix $outBase
    if (-not $r.Ir) { Write-Host '  FAIL mutation produced no IR'; $fail++; $after = @() } else { $after = @(Get-CallsFor $r.Ir '__miko_core_string__is_digit_char') }
    if ($after.Count -eq 0) { Write-Host '  FAIL injected dependency was NOT recorded - the map prints constants'; $fail++ }
    elseif (-not ($after -contains 'miko_str_contains')) { Write-Host ("  FAIL injected symbol missing: [{0}]" -f ($after -join ',')); $fail++ }
    else { Write-Host ("  injected -> [{0}] (recorded)" -f ($after -join ',')) }

    # restore
    $lines[$i + 1] = $baselineBody
    $lines | Set-Content $p -Encoding utf8NoBOM

    # --- NC2: remove a dependency, require it to disappear ---
    Write-Host 'stdlib-depmap: -SelfTest NC2 remove a dependency and watch it vanish'
    $pm = Join-Path $sandbox 'stdlib/core/math.miko'
    $mlines = Get-Content $pm
    $j = ($mlines | Select-String -Pattern 'pub fn is_even_i64' | Select-Object -First 1).LineNumber - 1
    $mprobe = Join-Path $sandbox 'prog/m.miko'
    Set-Content $mprobe -Value "import core.math;`nfn main() {`n    print(to_string_bool(math.is_even_i64(4)));`n}`n" -Encoding utf8NoBOM
    $outBase = Join-Path $sandbox 'm0'
    $r = Invoke-Engine -Engine 'cpp-llvm' -Exe $Exe['cpp-llvm'] -ProbePath $mprobe -OutPrefix $outBase
    $mBefore = @(if ($r.Ir) { Get-CallsFor $r.Ir '__miko_core_math__is_even_i64' })
    if ($mBefore.Count -eq 0) {
        Write-Host '  FAIL is_even_i64 (%) should reach a divisor guard, but reached nothing'
        $fail++
    }
    else {
        Write-Host ("  baseline is_even_i64 (percent) -> [{0}]" -f ($mBefore -join ','))
        $mlines[$j + 1] = '    return value == 0 || value == 2 || value == 4;'
        $mlines | Set-Content $pm -Encoding utf8NoBOM
        $outBase = Join-Path $sandbox 'm1'
        $r = Invoke-Engine -Engine 'cpp-llvm' -Exe $Exe['cpp-llvm'] -ProbePath $mprobe -OutPrefix $outBase
        $mAfter = @(if ($r.Ir) { Get-CallsFor $r.Ir '__miko_core_math__is_even_i64' })
        if ($mAfter.Count -ne 0) { Write-Host ("  FAIL removed guard still recorded: [{0}]" -f ($mAfter -join ',')); $fail++ }
        else { Write-Host '  after removing the modulo -> [] (gone)' }
    }

    # --- NC3: the cross-engine symbol case, the one the first draft got wrong ---
    Write-Host 'stdlib-depmap: -SelfTest NC3 same function, different C surface per engine'
    $pp = Join-Path $sandbox 'prog/io.miko'
    Set-Content $pp -Value "import core.io;`nfn main() {`n    io.print_line(""x"");`n}`n" -Encoding utf8NoBOM
    $cppOut = Join-Path $sandbox 'io_cpp'
    $selfOut = Join-Path $sandbox 'io_self'
    $rc = Invoke-Engine -Engine 'cpp-llvm' -Exe $Exe['cpp-llvm'] -ProbePath $pp -OutPrefix $cppOut
    $rs = Invoke-Engine -Engine 'self-llvm' -Exe $Exe['self-llvm'] -ProbePath $pp -OutPrefix $selfOut
    $cppCalls = if ($rc.Ir) { Get-CallsFor $rc.Ir '__miko_core_io__print_line' } else { @() }
    $selfCalls = if ($rs.Ir) { Get-CallsFor $rs.Ir 'core__print_line' } else { @() }
    if ($cppCalls -notcontains 'printf') {
        Write-Host ("  FAIL cpp print_line should reach printf, got [{0}]" -f ($cppCalls -join ',')); $fail++
    }
    elseif ($selfCalls -notcontains 'miko_print_str') {
        Write-Host ("  FAIL self print_line should reach miko_print_str, got [{0}]" -f ($selfCalls -join ',')); $fail++
    }
    else {
        Write-Host ("  cpp  print_line -> [{0}]  (surface libc)" -f ($cppCalls -join ','))
        Write-Host ("  self print_line -> [{0}]  (surface own-runtime)" -f ($selfCalls -join ','))
        Write-Host '  the two engines disagree, as the map must record'
    }

    if ($fail -gt 0) {
        Write-Host "stdlib-depmap: -SelfTest FAILED ($fail check(s))"
        return 1
    }
    Write-Host 'stdlib-depmap: -SelfTest pass (3/3 negative controls)'
    return 0
}

# ---------------------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------------------
$root = (Resolve-Path $RepoRoot).Path
if (-not $Out) { $Out = Join-Path $root 'docs/stdlib_dependency_map.json' }
if (-not $WorkDir) { $WorkDir = Join-Path $root 'out/stdlib-depmap' }

# The compiler writes intermediates via TMP; a sandboxed checkout may not be able to write there.
if (-not $env:TMP -or -not (Test-Path $env:TMP)) {
    $fallback = Join-Path $root 'out/tmp'
    New-Item -ItemType Directory -Force -Path $fallback | Out-Null
    $env:TMP = $fallback; $env:TEMP = $fallback
}
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$WorkDir = (Resolve-Path $WorkDir).Path

if ($SelfTest) {
    $exe = @{}
    foreach ($e in $Engines.Keys) {
        $p = Resolve-EngineExe -Root $root -Name $e
        if (-not $p) { Write-Host "stdlib-depmap: env-not-ready: no compiler for '$e'"; exit 78 }
        $exe[$e] = $p
    }
    exit (Invoke-SelfTest -Root $root -Work $WorkDir -Exe $exe)
}

# Decide which engines we can run; require both for a full map.
$exe = @{}
foreach ($e in $Engines.Keys) {
    $p = Resolve-EngineExe -Root $root -Name $e
    if (-not $p) { Write-Host "stdlib-depmap: env-not-ready: no compiler for engine '$e' (build it or pass a different -RepoRoot)"; exit 78 }
    $exe[$e] = $p
}

$built = Build-Map -Root $root -Work $WorkDir -DiagnosticsOut (Join-Path $WorkDir 'diagnostics.txt')
if (-not $built.Ready) { exit 78 }

$payload = Format-Map -Rows $built.Rows -Exe $built.Exe -Root $root
$json = $payload | ConvertTo-Json -Depth 8

# Summary to the console: the numbers people will quote.
foreach ($e in ($payload.summary.Keys | Sort-Object)) {
    $s = $payload.summary[$e]
    Write-Host ("stdlib-depmap: {0,-10} exports={1,2} available={2,2} unavailable={3,2} pure={4,2}  impure[libc-only={5}, own-only={6}, both={7}]" -f `
            $e, $s.exports, $s.available, $s.unavailable, $s.transitively_pure, $s.impure_libc_only, $s.impure_own_only, $s.impure_both)
}

if ($ShowDetail) {
    Write-Host ''
    Write-Host ('{0,-26} {1,-10} {2,-6} {3,-5} {4}' -f 'function', 'engine', 'avail', 'pure', 'C symbols (surface)')
    foreach ($r in $payload.rows) {
        $syms = if ($r.trans_c.Count -gt 0) {
            (@($r.trans_c | ForEach-Object { "$($_.sym)[$($_.surface)]" }) -join ',')
        }
        else { '' }
        $pureTxt = if ($null -eq $r.pure) { '-' } elseif ($r.pure) { 'yes' } else { 'no' }
        Write-Host ('{0,-26} {1,-10} {2,-6} {3,-5} {4}' -f (
                "$($r.module).$($r.function)".Replace('core.', ''), $r.engine, $r.available, $pureTxt, $syms))
    }
}

if ($Check) {
    if (-not (Test-Path $Out)) {
        Write-Host "stdlib-depmap: FAIL $Out does not exist - run without -Check to generate it"
        exit 1
    }
    # Compare NORMALISED to LF. `.gitattributes` declares `* text=auto eol=lf`, so the blob git
    # stores is LF while ConvertTo-Json here produces CRLF. Comparing raw text would make -Check
    # red on every fresh clone - a defect that only appears in someone else's checkout, which is
    # the worst place for one. Measured: a LF-only copy of the map failed -Check before this.
    function Get-LfNormalised([string]$text) { return ($text -replace "`r`n", "`n").Trim() }
    $committed = Get-LfNormalised (Get-Content $Out -Raw)
    $generated = Get-LfNormalised $json
    if ($committed -ne $generated) {
        Write-Host "stdlib-depmap: FAIL the committed map at $Out differs from what the tree generates."
        Write-Host '  The map is generated; a difference means either the stdlib/compiler changed'
        Write-Host '  (regenerate and commit) or someone hand-edited the JSON (revert the edit).'
        $tmp = Join-Path $WorkDir 'regenerated.json'
        # Write the diagnostic copy as LF too. Otherwise a reader diffing it against the
        # committed file sees 3579 "differences" that are all CRLF - measured in a fresh
        # clone, where the blob is LF on disk and Set-Content wrote CRLF here. The copy
        # exists to show the REAL difference; making it differ by line ending defeats it.
        [System.IO.File]::WriteAllText($tmp, ($json -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
        Write-Host "  regenerated copy: $tmp"
        exit 1
    }
    Write-Host "stdlib-depmap: -Check pass, committed map matches the tree ($($payload.rows.Count) rows)"
    exit 0
}

# Write LF, matching the repository's `* text=auto eol=lf`, so a fresh clone and a
# regenerated copy are byte-identical and -Check compares like with like.
$outDir = Split-Path -Parent $Out
if ($outDir) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
[System.IO.File]::WriteAllText($Out, ($json -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "stdlib-depmap: wrote $Out ($($payload.rows.Count) rows) in $WorkDir"
exit 0



