# Runtime diagnostics execution plan

Status: submitted for Team Lead approval. This document contains the implementation boundary and verification matrix. It does not change runtime code, self-hosted codegen, CI, fixtures, or expected-output files.

## Approved format contract

Runtime failures use the compatibility shell below.

```text
error: <message>
 --> <file>:<line>:<column>
<source line when the caller has source text>
<circumflex caret when the caller has source text>
```

`stdout` stays empty for a runtime failure. `E_*` values remain internal structured fields or optional extensions. They do not appear in the first line during this batch, so existing `error:` matching remains valid.

A runtime binary normally has a source location string but does not embed source text. The runtime implementation therefore emits the first two lines. A diagnostic-aware caller that still owns the source may add the source line and caret without changing the runtime message or location fields.

## Existing baseline

The same division-by-zero case currently reports the following on stderr.

| Engine | Existing stderr | Existing stdout | Exit |
|---|---|---|---:|
| C++ interpreter (`--run`) | `error: division by zero` | empty | 1 |
| C++ LLVM backend | `runtime error: division by zero` | empty | 1 |
| Self-hosted LLVM backend | `division by zero` | empty | 1 |

The self-hosted array-bounds case currently reports `array index out of bounds` with empty stdout and exit 1.

The target self-hosted output for division by zero is:

```text
error: division by zero
 --> tests/diff/11_div_zero.miko:3:12
```

The target self-hosted output for array bounds is:

```text
error: array index out of bounds
 --> tests/diff/10_array_bounds.miko:<verified-column>
```

The exact column is taken from the emitted `!DILocation` and recorded by the runtime diagnostic checker. No column is guessed in the implementation plan.

## Files in the implementation batch

| File | Planned change | Ownership |
|---|---|---|
| `runtime/miko_runtime.h` | Add the runtime-failure declaration and document fields, exit behavior, and null-location fallback | Runtime |
| `runtime/miko_runtime.c` | Add the compatibility-shell renderer. Keep `miko_runtime_error` unchanged for old IR and stage0 artifacts | Runtime |
| `compiler/codegen_ll.miko` | Emit the new runtime-failure call for generated guards, declare the symbol, and resolve a location placeholder in `dwarf_finish` | Self-hosted codegen |
| `tools/runtime-diag.ps1` | Validate IR-only and linked modes, stderr shape, empty stdout, and exit classification | Toolchain |
| `tests/diff/10_array_bounds.stderr` | Record the self-hosted stderr contract after implementation | Test fixture |
| `tests/diff/11_div_zero.stderr` | Record the self-hosted stderr contract after implementation | Test fixture |
| `docs/ERROR_MODEL.md` | Mark the implemented self-hosted runtime location contract | Documentation |
| `BUILD.md` | Document runtime failure output and mixed-version linking behavior | Documentation |

The following files are explicitly excluded from this batch: `include/miko/diagnostic/*`, `src/diagnostic/*`, `include/miko/lexer/Token.h`, `src/runtime/Interpreter.cpp`, `src/codegen/NativeCompiler.cpp`, `stdlib/*`, `CMakeLists.txt`, existing `tests/diff/*.miko`, existing `.expected` files, `.github/workflows/*`, and `release.yml`.

CI and release changes require a separate approval after the local implementation and matrix pass. They are not part of this batch.

## IR change points

1. `compiler/codegen_ll.miko::emit_runtime_check` changes the failure block from the shared user-output path plus `exit` to a dedicated `miko_runtime_fail` call. The call carries `code`, `message`, and `where` pointers. The code and location begin as null placeholders where they are not yet available. `unreachable` remains in the IR.
2. `compiler/codegen_ll.miko::ir_runtime_decls` adds `declare void @miko_runtime_fail(ptr, ptr, ptr)`. Existing `miko_runtime_error`, `miko_eprint_str`, and `exit` declarations remain unchanged for existing generated code paths.
3. `compiler/codegen_ll.miko::dwarf_finish` recognizes only the dedicated placeholder call inside a function body with a pending Miko source line. It injects a module-scope location string and replaces only the location argument. It must preserve the code placeholder and all unrelated calls.
4. The location string uses the compiler's existing source path representation. It remains relative and uses forward slashes so self-hosted IR hashes stay cross-platform stable.
5. No `GenState` field is added. No ordinary `eprint` call is rewritten. No source-level language or ABI signature changes.

Expected IR evidence for each guard is a call resembling:

```llvm
call void @miko_runtime_fail(ptr null, ptr <message>, ptr <location>), !dbg !<location>
unreachable
```

The exact symbol/constant numbering is implementation output and is checked by semantic patterns rather than hard-coded IDs.

## Exit-code and environment classification

The runtime program failure remains exit code `1`. The checker must distinguish it from test-environment failures.

| Condition | Required checker result | Exit code |
|---|---|---:|
| IR emitted, guard call and location validated | pass | 0 |
| Linked program fails as intended and emits stderr with empty stdout | pass | 0 |
| Program under test returns an unexpected result or output | failure | 1 |
| IR missing, malformed, or location absent | failure | 1 |
| Compiler/linker/runtime dependency is absent before the test can start | environment unavailable | 78 |
| Tool starts but produces a wrong diagnostic | failure | 1 |
| Test times out or crashes | failure | 1 |

`78` is reserved for an unavailable test environment. It must never be used for a compiler defect, malformed IR, wrong stderr, wrong stdout, wrong runtime exit code, timeout, or crash. The script prints the reason before exiting so CI callers can classify it.

`-IROnly` validates emitted IR and does not invoke a linker or runtime program. Link mode validates the generated IR, links it, runs the two failure cases, captures stdout and stderr separately, and checks exit code 1. The default mode may return 78 only when the required compiler/linker is absent before execution begins.

## Test matrix

| Case | Engine/mode | Assertions | Expected classification |
|---|---|---|---|
| `11_div_zero.miko` | C++ interpreter baseline | stderr remains `error: division by zero`, stdout empty, exit 1 | baseline record only |
| `11_div_zero.miko` | C++ LLVM backend baseline | existing `runtime error: division by zero`, stdout empty, exit 1 | baseline record only |
| `11_div_zero.miko` | self-hosted `-IROnly` | dedicated call, non-null location constant, source line 3, valid IR | pass or 1 |
| `11_div_zero.miko` | self-hosted link | stderr starts `error:`, location has file/line/column, stdout empty, exit 1 | pass or 1 |
| `10_array_bounds.miko` | C++ interpreter baseline | existing runtime classification, stdout empty, exit 1 | baseline record only |
| `10_array_bounds.miko` | C++ LLVM backend baseline | existing runtime classification, stdout empty, exit 1 | baseline record only |
| `10_array_bounds.miko` | self-hosted `-IROnly` | dedicated call, non-null location constant, valid IR | pass or 1 |
| `10_array_bounds.miko` | self-hosted link | stderr starts `error:`, location has file/line/column, stdout empty, exit 1 | pass or 1 |
| normal `16_builtins.miko` | self-hosted link | ordinary `eprint` remains ordinary user stderr output, no runtime-failure rewrite | pass or 1 |
| malformed/absent toolchain | checker startup | no program verdict inferred | 78 |
| forced bad line/message | both modes | checker must reject mismatch | 1 |

The two C++ rows are recorded to preserve the existing three-engine classification. This batch changes only the self-hosted backend. It does not silently claim that all three engines have already converged.

## Bootstrap and hash handling

The implementation changes self-hosted IR text, so the existing pinned hash is expected to change. The implementation batch records for every generation:

- generation number
- IR byte length
- full SHA-256
- first 16 hexadecimal characters used by the release pin
- compiler input generation
- whether the behavioral matrix passed

A hash change is expected after the approved IR change. The stop conditions are stricter:

1. Stop if generation 1 cannot emit valid IR.
2. Stop if any generation cannot link or the runtime diagnostic matrix fails.
3. Stop if generation 2 and generation 3 hashes differ after the change.
4. Stop if hashes differ across supported platform jobs after path normalization rules are applied.
5. Stop if a hash changes without a corresponding planned IR change.

The release pin is updated only in a separately approved release/CI batch after the local three-generation result is recorded. The old pin remains the rollback reference until that approval.

## Rollback layers

Commits must follow this order after approval.

1. Runtime declaration and renderer. Reverting this layer leaves old generated IR valid because no caller exists yet.
2. Self-hosted call-site switch. Reverting this layer returns generated guards to the old `miko_eprint_str` plus `exit` path.
3. Location placeholder pass. Reverting this layer drops location enrichment while retaining the dedicated runtime failure call and message behavior.
4. Checker and stderr fixtures. Reverting this layer removes the new gate while source/runtime changes can still be inspected manually.
5. Documentation. Revert independently.
6. CI/release pin. This is outside the current batch and must move with the corresponding IR implementation commit if later approved.

A full rollback reverts layers in reverse order. The release hash is never updated independently of the self-hosted IR change.

## F0 interface dependency

F0 defines `DiagnosticCode` and the internal diagnostic fields. This runtime batch depends on the following interface decisions only:

- runtime code is carried as an internal or optional structured field and is not rendered in the first `error:` line;
- `message` remains the existing public wording for division by zero and array bounds;
- `where` is rendered as ` --> file:line:column` when available;
- source text and caret are added only by a caller that owns source text, and are never fabricated by the binary runtime;
- `stdout` remains empty for runtime failures;
- F0's static code namespace remains separate from runtime code allocation until a shared code table is approved.

This plan does not include a dependency on F0 implementation files and does not modify them. If F0 changes the location field shape or makes `error[E_*]:` mandatory, this batch pauses before implementation because that would change the compatibility shell and bootstrap hash.

## Staged execution batches

| Batch | Files | IR/hash effect | Verification | Rollback |
|---|---|---|---|---|
| R0 baseline | no source changes. Attach old three-engine output table and current bootstrap hash | none | `pwsh -NoProfile -File tools/bootstrap.ps1 -RepoRoot . -Generations 2`, capture gen hashes | discard report |
| R1 runtime API | `runtime/miko_runtime.h`, `runtime/miko_runtime.c` | no generated IR change because no caller changes | build runtime resource tests and compile the existing compiler | revert R1, old callers remain valid |
| R2 call-site switch | `compiler/codegen_ll.miko` declaration and `emit_runtime_check` only | IR gains `miko_runtime_fail` calls and null location placeholders. Hash changes are expected | emit IR for both failure cases, assemble IR, run old/new stderr comparison | revert R2 to old `miko_eprint_str` plus `exit` |
| R3 location pass | `compiler/codegen_ll.miko` `dwarf_finish` only | IR gains module-scope location constants and populated location arguments. Hash changes again | `-IROnly` checker, linked checker, three-generation bootstrap | revert R3, retain R2 message path without location |
| R4 checker and fixtures | `tools/runtime-diag.ps1`, two `.stderr` fixtures | no compiler IR change | checker in `-IROnly` and link modes, forced mismatch must exit 1 | revert R4, retain implementation for manual checks |
| R5 docs | this plan, `docs/ERROR_MODEL.md`, `BUILD.md` | none | documentation review and line-ending check | revert documentation only |
| R6 CI/release | `.github/workflows/*`, `release.yml` only after separate approval | release pin changes to recorded stable hash | gate and release jobs, cross-platform hash comparison | revert workflow/pin together with implementation |

R1 through R4 require an approval at the start of each implementation batch. No batch writes `runtime/*` or `compiler/codegen_ll.miko` until the corresponding approval is recorded.

## Approval gate

This execution plan requests approval for the staged implementation sequence and its file boundaries. It does not request permission to modify runtime or self-hosted codegen yet. After approval, implementation proceeds one layer at a time, with the old/new three-engine output table and the test matrix attached to the completion report.
