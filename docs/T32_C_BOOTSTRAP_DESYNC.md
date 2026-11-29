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
