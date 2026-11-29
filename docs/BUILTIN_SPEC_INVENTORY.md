# Miko stage0 builtin contract inventory

This document is the baseline for consolidating builtin metadata. It records the current contract before any execution-path change.

## Contract vocabulary

- `i64`, `f64`, `bool`, `char`, `string`, `vec<T>`, and `any-value` describe the current static or runtime value category.
- `runtime error` means the interpreter raises a diagnosable error for an invalid call or value.
- `native lowering` identifies the current LLVM path. A `miko_*` symbol is supplied by `runtime/miko_runtime.c` and declared in `runtime/miko_runtime.h`.
- `compiler/*.miko` is the self-hosted compiler. It calls these names as source-level builtins. It does not currently consume a machine-readable builtin declaration table.
- `stdlib wrapper` records wrappers in `stdlib/core/*.miko`. `—` means no wrapper was found in the current standard library.

## Inventory

| Name | Current signature and arity | Category | Interpreter | NativeCompiler | Self-hosted source | C runtime ABI | stdlib wrapper |
|---|---|---|---|---|---|---|---|
| `print` | `(any-value) -> void`, 1 | console | `Interpreter.cpp:85` | `NativeCompiler.cpp:1499` | Used throughout `compiler/*.miko` | Typed symbols `miko_print_i64`, `miko_print_f64`, `miko_print_bool`, `miko_print_char`, `miko_print_str` | `io.print_line` |
| `len` | `(string\|array\|vec) -> i64`, 1 | collection/string | `:93` | `:1509` | Used throughout compiler | `miko_str_len` for native strings, aggregate lowering for arrays/vecs | `string.string_len` |
| `input` | `() -> string`, 0 | console | `:109` | `:1529` | `codegen_c.miko`, compiler modules | `miko_input` | `io.read_line` |
| `arg_count` | `() -> i64`, 0 | process | `:118` | `:1536` | `codegen_c.miko` and compiler driver | `miko_arg_count` | — |
| `arg_at` | `(i64) -> string`, 1 | process | `:125` | `:1543` | — | `miko_arg_at` | — |
| `char_at` | `(string, i64) -> char`, 2 | string | `:136` | `:1550` | Used throughout compiler | `miko_char_at` | — |
| `substring` | `(string, i64, i64) -> string`, 3 | string | `:151` | `:1560` | Used throughout compiler | `miko_substring` | — |
| `read_file` | `(string) -> string`, 1 | file I/O | `:169` | `:1573` | `build_compiler.miko`, `codegen_c.miko` | `miko_read_file` | `io` comment only |
| `run_command` | `(string) -> i64`, 1 | process/toolchain | `:182` | `:1584` | `build_compiler.miko` | `miko_run_command` | — |
| `write_file` | `(string, string) -> void`, 2 | file I/O | `:198` | `:1599` | `build_compiler.miko` | `miko_write_file` | `io` comment only |
| `file_open` | `(string, string) -> i64`, 2 | file handle | `:217` | `:1612` | — | `miko_file_open_handle` | — |
| `file_read` | `(i64) -> string`, 1 | file handle | `:236` | `:1624` | — | `miko_file_read_handle` | — |
| `file_write` | `(i64, string) -> bool`, 2 | file handle | `:250` | `:1632` | — | `miko_file_write_handle` | — |
| `file_close` | `(i64) -> bool`, 1 | file handle | `:263` | `:1656` | — | `miko_file_close_handle` | — |
| `file_is_open` | `(i64) -> bool`, 1 | file handle | `:276` | `:1646` | — | `miko_file_is_open_handle` | — |
| `file_destroy` | `(i64) -> void`, 1 | file handle | `:284` | `:1651` | — | `miko_file_destroy_handle` | — |
| `seed_i64` | `(i64) -> void`, 1 | random | `:292` | `:1666` | — | `miko_seed_i64` | — |
| `rand_i64` | `() -> i64`, 0 | random | `:300` | `:1675` | — | `miko_rand_i64` | — |
| `vec_new` | `() -> vec<T>`, 0 | collection | `:320` | `:1682` | Used by stdlib/compiler | `miko_vec_*` aggregate path | `collections` |
| `vec_push` | `(vec<T>, T) -> void`, 2 | collection | `:327` | `:1689` | Used by stdlib/compiler | `miko_vec_*` aggregate path | `collections` |
| `vec_pop` | `(vec<T>) -> T`, 1 | collection | `:337` | `:1702` | Used by stdlib/compiler | `miko_vec_*` aggregate path | `collections` |
| `vec_set` | `(vec<T>, i64, T) -> void`, 3 | collection | `:351` | `:1713` | Used by stdlib/compiler | `miko_vec_*` aggregate path | `collections` |
| `vec_clear` | `(vec<T>) -> void`, 1 | collection | `:365` | `:1727` | — | `miko_vec_*` aggregate path | — |
| `vec_reserve` | `(vec<T>, i64) -> void`, 2 | collection | `:374` | `:1739` | — | `miko_vec_*` aggregate path | — |
| `to_string_i64` | `(i64) -> string`, 1 | conversion | `:387` | `:1752` | — | `miko_i64_to_string` | — |
| `to_string_f64` | `(f64) -> string`, 1 | conversion | `:394` | `:1760` | — | `miko_f64_to_string` | — |
| `to_string_bool` | `(bool) -> string`, 1 | conversion | `:403` | `:1768` | — | `miko_bool_to_string` | — |
| `to_string_char` | `(char) -> string`, 1 | conversion | `:410` | `:1778` | — | `miko_char_to_string` | — |
| `str_to_i64` | `(string) -> i64`, 1 | conversion | `:421` | `:1790` | — | `miko_str_to_i64` | — |
| `str_to_f64` | `(string) -> f64`, 1 | conversion | `:438` | `:1811` | — | `miko_str_to_f64` | — |
| `str_index_of` | `(string, string) -> i64`, 2 | string | `:455` | `:1843` | — | `miko_str_index_of` | `string.index_of` |
| `str_contains` | `(string, string) -> bool`, 2 | string | `:468` | `:1855` | — | `miko_str_contains` | `string.contains` |
| `append_str` | `(string, string) -> string`, 2 | string | `:475` | `:1831` | — | `miko_str_append` | `string` internals |
| `sqrt_f64` | `(f64) -> f64`, 1 | math | `:485` | `:1873` intrinsic | — | `sqrt`/libm or LLVM intrinsic | `math` comment only |
| `floor_f64` | `(f64) -> f64`, 1 | math | `:492` | `:1873` intrinsic | — | `floor`/libm or LLVM intrinsic | `math` comment only |
| `ceil_f64` | `(f64) -> f64`, 1 | math | `:499` | `:1873` intrinsic | — | `ceil`/libm or LLVM intrinsic | `math` comment only |
| `round_f64` | `(f64) -> f64`, 1 | math | `:506` | `:1873` intrinsic | — | `round`/libm or LLVM intrinsic | `math` comment only |
| `f64_to_i64` | `(f64) -> i64`, 1 | conversion | `:513` | `:1885` | — | native conversion | — |
| `exit` | `(i64) -> void`, 1 | process | `:520` | `:1893` | — | `miko_exit` | — |
| `eprint` | `(string) -> void`, 1 | console | `:528` | `:1903` | — | `miko_eprint` | `io.eprint_line` |
| `file_exists` | `(string) -> bool`, 1 | file I/O | `:536` | `:1939` | — | `miko_file_exists` | `io` comment only |
| `clock_ms` | `() -> i64`, 0 | time | `:545` | `:1919` | — | `miko_clock_ms` | — |
| `mono_ms` | `() -> i64`, 0 | time | `:555` | `:1929` | — | `miko_mono_ms` | — |

## Ownership and duplication findings

1. `include/miko/Builtins.h` now owns the source-level name whitelist and read-only metadata table. Execution behavior, error wording, lowering implementation, and ABI ownership remain in their existing files.
2. `src/runtime/Interpreter.cpp` owns interpreter dispatch, argument-count checks, dynamic value checks, and runtime error wording.
3. `src/codegen/NativeCompiler.cpp` owns native dispatch, static builtin type checks, lowering selection, and native error wording. The same name is checked in both call lowering and expression type inference.
4. `compiler/*.miko` owns self-hosted source-level recognition and code generation. It has no imported builtin table. `compiler/codegen_c.miko` additionally contains textual rewrite and generated C helper mappings.
5. `runtime/miko_runtime.h` and `runtime/miko_runtime.c` own the C ABI for the native backend. Some builtins lower to aggregate operations or LLVM intrinsics instead of a single C symbol.
6. `stdlib/core/*.miko` owns convenience wrappers. The wrappers do not declare the stage0 builtin contract.

## Differences that block a lossless first integration

- `vec<T>` is generic in the static language, while the interpreter stores a runtime `Vec` without a static element type. Metadata must represent the generic shape without claiming a concrete element type.
- `print` accepts the broad set of values supported by each backend's printer. A single `any-value` category must remain descriptive and cannot replace backend-specific printable-type checks.
- File-handle invalid-handle behavior is intentionally different in places. The interpreter returns empty/false values for some invalid handles, while native lowering delegates to the C runtime contract. Metadata may describe the public signature and error class, but must not rewrite these behaviors.
- `substring` clamps an overlong length in native/runtime paths, while the interpreter uses `std::string::substr` after validating the start. The shared table must record the boundary separately from static signature validation.
- `run_command`, `exit`, and time functions have host/process semantics that are implemented separately by the interpreter and native runtime.
- `compiler/codegen_c.miko` has textual helper aliases such as `strlen`, `miko_char_at`, and `miko_substring`; these are lowering mappings, not additional source-level builtins.

## Baseline commands

```powershell
cmake -S . -B build-vs-llvm -G "Visual Studio 18 2026" -A x64 -DMIKO_ENABLE_LLVM=ON
cmake --build build-vs-llvm --config Release --target miko
ctest --test-dir build-vs-llvm -C Release --output-on-failure
pwsh -NoProfile -File tools/difftest.ps1 -RepoRoot . -ShowDetail
pwsh -NoProfile -File tools/bootstrap.ps1 -RepoRoot . -Generations 2
```
