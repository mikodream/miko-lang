# F1 lexer regression material

Minimum material for the six lexer diagnostics and the F0 span convention. It
exists so the boundaries below cannot move without a visible diff.

```powershell
pwsh -NoProfile -File tests/lexer/run.ps1                        # auto-detects a miko binary
pwsh -NoProfile -File tests/lexer/run.ps1 -MikoExe build-f1/miko.exe
pwsh -NoProfile -File tests/lexer/run.ps1 -Update                # rewrite the .expected files
pwsh -NoProfile -File tests/lexer/run.ps1 -Only invalid_number_radix
```

`probe.cpp` is compiled directly by the runner together with `Lexer.cpp`,
`Token.cpp` and `Diagnostic.cpp`, so this material adds no CMake target. It prints
one line per token (`TOKEN kind startLine:startCol endLine:endCol startOffset..endOffset `lexeme``)
and one per diagnostic (`DIAG code severity start end message`). For every token it
also asserts three invariants and prints `MISMATCH ...` when one breaks:

- `span.start` equals the legacy `Token::location` accessor,
- `span.end.offset - span.start.offset` equals the lexeme length in bytes,
- the span is never reversed, i.e. offsets are half-open `[start, end)`.

## Trigger boundaries

| case | code | boundary |
| --- | --- | --- |
| `invalid_character` | `E_LEX_INVALID_CHARACTER` | a byte that is neither alphanumeric nor a known operator |
| `unterminated_string` | `E_LEX_UNTERMINATED_STRING` | `"` with no closing quote before end of file |
| `unterminated_char` | `E_LEX_UNTERMINATED_CHAR` | `'a` with no closing quote on the line |
| `unterminated_char_shapes` | `E_LEX_UNTERMINATED_CHAR` | `''` (no character) and `'ab'` (two characters) |
| `unterminated_comment` | `E_LEX_UNTERMINATED_COMMENT` | `/*` with no `*/` before end of file |
| `invalid_escape_string` | `E_LEX_INVALID_ESCAPE` | `\q`, and `\x` without two hex digits, in a string |
| `invalid_escape_char` | `E_LEX_INVALID_ESCAPE` | the same escapes in a character literal |
| `invalid_number_radix` | `E_LEX_INVALID_NUMBER` | `0b102`, `0x` with no digits, `0o18`, `0x_FF` |
| `invalid_number_separator` | `E_LEX_INVALID_NUMBER` | `1_`, `1__0`, `1e`, `1e+` |
| `valid_edge_cases` | none | every literal form that must keep lexing, asserted to produce zero diagnostics |

The runner also builds three fixtures it does not commit, because the repository's
line-ending gate forbids CRLF in tracked `.miko` files:

- CRLF source: identical token kinds and line/column values, only byte offsets shift.
- non-ASCII byte outside a comment: `E_LEX_INVALID_CHARACTER`; inside a `//` comment it stays skipped.
- embedded NUL: one `Invalid` token with a one-byte span, `E_LEX_INVALID_CHARACTER`, scanning continues to `EndOfFile`.

It ends with the F0 baseline from `docs/DIAGNOSTICS.md`: `examples/hello.miko
--debug-tokens` is 24 lines with an unchanged first line, and `--run` prints `30`
with empty stderr.

## Behaviour that changed, and why

Everything here applies only to input that was already an error. Valid programs
keep their exact token stream: all 101 tracked `.miko` files produce byte-identical
`--debug-tokens` output, and every `examples/` and `tests/diff/` program produces an
identical `--run` result, before and after F1.

| input | before F1 | after F1 | why |
| --- | --- | --- | --- |
| `0x`, `0b102`, `0o18`, `0x_FF` | one `IntegerLiteral`, accepted by the lexer | one `Invalid` token, `E_LEX_INVALID_NUMBER` | a radix literal whose digit run is malformed must not reach the parser looking plausible |
| `0xFFzz`, `0x1G` | `0xFF` then identifier `zz` | one `Invalid` token | a radix literal claims its whole alphanumeric run so the trailing letter cannot become a stray identifier |
| `1_`, `1__0` | `IntegerLiteral` | `Invalid`, `E_LEX_INVALID_NUMBER` | separators are only legal between digits |
| `1e`, `1e+` | `IntegerLiteral` `1` then identifier `e` / `Plus` | one `Invalid` token, `E_LEX_INVALID_NUMBER` | the exponent marker was written, so it must be complete |
| `"\q"`, `'\q'`, `"\xG1"` | `StringLiteral` / `CharLiteral`, decoded later and thrown as a runtime error | `Invalid` token, `E_LEX_INVALID_ESCAPE` | `StringLiterals.h` rejects these; failing at the lexer keeps a corrupted literal from reaching a back end |
| `/*` unclosed | silently skipped, clean `EndOfFile` | same tokens, plus `E_LEX_UNTERMINATED_COMMENT` | the token stream is unchanged, so `--debug-tokens` output and exit status stay the same |
| `123abc` | `IntegerLiteral` `123` then identifier `abc` | unchanged | a decimal literal cannot be confused by a trailing letter, so its old boundaries are kept |

Two further properties are deliberate, not accidental:

- Diagnostics are collected and not rendered. `src/main.cpp` is outside the F1
  write scope and still reports the first `Invalid` token, so stderr stays empty
  and the exit status is unchanged. That is why `unterminated_comment` exits 0
  while carrying a diagnostic.
- `Lexer::diagnostics()` returns `std::vector<Diagnostic>` rather than the F0
  `DiagnosticBag`: `src/diagnostic/Diagnostic.cpp` is not part of the `miko`
  target, so calling `DiagnosticBag::error` fails to link. F0 froze the types and
  the codes, and both are used as-is.
