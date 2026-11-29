# T32 — the C bootstrap path and the serialised tree format are out of sync

Status: proposal, no code written. Owner: frontend (producer and `codegen_c.miko`);
toolchain seat collaborates on the consumer (`cmake/BootstrapC.cmake`) and on prevention.
Priority: release blocker.
Found: freeze window 2026-11-30, STEP 3.3 of the full `ctest -LE perf` run.

## What is broken, measured

`cmake/BootstrapC.cmake:36` generates C by running the self-hosted C-backend driver:

```
miko compiler/main.miko --run -- <source> <output-prefix>
```

`compiler/main.miko:23` feeds `codegen_c.generate_c(tree)` the **raw parse tree**, and
`compiler/codegen_c.miko` writes it into C source text without removing the position markers the
parser appends. The result, from `build-vs-llvm/bootstrap/bootstrap_functions.c`:

```c
137  const char* generate_ir(const char* tree);
139  static long long add @1(i32 @1 a, i32 @1 b) {
140      return a @2 + @2 b @2;
143  static void main @5() {
144      unknown result @6 = add ( 10 , 20 ) @6;
145      printf("%lld\n", (long long)(result ) ));
```

clang: `error: expected ';' after top level declarator` (×2), `error: variable has incomplete type
'void'`. 25 of 26 tests in the ctest run fail from this one cause; `miko_buildinfo_agrees` was the
only one fixed by rebuilding the host.

The comment at `compiler/parser.miko:236-237` states the intended contract:

```
// @line is appended so a later pass can report where a node came from without
// re-deriving it. Readers strip it, so the tree a backend walks is unchanged.
```

**The contract is written and one backend obeys it.** `compiler/ast.miko:25` says "Every reader of
the tree goes through strip_pos". `codegen_ll.miko` calls `ast.strip_pos` in more than ten places.
`codegen_c.miko` is 1466 lines, **mentions `strip_pos` zero times, and does not import `ast` at
all.** This is the "contract written at one end only" family, inside the compiler this time.

## Q1 — What is `@N`, who writes it, who reads it

- **Written** by `parser.miko`, two sites: `expr_line` (line 241) and `pos_suffix` (line 327), both
  appending `" @" + number_text(line)` when `line > 0`.
- **Purpose**, per the source comment: so a later pass can report *where a node came from* without
  re-deriving it. It is a source-position marker for diagnostics.
- **Readers**, enumerated by grep over `compiler/*.miko`:

| Reader | Calls `ast.strip_pos` | Verdict |
|---|---|---|
| `codegen_ll.miko` | yes, 10+ sites | obeys the contract |
| `main_ll.miko` | yes, 3 sites | obeys |
| `codegen_c.miko` | **0** | violates |
| `sema.miko` | (no strip; it consumes the tree structurally) | unaffected in practice |

So the marker has **more than one reader, and the one that failed is a single backend.** Removing it
at the producer would be the wrong direction: it would delete the position information that
`miko doctor`-style diagnostics and `main_ll.miko:1075/2328` depend on (`verdict + " @" + digits_of(...)`).

## Q2 — How many kinds of miko-side concept leak into C text

Enumerated over **all 16** generated `.c` files in `build-vs-llvm/bootstrap`, with block comments,
line comments, string literals and character literals removed first so the counts are tokens in code
position rather than prose:

| Leak | Occurrences | Example from the artifacts |
|---|---|---|
| `@N` position marker | **2606** | `return a @2 + @2 b @2;` |
| `string` as a type name | 161 | C has no `string` |
| `unknown` as a type name | 112 | `unknown result @6 = ...` |
| `i64` as a type name | 46 | C has no `i64` |
| bare `@` with no number | 23 | `t(argv[(0 ) @), 1]);` — **cause not yet identified** |
| `bool` as a type name | 5 | needs `stdbool.h`, not included |
| `i32` as a type name | 2 | `add @1(i32 @1 a, ...)` |

Two findings beyond the original three:

- **`string` and `i64` leak far more often than `i32`** (161 and 46 against 2). The first sample I
  saw was unrepresentative; the dominant type leak is `string`.
- **23 occurrences of a bare `@` are a separate defect.** They are not `@` + digits; in
  `(0 ) @)` the number is absent. This is recorded as measured-but-unexplained rather than guessed
  at. It is the one item here that needs its own investigation.

## Q3 — Which side should change

### (b) Make the C consumer obey the documented contract — recommended

`codegen_c.miko` should `import "ast.miko"` and route every tree line it reads through
`ast.strip_pos`, exactly as `codegen_ll.miko` does. Type names must additionally be mapped to C:
`i64`/`i32` → `long long`, `string` → `const char*`, `bool` → `bool` with `#include <stdbool.h>`.

- Cost: mechanical, one helper applied at each read site; the LLVM backend is the working
  reference and shows the shape.
- Three-engine impact: C backend only. Interpreter and LLVM IR columns are untouched, because
  neither goes through `codegen_c.miko`.
- Risk: low, and the `_c_*` lane is the detector that already exists.

### (a) Stop the parser writing `@N` — rejected

- It would remove position information that `main_ll.miko:1075/2328` and the located diagnostics
  work (commit `04d8c97`, 2026-11-27 11:50) were built to use.
- The producer is correct by its own stated contract: readers strip. Changing the producer to work
  around one non-conforming reader makes the contract inconsistent with three conforming readers.
- Cost is not smaller: it touches the shared tree format that both backends walk.

## Q4 — Why two days passed, and the mechanism that prevents a repeat

The breakage dates to `04d8c97` (2026-11-27 11:50, "front end: type checking and located
diagnostics"). `compiler/parser.miko` began appending `@N`; `codegen_c.miko` was never updated.

Nobody noticed because **the whole suite had not been run end to end in that time**. Individual
tests were run — the two self-hosting tests (890 s and 696 s) have been run many times — but the
lane that contains the C backend was never executed as a lane. **A registered test that is never
run is a test whose status is unknown, and a lane that is never run as a lane hides which of its
members are unknown.**

### The sentinel: run the C lane, not the whole suite

Measured from the same run, per-test times:

| Lane | Tests | Wall time |
|---|---|---|
| C bootstrap (`*_c_e2e`, `*_c_syntax`, `*_codegen_c_run`, `compiler_main_c`) | 18 | **75.8 s** |
| full suite, `-LE perf` | 104 | 2183.55 s |

**28.8× cheaper.** The three most expensive tests alone (890.1 + 696.1 + 75.5 = 1661.7 s, 76% of the
run) are LLVM self-hosting and contribute nothing to detecting this class of defect.

Proposal:

1. Label the C-lane tests `bootstrap-c` in `CMakeLists.txt` (label assignment only, no behaviour
   change).
2. Add a floor check to the existing registered-test counter: the `bootstrap-c` label must contain
   at least 18 tests, so a test silently losing its label is caught the same way a test silently
   disappearing is.
3. Make the label runnable as a pre-commit sentinel: `ctest -L bootstrap-c` finishes in about a
   minute and is the cheapest instrument that would have caught this on day one.

This is deliberately a **lane-level** check rather than a rule. A rule saying "run the suite" is
what already existed and is what failed.

## What this proposal does not claim

- It does not claim the 23 bare-`@` occurrences share the `@N` cause. They are counted, not explained.
- It does not claim the C backend is otherwise correct. Once it compiles, the `_c_e2e` tests will
  compare program output, which has never run for any of these cases.
- It does not claim the block-comment/string-literal stripping in my enumerator is complete for
  every C construct; the counts are a floor, not an exact census.
- `miko_difftest` remains red in ctest after the host rebuild and is **not** covered here (T33).

---

# Addendum — Lead's independent re-measurement, and what it changes

Three corrections to the first version of this document, all of them making the defect larger.

## A1. `@N` is in the AST, not in the output layer

`bootstrap_functions.ast` contains the markers as ordinary content:

```
Function add @1
Param a: i32 @1
Binary + @2
ExprOp + @2
```

So the marker is part of the **serialised tree format**, not something added while printing C. This
settles the fix direction: it must be either "change the format" or "make the consumer skip it".
It cannot be "strip it from the output afterwards".

## A2. Scale: 3062 occurrences across 16 files

| File | `@N` count |
|---|---|
| `stage1_codegen_c.c` | 980 |
| `stage1_parser.c` | 385 |
| `stage1_lexer.c` | 230 |
| `stage1_sema.c` | 153 |
| `stage1_type.c` | 119 |
| `bootstrap_compiler_main.c`, `stage1_main.c` | 28 each |
| `bootstrap_enum_stage1.c` | 15 |
| `bootstrap_structs.c` | 6 |
| remaining small fixtures | 3–5 each |

My first report described four lines of one file. This is the actual size.

## A3. Output-level deletion is the wrong direction — the brackets are already displaced

```
array_assign.c:140  long long nums @2[] = {  10 , 20 , 30 , 40 ] @ };   ← opened with {, closed with ]
args.c:142          miko_str_concat(argv[(0 ) @), 1]);                  ← @) where ] belongs
array_assign.c:143  printf("%lld\n", (long long)(nums [ 0 ] ) ));       ← one ) too many
```

**The C generator's token loop treats `@N` as an operand and swallows the token that follows it.**
Removing the markers afterwards leaves the operands consumed and the brackets wrong. Any fix that
operates on the emitted text is therefore cosmetic and cannot make the file compile.

This is the single most important line in this document: a `sed`-shaped fix looks like it addresses
3062 occurrences and addresses none of the structural damage.

## A4. There is one gate-blocking defect, not two

An earlier version of this document claimed two independent defects: (i) markers leaking, and (ii) miko
type names not being mapped to C types. **The second one does not exist.** The frontend ran the
controlled experiment — changing only what `pos_suffix` returns and what `expr_line` appends, nothing
else:

```
with @N:     static long long add @1(i32 @1 a, i32 @1 b)
without @N:  static long long add(long long a, long long b)

with @N:     unknown result @6 = add ( 10 , 20 ) @6;
without @N:  long long result = add(10, 20);
```

`codegen_c.miko:300-313` maps `i32` correctly (`return "long long"`); `:313` is `return ty`, which
passes an unmatched name through unchanged — that is where the literal `i32 @1` in the output comes
from. `:109`'s `return "unknown"` belongs to `infer_c_expr_type` and fires only when the expression
text is empty, unrelated to markers. The `unknown` seen in the artifacts is that inference failing
*under the influence of* the markers.

So the correct statement is:

> **One gate-blocking defect: (i) `@N` leaks and is consumed as an operand, and it also breaks every
> string-comparison-based type match — `map_type` receives `"i32 @1"`, `infer_c_expr_type` receives
> text containing `@N`.**

**After (i) is fixed these tests should turn green.** If any remain red, that is a new, unknown cause
and must be investigated. It must not be attributed to a second known defect, because there is not
one.

An earlier draft said "the tests will still fail after (i) is fixed, and that is expected". That
sentence was removed deliberately. Its motive was to stop a correct fix being reverted on the
strength of a still-red test, but its effect would have been to **pre-approve a failure**: an
implementer who fixed (i) correctly and then hit a genuine, different defect would have read "this is
expected" and stopped looking. **A sentence in a design document that says a red result is expected
grants that result an exemption from checking.**

## A6. Eight of the 23 lane tests check text shape, not compilation; five of those are green on output that cannot compile

Measured per-test in the lane run:

| Test | Regex it asserts | Result |
|---|---|---|
| `functions_codegen_c_run` | `long long add.*long long a, long long b` | **Failed** |
| `control_codegen_c_run` | `while .*i < 5` | **Failed** |
| `arrays_codegen_c_run` | `long long nums\[\]` | **Failed** |
| `codegen_c_run` | (fragment) | Passed |
| `structs_codegen_c_run` | `typedef struct` | Passed |
| `strings_codegen_c_run` | (fragment) | Passed |
| `compiler_main_codegen_c_run` | `miko_read_file` | Passed |
| `compiler_main_args_codegen_c_run` | `(argc - 1) >= 2` | Passed |

These tests do read generated C text — they run `compiler/main.miko --run` and grep its stdout. What
they do not do is compile it. The three that fail are the ones whose regex requires spacing that the
markers destroy (`long long a, long long b`). The five that pass are the ones whose fragment survives
arbitrary corruption (`typedef struct`, `miko_read_file`).

**A green here means "this substring is present in text that clang rejects."** They are not C-compile
coverage and must not be counted as such; `bootstrap-c` is therefore relabelled so that the number
quoted for it is the number that actually compiles something.

## A5. The sentinel, specified

Requirements from the Lead: registerable on its own, runnable as a fast lane, and its failures
grouped separately in the summary rather than absorbed into the total.

- Label `bootstrap-c` on all C-backend tests; label `fast` on the lanes cheap enough for a
  pre-commit sentinel.
- A floor on the `bootstrap-c` member count, so a test silently losing its label is caught the same
  way a test silently disappearing already is.
- Measured cost: **18 tests, 75.8 s**, against 2183.55 s for the full suite — 28.8× cheaper. The two
  LLVM self-hosting tests consume 1580 s and have no part in detecting this defect class.
- Printed as its own group, e.g. `bootstrap-c: 0/18 passed` next to, never inside, the overall
  count. A lane that has never been run must be distinguishable from a lane that passes.