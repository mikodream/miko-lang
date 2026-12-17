# T117e / T117f — the index and field spines, measured

**Tree**: `miko-team-toolchain`, base `adb35db`. **Plan**: `docs/T117ef_PLAN.md`.
**Compiler**: `build-vs-llvm/Release/miko.exe`, rebuilt from this tree after a **full cmake
reconfigure** (T113); the BUILDINFO stamp now reads `adb35dbcfc31-dirty` instead of a stale
configure-time `-D` value.
**Baseline binary for every negative control**: a separate worktree of `adb35db` built with the
same configure and compiler — not a remembered number.

---

## 1. Ceilings, before and after

`tools/t117ef-probe.ps1` (new): generates each shape, walks N up, bisects last-good against
first-bad. Crash = `-1073741571` (`STATUS_STACK_OVERFLOW`).

| shape | mode | before | after |
|---|---|---|---|
| `index` `a[i][i]…` | `--debug-types` | 83 / 84 | **1200 (capped)** |
| | `--compile` | 83 / 84 | **1200 (capped)** |
| | `--run` | 83 / 84 | **1200 (capped)** |
| `index_var` `a[v][v]…` | all three | 83 / 84 | **1200 (capped)** |
| `field` `s.f.f…v` | `--debug-types` | 83 / 84 | **1200 (capped)** |
| | `--compile` | 82 / 83 | **1200 (capped)** |
| | `--run` | 83 / 84 | **1200 (capped)** |
| `mixed` `c.a[0][0]…` | all three | 81 / 82 | **252 / 253 — parser** |

Depth-5 value control (`--run`, want `7`): all four shapes pass, before and after.

**Mixed is capped by the parser, not by the access spine.** A mixed chain needs a nested array
type for `a`, and nested literals/types are parsed recursively. Two different numbers are in play
and they must not be conflated:

| shape | ceiling | which stage |
|---|---|---|
| bare nested literal `let x = [[[…]]]` | 254 / 255 | parser (`--debug-ast` dies too) |
| mixed (`struct` field + `let` + `c.a[0]…`) | **252 / 253** | parser (`--debug-ast` dies too) |

The 2-level difference is the type declaration `a: [[[…]]]` that mixed needs and a bare literal
does not. Registered as **T121** (`Parser.cpp:1245 parseTypeName`); not fixed here.

## 2. Which layers changed — completed by measurement

The plan listed three layers to fix and two to "measure first". Measurement changed the list.

| layer | outcome |
|---|---|
| `Sema::inferExpr` index/field | **folded** — one walk crossing both kinds, `inferIndexResult` / `inferFieldResult` |
| `emitIndex` / `emitFieldAccess` | **folded** — `emitAccessChain` + `emitIndexOp` / `emitFieldOp` |
| `Interpreter::evalExpr` index/field | **folded** — `applyIndex` / `applyField` |
| `NativeCompiler::inferExprType` index/field | **folded** — it is reachable: `let v = a[i][i]…;` asks for the type before emitting |
| `main.cpp rewriteExpr` (`:788`, `:794`) | **not changed — measured not-first.** `--debug-ast` exits 0 at 500 and at 1200 for both shapes, while `--debug-types` crashes at 84. The stage boundary is `loadProgramWithImports` → `analyze` → codegen, and `rewriteExpr` runs in the first; it is upstream of the crash and never the bottom. |
| `Sema::resolveType`, `Type::fromName`, `Type::name()`, `canImplicitlyConvert` | **folded** — each recursed once per type level |
| `Type` copy constructor, destructor, `operator==` | **folded** — `Type` is passed by value throughout; copying a deep chain cost one frame per level, and `operator==` copied *both* operands |
| nested array literal (sema + codegen) | **folded** — `[[[7]]]` is one `ArrayExpr` node per level |

### 2.1 The isolation experiment, in order

Each row is a measurement that killed the previous hypothesis. This is why the layer list could
not have been produced by grep.

| hypothesis | experiment | result |
|---|---|---|
| access spine crosses node kinds | pure spines fixed, mixed still 84 | not the bottom |
| `Type::fromName` | `--debug-ast` at 120 deep type | exit 0 — not the bottom |
| `resolveType` / `name()` / `canImplicitlyConvert` | fixed one at a time, retested | still crashed at 85 |
| **`Type` copy** | `struct Cell { a: <N-deep>; }` alone vs same + `let c: Cell = …` | alone **500 passes**; with `let` **85 crashes** |
| **nested literal** | `let x = [[[7]]]…` with no struct and no access | **crashes** — the real bottom |

## 3. The fold is not the unary fold

Unary has one child. Index has a spine plus a **per-level index operand**, and the recursive
code evaluated `target` first and `index` second at each level, innermost level first. The fold
therefore evaluates each index *in place* while walking back out — not "collect all indices,
then fold", which produces the same value and a different program.

One walk handles both node kinds because a chain crosses them (`c.a[0][0]…` is an `IndexExpr`
whose target is a `FieldAccessExpr`). Flattening one kind leaves the other at one frame per
level, which is exactly why mixed broke 2 levels earlier than the pure spines before the fix.

### 3.1 Evaluation-order criterion and its negative control

| cell | output | verdict |
|---|---|---|
| `a[f(0)][f(1)][f(2)]` | `0 1 2 7` | PASS — target then index, innermost first |
| deliberately reordered source | `2 1 0 7` | PASS as a control — the two are distinguishable |

The second cell is what makes the first non-vacuous: if both programs printed the same
sequence, the order criterion could not fail and would be decoration.

## 4. IR is byte-identical for programs that are not deep

`--emit-ir` output compared against the `adb35db` binary, SHA-256:

| program | identical |
|---|---|
| depth-3 index literal | yes |
| depth-2 field chain | yes |
| mixed (`Cell { a: [[7]] }`, `c.a[0][0]`) | yes |
| `compiler/main_ll.miko` | yes |
| `compiler/codegen_ll.miko` | yes |
| `tests/diff/12_structs.miko` | yes |

## 5. Matrix

`tools/t117-shape-matrix.ps1` extended with `index`, `field`, `mixed` (three new shapes, six
cells) plus an access criteria block.

| run | result |
|---|---|
| new compiler | **22/22 shape cells**, **39/39 long/unary/access criteria**, exit 0 |
| old compiler (`adb35db`, negative control) | **16/22**, exit 1 |

The old binary fails exactly the cells this task is about:

```
index        --compile  CRASH -1073741571     mixed        --compile  CRASH -1073741571
index        --run      CRASH -1073741571     mixed        --run      CRASH -1073741571
field        --compile  CRASH -1073741571     index_1200/compile  CRASH
field        --run      CRASH -1073741571     index_1200/run      CRASH
mixed_ceiling FAIL got=81 want=>=252         field_1200/compile  CRASH
                                             field_1200/run      CRASH
```

T117b's 14 cells and T117d's 2 cells pass on both binaries, which is what a negative
control should look like: the old compiler fails only the new criteria.

### 5.1 Two instrument defects found while building the gate

Both were in the matrix, not the compiler, and both would have made a correct reading look
red — worth recording because a gate that lies in the "red" direction gets switched off.

1. `Add-Extra` scores a cell by `Output == Want`. For a threshold assertion ("the ceiling is
   at least N") `Want` is prose, so the comparison can never hold and a correct `ok=True`
   reading was still recorded FAIL. Added `Add-Check`, which records a predicate's verdict.
2. The order control's `Want` was the prose "differs from access_order", which could never
   match. It now asserts the reordered source's exact sequence (`2 1 0 7`) — a "merely
   different" check would also be satisfied by garbage.

The final `OK:` line hardcoded "16 shape cells"; it now reports the real counts (22 / 39), so
the gate's own output cannot understate what it checked.

## 6. The mixed criterion

`mixed_ceiling` asserts `mixed >= 252` (its measured ceiling) **and** `>= 81` (the measured
pre-fix value). It passes.

**252 is mixed's parser ceiling, not a limit of the access spine.** Mixed needs a nested array
type (`a: [[[…]]]`) *and* an access chain, so it enters `parseTypeName` through two more doors
than a bare literal. The bare nested literal's parser ceiling is **254**; the two numbers are
different quantities and equating them reads the 2-level gap as a regression. The gap is
registered as **T121** (parser array-type recursion), outside this task.

The measured facts behind the number: `250 = 0`, `252 = 0`, `253 = crash`, `254 = crash`, and
`--debug-ast` dies at the same depths, so the bottom is upstream of sema.

## 7. Gates

| gate | reading |
|---|---|
| `difftest` ×3 | **199/2/1**, **198/2/2**, **198/2/2** — see §7.1 |
| `bootstrap -Generations 3 -NoLedger` | exit 0, **converged**: gen1 == gen2 == gen3 == **`549f552a5649cb9b`**, 5,611,577 B/generation, 131/131 cases each generation |
| T111 | `dist/miko.exe --self` exit 0, IR 5,611,577 B; **module-local undefined = 0** (52 undefined symbols: 47 `miko_*` runtime externs, 5 libc — `round`, `sqrt`, `ceil`, `floor`, `exit`) |
| `clang -c` | `idx1200.ll` (18,217,430 B) → 115,142 B object; `fld1200.ll` → 49,154 B; `mix252.ll` → 22,484 B; all exit 0 |
| IR byte-identical (not deep) | 6/6 programs, including `main_ll.miko` and `codegen_ll.miko` |

Bootstrap reaching the queue's registered fixed point `549f552a5649cb9b` is the strongest
single statement that the fold did not change the language: the compiler compiles itself to
the same bytes.

### 7.1 difftest: the two failures are not from this change

The three runs read 199/2/1, 198/2/2, 198/2/2 over 202 cases. The failures are
`43_vec_string_across_gc` and `47_stringmap_across_gc`, both on the `cpp` backend, and both
are GC-dependent (garbage values, or `out of memory allocating string of
15842497851538791410 bytes`).

**These two programs emit byte-identical IR under the old and the new binary** — SHA-256
`DFC0DAAE0B71C951` (21,343 B) and `BC741AFFEA5389E8` (76,910 B) respectively, both equal
before and after. A change that produces the same machine code cannot be the cause of a
difference in how that machine code runs. Independently, both cases pass 3/3 under `--run` on
both binaries, so the failure is in the linked `cpp` path and is intermittent — consistent
with the queue's note that the baseline itself is a sample.

Note the run-to-run drift: 1 fail, then 2, then 2, with the same binary. That is the
"one failure, then no repro" shape the queue calls out as a record rather than a lucky pass.

## 8. Commits

Three commits, in this order:

1. `fix(sema/codegen/runtime): T117e/T117f - the index and field spines folded` — the six
   access helpers, the three-layer walk crossing both node kinds.
2. `fix(sema): the six type-layer bottoms the index/field fold exposed` — `Type` copy
   constructor, destructor and `operator==`; `fromName`, `name()`, `resolveType`,
   `canImplicitlyConvert`; the nested array literal in sema and codegen. Each with the
   isolation experiment that found it in the message body.
3. `tools+docs: T117ef - the ceiling probe, the extended matrix, the result` — the probe,
   the matrix changes, this document, the plan.

`tools/fixedpoint-ledger.json` is left as found — its uncommitted change is the Lead's.
