# T115 — `f().field` is rejected by cpp-llvm under `--compile`, accepted by `--run`

**Found by**: T113 (the lone-`\r` case). **Owner**: frontend (cpp backend). **Status**: not mine, reported.
**Baseline**: `79f0d9b`. Reproduced on both backends, and against a struct that predates my work.

---

## 1. The defect

A field access on a **call result** is rejected at compile time by the cpp backend, while the same expression is accepted and evaluated correctly by the interpreter.

```miko
fn main() {
    print(to_string_i64(mk(7, 8).x));     // field on a call result
}
```

```
$ miko --run            prog.miko   ->  7                          exit 0
$ miko --compile --emit-ir -o x.ll prog.miko
  error: cannot access field on non-struct value                   exit 1
```

`--run` (interp) succeeds and prints the right value. `--compile` refuses with a diagnostic that names neither the field nor the call.

## 2. The workaround is a `let`, and it changes nothing else

```miko
let v = mk(7, 8);
print(to_string_i64(v.x));                                          // both engines: 7
```

So the defect is in field access **specifically when its operand is a call expression**, not in struct returns, not in field access generally.

## 3. Scope — it is general, not specific to `line_at`

Three reproductions, each with a different struct, none of them mine:

| Case | `--run` | `--compile` |
|---|---|---|
| `collections.map_lookup(m, "k").value` — a stdlib struct that shipped before T108 | ok | **error** |
| locally-declared `struct P { x: i64, y: i64 }`, `mk(7,8).x` | `7` | **error** |
| `string.line_at("a", 0).text` (T108) | ok | **error** |

The second row is the one that matters for attribution: **`collections.Lookup` has existed since before this session, and `map_lookup(...).value` cannot be compiled on cpp today.** Nothing I added caused this; the T113 case is simply the first test in `tests/diff` to use the shape.

I checked every existing `tests/diff` case for the pattern (`).field` in an expression position over `.value`/`.found`/`.text`/`.keys`): **`360_h7_lone_cr_is_content` was the only match.** So it was never covered, which is why it was never seen — and why a one-line grep for the shape found exactly one file, mine.

## 4. What it means for the self backend

The self backend **compiles it** but emits **invalid IR**:

```
error: '%t350' defined with type '%struct.LineView = type { ptr, i64, i1 }' but expected 'i32'
```

That is a different mechanism from cpp's refusal (self writes bad IR; cpp refuses to write any) and it fails at the `clang -c` stage rather than at the front end. Both are defects in the same shape of expression.

## 5. Why this is worth a task rather than a footnote

1. **It is silent-by-omission**: `--run` works, so a developer testing with the interpreter sees nothing wrong. The first evidence is a compile failure in the release path.
2. **The diagnostic points at nothing useful.** "cannot access field on non-struct value" does not say *which* value, and the natural reading — "my struct is not a struct" — is wrong. The actual condition is "my operand is a call".
3. **The workaround is invisible.** `let v = f(); v.field` is what everyone writes anyway, which is exactly why the broken form survived: the natural style avoids it.
4. **`Lookup` is the stdlib's documented way to tell absent from empty** (`STDLIB_API.md` says "read `found`, not `value`"), and the one-expression form of that is `map_lookup(m,k).found` — which does not compile.

## 6. What I did

- **Reported, not fixed**: `src/codegen/NativeCompiler.cpp` and `compiler/codegen_ll.miko` are frontend/runtime scope.
- **Worked around it in `360`** by binding through `let`, so the case tests the lone-`\r` rule rather than this defect, with a comment naming T115 so nobody reads the `let` as stylistic.
- **Did not add a case for it.** A `.reject` case asserting "cpp must reject `f().field`" would enshrine the defect as intended behaviour, which is the failure mode `known-defects.psd1` exists to avoid.

## 7. Suggested criterion

Not mine to specify, but the two anchors are:

- **Good case's best value**: `--compile` accepts `f().field` and the emitted IR reads the field at the right offset, matching `--run` on the same expression.
- **Bad case's worst value**: the diagnostic, if the shape stays unsupported, names the call and the field — `cannot access field 'x' on the result of call to 'mk'` — rather than "non-struct value".

Either direction is acceptable; **the current state is the third option, where the interpreter and the compiler disagree about whether the program is valid**, and that is the thing T55/T78 established this project treats as a defect regardless of which side is "right".
