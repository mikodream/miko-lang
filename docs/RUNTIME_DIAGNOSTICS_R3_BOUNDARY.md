# R3 runtime location placeholder boundary

Status: read-only preparation. R2 owns the `miko_runtime_fail` declaration and `emit_runtime_check` call-site switch. R3 starts only after R2 is accepted. R3 changes `compiler/codegen_ll.miko` in `dwarf_finish` only.

## Scope

R3 resolves the location argument left by R2 on the dedicated runtime-failure call. The pass adds the source location string and leaves runtime rendering, error wording, exit behavior, and stdout behavior unchanged.

Allowed R3 change

- `compiler/codegen_ll.miko`, function `dwarf_finish`
- a module-scope location-constant accumulator local to `dwarf_finish`, plus its final assembly into the returned IR

Forbidden R3 changes

- `runtime/miko_runtime.*`
- `emit_runtime_check`
- guard call sites for division and array bounds
- `GenState` shape or statement emission
- `ir_runtime_decls`
- F0 diagnostic files
- Interpreter, NativeCompiler, tests, fixtures, CMake, CI, release pins, and CLI

## Existing location mechanism

`dwarf_finish(ir, source_path)` already performs a single line-oriented pass.

1. It recognizes `define` lines and opens a function body.
2. A `;@miko <line>` marker sets `pending_line` to the source line number.
3. While `body_open` and `pending_line > 0`, `dwarf_takes_dbg(body)` selects instructions that may receive `!dbg`.
4. The pass emits a `!DILocation(line: pending_line, column: 0, scope: current_scope)` and appends it to the instruction.
5. At a function close, it resets `body_open` and `pending_line` to zero.
6. Calls before the first marker use the existing `;@pend` placeholder and `dwarf_resolve_pending` resolves them after the scan.

R3 must reuse this `pending_line` state. It must not add a second line tracker and must not thread a source line through emitters.

## R3 insertion point

The location rewrite belongs in the existing body scan immediately after the `;@miko` marker branch and before the generic `dwarf_takes_dbg` branch. The match must be narrow.

A line is eligible only when all conditions hold.

- `body_open` is true.
- `pending_line > 0`.
- The instruction contains the dedicated `@miko_runtime_fail(` call emitted by R2.
- The location argument is still the final `ptr null` placeholder.
- The line is an instruction that remains valid after replacing only the final argument.

R3 builds a module-scope string constant for `source_path:pending_line`, replaces the final location argument, then lets the ordinary debug-location path append `!dbg` to the same instruction. The internal DWARF `column: 0` remains an unknown value and is not rendered. The first `code` placeholder remains untouched. The message pointer remains untouched.

If no pending line exists, R3 leaves the location argument null. This is the defined null-location fallback and keeps the IR valid.

## Path invariant

The embedded location path must be relative and use forward slashes.

- `compiler/main_ll.miko` supplies source paths using strings such as `compiler/<module>.miko`.
- R3 must preserve that representation and must not call an absolute-path operation.
- R3 must normalize `\\` to `/` before constructing the location string if a caller supplies a Windows-form path.
- R3 must not include the host checkout prefix, drive letter, or backslash in the runtime location string.
- The same normalized path and source line must be used in the IR constant on Windows, Linux, and macOS.

The existing `dwarf_dir_of`, `dwarf_name_of`, and `dwarf_escape` helpers serve DWARF metadata and must remain semantically unchanged. R3's runtime location string is a separate escaped IR string constant, even when it uses the same source path.

## IR and hash expectations

R3 is expected to change generated IR and therefore the bootstrap hash. The expected changes are limited to

- one or more module-scope string constants for runtime locations
- replacement of the final `ptr null` on the R2 runtime-failure call
- existing `!dbg` metadata attached by the current `pending_line` mechanism

R3 must not change ordinary instruction ordering, guard conditions, messages, or terminators. The generated call remains terminating through R2's existing `unreachable` path.

Record for each generation

- full SHA-256 and first 16 hexadecimal characters
- byte length
- normalized source path used in the location constant
- whether generation behavior and runtime diagnostics pass

Stop R3 if the hash changes outside the expected location constants, if generation 2 and 3 differ, or if the normalized path differs across platforms.

## Verification matrix

### IR-only checks

```powershell
pwsh -NoProfile -File tools\runtime-diag.ps1 -RepoRoot . -IROnly
Select-String -Path out\runtime-diag\*.ll -Pattern 'miko_runtime_fail|ptr null|:3:'
```

The checker must confirm both guard cases have a non-null location argument, valid IR, the expected relative path, and the expected line. It must reject a missing location, an absolute path, a backslash path, or a location attached to an ordinary `eprint` call.

### Linked checks

```powershell
pwsh -NoProfile -File tools\runtime-diag.ps1 -RepoRoot . -Compiler dist\miko.exe
```

For both `10_array_bounds.miko` and `11_div_zero.miko`, capture stdout and stderr separately. Require empty stdout, exit 1, `error:` as the stderr first line, and ` --> file:line` as the location line. The checker rejects a fabricated third numeric segment. The verified line must be the source line of the failing guard statement, not the function start line and not the first marker line. R3 acceptance checks this independently with `10_array_bounds.miko` and `11_div_zero.miko`.

### Bootstrap checks

```powershell
pwsh -NoProfile -File tools\bootstrap.ps1 -RepoRoot . -Generations 3
```

R3 passes only when generation 2 and generation 3 IR hashes match and all existing behavior cases pass. A failure caused by the existing bootstrap C-syntax `@line` issue remains a pre-existing quality finding and must retain its original log.

## Rollback point

R3 is a separate commit after R2.

- Revert R3 only to remove location enrichment while retaining R2's dedicated runtime-failure call and compatibility renderer.
- The resulting IR must remain valid because R2's null-location fallback is intentional.
- Revert R2 separately to restore the previous `miko_eprint_str` plus `exit` guard path.
- Do not update release hash pins in R3. Pin changes belong to a later, separately approved CI/release batch.
