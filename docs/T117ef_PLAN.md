# T117e / T117f — the index and field spines in `emitExpr`

**Status**: plan for review. **Tree**: `miko-team-toolchain`, HEAD `adb35db`, clean except
`tools/fixedpoint-ledger.json` (pre-existing, not mine, left alone).
**Predecessor survey**: `docs/T117d_UNARY_RESULT.md` §2. **Family**: T117b (arith), T117d (unary).

---

## 1. What is actually there (measured in this tree, not quoted)

`inferUnaryResult` / `emitUnaryOp` / `applyUnary` exist from T117d. There is **no**
`inferIndexResult`, `emitIndexOp`, `applyIndex`, or any field equivalent — grep for all eight
names returns only the unary six. So index and field are untouched recursive code in all layers.

Line numbers drifted from the predecessor's table (T117b + T117d inserted code); these are current:

| shape | `main.cpp rewriteExpr` | `Sema::inferExpr` | `NativeCompiler::inferExprType` | `NativeCompiler::emitExpr` | `Interpreter::evalExpr` |
|---|---|---|---|---|---|
| index `a[i][i]…` | `main.cpp:788-792` (recurses `target` + `index`) | `Sema.cpp:739-753` (recurses `target` + `index`) | `NativeCompiler.cpp:2890-2896` (recurses `target`) | `emitIndex` `:1395-1421` (recurses `target` + `index`) | `Interpreter.cpp:904-919` (recurses `target` + `index`) |
| field `s.f.f…` | `main.cpp:794-797` (recurses `target`) | `Sema.cpp:755-775` (recurses `target`) | `NativeCompiler.cpp:2898-2909` (recurses `target`) | `emitFieldAccess` `:1361-1379` (recurses `target`) | `Interpreter.cpp:921-929` (recurses `target`) |

Both node kinds are `final` with a single `target()` (`Ast.h:189`, `:201`), so both are the
same "one child spine" shape as the unary fix.

### 1.1 Baseline ceilings — measured, this tree, `build-vs-llvm/Release/miko.exe`

Probe: `tools/t117ef-probe.ps1` (new). Generates each shape, walks N upward, bisects the last
good N against the first bad one. Crash = exit `-1073741571` (`STATUS_STACK_OVERFLOW`).

| shape | `--debug-types` | `--compile` | `--run` |
|---|---|---|---|
| `index` `a[i][i]…` | **83** / 84 | **83** / 84 | **83** / 84 |
| `index_var` `a[v][v]…` | **83** / 84 | **83** / 84 | **83** / 84 |
| `field` `s.f.f…v` | **83** / 84 | **82** / 83 | **83** / 84 |
| `mixed` `c.a[0][0]…` | **81** / 82 | **81** / 82 | **81** / 82 |

Depth-5 value control: all four shapes print `7` in `--run`. (`index_var` is a separate row
because with a literal index the index operand is a constant leaf — same spine, but it keeps the
"each level evaluates a second child" path honest.)

**mixed is the tightest and the most diagnostic**: 81, below the 83 of both pure spines. One
`FieldAccessExpr` at the bottom, N `IndexExpr` levels on top, so a single spine crosses node
kinds. A fix that flattens only `IndexExpr` still recurses one level deep per *field*, and vice
versa; mixed is what shows a half-fix. It also means a fix that is correct for both kinds must
make mixed ≥ the pure spines, not merely "not crash".

The `mixed` generator had two bugs in its first form (re-declared `r$i`; final chain type
mismatch) and a third in the `[[[i32; 1]; 1]; 1]` literal, which the parser rejects ("expected
';' after array element type"). The current generator builds `T_k = [T_{k-1}; 1]` one level at a
time and is verified at N=1..5 printing 7. Recorded because a broken generator reports a
ceiling of 0 and that reads like a finding.

## 2. Which layers change, and which I measured as not-first

The order is the unary order, and the reason is the same: each layer is reached first in a
different mode, so "fix the first three" has to be checked against the fourth and fifth rather
than assumed.

| layer | change? | why |
|---|---|---|
| `Sema::inferExpr` index/field | **yes** — spine + `inferIndexResult` / `inferFieldResult` | the only layer `--debug-types` runs. 83 is sema's own frame cost. |
| `emitIndex` / `emitFieldAccess` | **yes** — spine + `emitIndexOp` / `emitFieldOp` | `--compile` and `--run` reach it. Note each level **evaluates the index operand**, so the fold must interleave (see §3). |
| `Interpreter::evalExpr` index/field | **yes** — spine + `applyIndex` / `applyField` | `--run` without linking. Same interleave. |
| `main.cpp rewriteExpr` (`:788`, `:794`) | **measure first** | `--debug-ast` at ×500 exits 0 today (T117d measured this for unary; I will re-measure for index/field). If `--debug-ast` survives at 1200, this is not the first bottom and I will say so with the number rather than change it. |
| `NativeCompiler::inferExprType` index/field | **measure first** | same: T117d found this one *was* reachable for unary (`let v = - - x` asks the type before emitting). For index/field the question is whether any statement path calls `inferExprType` on an index/field chain before `emitExpr`. If it does, it must be folded too or it becomes the new ceiling. |

The plan is: fold the three known layers, then measure. Whatever mode still crashes names the
next layer, and I fold exactly that one. I will report which layers I changed and which I
measured as not-first, with numbers, per your rule.

## 3. Fold design

One helper per layer, containing the whole decision for that node, so the iterative and
recursive paths cannot drift — the T117d discipline:

- `Sema::inferIndexResult(const IndexExpr&, Type target, Type indexType)` — integer check,
  array/vec check, `elementType()`.
- `Sema::inferFieldResult(const FieldAccessExpr&, Type target)` — struct check, struct lookup,
  field-index lookup, `Type::fromName`.
- `NativeCompiler::emitIndexOp(const IndexExpr&, ValueInfo target)` — vec branch, array branch,
  bounds check, aggregate-vs-load.
- `NativeCompiler::emitFieldOp(const FieldAccessExpr&, ValueInfo target)` — struct/address
  check, GEP, aggregate-vs-load.
- `Interpreter::applyIndex(const IndexExpr&, const Value& target, const Value& indexValue)`.
- `Interpreter::applyField(const FieldAccessExpr&, const Value& target)`.

**The fold is not the same as unary, and this is the part worth reviewing.** Unary has one
child: collect the spine, evaluate the innermost once, apply each level. Index and field have a
spine plus a **per-level second operand** (the index expression; the field name). Order matters:
the recursive code evaluates `target` first and then `index`, at each level, innermost level
first. So the fold is:

```
collect spine (target chain) into a heap vector
accumulator = eval(innermost non-spine target)
for level from innermost outward:
    side       = eval(level's own operand)     // the index expression, once, in place
    accumulator = Op(level, accumulator, side)
```

That reproduces the recursive evaluation order exactly, including side effects in the index
expression and the left-to-right order of the bounds checks. It is *not* "evaluate all indices
first, then fold" — that would reorder side effects, and no test would catch it because the
probe's indices are constants. I will add a negative control with a side-effecting index
(`a[f()][f()]` where `f` prints) to prove the order is preserved.

For mixed spines the walk continues while the cursor is *either* an `IndexExpr` or a
`FieldAccessExpr` (they share one target chain), recording a tag per level so each level applies
its own helper. That is what makes mixed ≥ the pure spines instead of leaving a field frame per
level.

## 4. Criteria

| # | Criterion | How |
|---|---|---|
| 1 | index, index_var, field, mixed at **500** and **1200** pass in `--debug-types`, `--compile`, `--run` | probe, after |
| 2 | depth-5 value is `7` for all four shapes | probe value control |
| 3 | mixed chain works (the `c.a[0][0]…` shape) | probe + matrix |
| 4 | emitted IR **byte-identical** for programs that are not deep | `--emit-ir` SHA-256, old vs new, on: the depth-5 shapes, `compiler/main_ll.miko`, `compiler/codegen_ll.miko`, `tests/diff/12_structs.miko` |
| 5 | index/field evaluation order preserved | side-effecting-index negative control (`f()` prints), old vs new output |
| 6 | matrix extended with the two new shapes; old compiler still fails them | `tools/t117-shape-matrix.ps1` with a negative control run against a pre-change binary |
| 7 | `difftest` 3× | baseline 200/2/0 over 202 cases; 43/47 exempt |
| 8 | `bootstrap` converges | expect `549f552a5649cb9b` |
| 9 | T111 | 0 undefined |
| 10 | `clang -c` | on the new deep IR |

**Speed**: I will run interleaved A/B (warm-up, then alternating A/B/A/B…) on a non-deep program
and report the numbers. If the spread exceeds the difference I will say "unmeasured / in noise"
rather than claim a win.

## 5. Environment

Full cmake reconfigure of `build-vs-llvm` before any measurement (T113) — done:
`cmake -S . -B build-vs-llvm -G "Visual Studio 18 2026" -A x64 -DMIKO_ENABLE_LLVM=ON`,
stamp now reads `adb35dbcfc31-dirty` (previously a stale `-D` value), build exit 0.

## 6. Commit scope

`src/sema/Sema.cpp`, `src/codegen/NativeCompiler.cpp`, `src/runtime/Interpreter.cpp`,
`src/main.cpp` (only if measured first-bottom), `tools/t117-shape-matrix.ps1`,
`tools/t117ef-probe.ps1`, `docs/T117ef_PLAN.md`, `docs/T117ef_RESULT.md`.
`tools/fixedpoint-ledger.json` is left as found.
