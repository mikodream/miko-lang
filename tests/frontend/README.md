# tests/frontend — F2 parser/AST regression

The C++ frontend gives every AST node a half-open `SourceSpan` and recovers from
syntax errors without stopping at the first one. This directory pins both down.

Nothing here needs a build-system target. The runner compiles a small probe
directly from `src/parser/Parser.cpp`, `src/ast/Ast.cpp`, `src/lexer/Lexer.cpp`,
`src/lexer/Token.cpp` and `src/diagnostic/Diagnostic.cpp`, runs it over the cases,
and asserts what it prints. The probe executable and all intermediates land in
`out/frontend-regression/`, which is ignored.

## Running

```
pwsh -NoProfile -File tests/frontend/run.ps1
```

| switch | what it adds |
| --- | --- |
| `-Only <names…>` | run the named cases only |
| `-Update` | rewrite the checked-in `.expected` files |
| `-ScanRepo` | every `.miko` in the repo: invariants, plus "valid programs stay valid" |
| `-DumpBaseline` | `--debug-ast` byte-compare against a binary from the starting commit |
| `-CheckedIterators` | build the probe with MSVC `/MTd /D_ITERATOR_DEBUG_LEVEL=2` |

`-CheckedIterators` needs `cl.exe` on `PATH`, so run it from a VS developer prompt.
On this machine that means also pointing `TMP`/`TEMP` at a writable directory: the
linker that `dist/miko.exe` spawns cannot create temp files under the default one.

`-DumpBaseline` defaults to `../miko-head-baseline/build-head/Release/miko.exe`; a
separate checkout is used on purpose, because comparing a build against itself
proves nothing.

## What the probe prints

One record per line, so a diff is readable without a schema:

```
LEXDIAG <code> <severity> <line:col> <start> <end> <message>
NODE <path> <start>..<end>
DIAG <code> <severity> <line:col> <line:col> <start> <end> <message>
STREAM <shape> nodes=<n> diagnostics=<n> span=<a>..<b>
SORTCHECK ok
DUMP            (followed by program->dump() verbatim)
SUMMARY nodes=<n> diagnostics=<n> legacy=<n> tooMany=<bool>
MISMATCH <invariant> <detail>
```

`DUMP` is the whole AST as the compiler prints it, checked in verbatim: the span
work must not change a single byte of it.

## Invariants

The probe checks these in-process and prints `MISMATCH` when one fails. Any
`MISMATCH` line fails the run.

| id | claim |
| --- | --- |
| INV1 | `start.offset <= end.offset` — the range is ordered |
| INV2 | a child's range lies inside its parent's range |
| INV3 | both ends land on a token boundary (a token start or a token end) |
| INV4 | `offset` and `line`/`column` agree, recomputed from the source text |
| INV5 | diagnostics come out in non-decreasing offset order |

INV2 is the one that catches a parent computing its end from the last token it
consumed while a child was parsed past that point; it is the reason every parent
takes the later of "last consumed" and "child end".

## Cases

Each case is one recovery or span boundary. The runner asserts the exact number of
diagnostics, because the point of the recovery work is that **one fault produces one
message**; a cascade fails the case even though it is still "an error".

| case | diagnostics | what it watches |
| --- | --- | --- |
| `valid_baseline` | 0 | every statement kind, well formed |
| `empty_argument_item` | 1 | an empty argument slot is one error (was 5) |
| `empty_array_element` | 1 | an empty array element is one error |
| `empty_struct_field_value` | 1 | must not consume the closing brace (was 2) |
| `missing_semicolon_after_let` | 1 | statement ends at the last consumed token |
| `missing_semicolon_after_return` | 1 | same, on `return` |
| `missing_closing_brace` | 1 | unclosed block ends at the EndOfFile insertion point |
| `missing_closing_paren_call` | 1 | argument recovery stops at its own boundary |
| `missing_closing_paren_params` | 1 | parameter recovery stops at its own boundary |
| `missing_closing_bracket_index` | 1 | index recovery stops at `]` |
| `stray_closing_paren` | 2 | two independent faults, not a cascade |
| `stray_semicolons` | 2 | each stray `;` costs one error |
| `recovery_boundary_function` | 1 | a body that never starts still yields a `BlockStmt` |
| `else_if_chain` | 0 | synthetic `else if` block carries the nested `if` span |
| `parenthesized_expression` | 0 | span covers `(` .. `)`, node type unchanged |
| `invalid_character_silence` | 0 (+1 lexer) | the lexer owns that diagnostic |
| `diagnostic_cap` | 101 | 120 faults stop at 100 + `E_PARSE_TOO_MANY_ERRORS` |
| `empty_token_stream` | 0 | empty / single-token streams stay inside the vector |

Every probe run has a wall-clock ceiling (`-TimeoutMs`, 30 s by default). That is
what turns "the diagnostic cap forgot to stop" from a hang into a failure, and it is
also what catches an MSVC assertion dialog blocking a `-CheckedIterators` run.

## Adding a case

1. Put `<name>.miko` in `cases/`.
2. Add it to `$cases` in `run.ps1` with the exact diagnostic counts and a `Note`.
3. `pwsh -NoProfile -File tests/frontend/run.ps1 -Only <name> -Update`.
4. Read the generated `.expected` before committing it: it is the assertion.
