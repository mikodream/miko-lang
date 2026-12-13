# T92 — The stdlib's builtin dependency map, and where "pure Miko" stops

**Status**: proposal. This step's product is the **method and its schema**. The executed map is the implementation step.
**Owner**: stdlib team. **Baseline**: worktree `miko-team-stdlib`, HEAD `b44a34e`
**Artifacts measured**: `dist/miko.exe` (self, sha256 `0E151FC8…`, 1,038,336 B, mtime 2026-12-14 00:41:57) and `build-vs-llvm/Release/miko.exe` (cpp, sha256 `984D2D4E…`, 36,400,128 B).
**Measurement scripts** (in `out/`, not version-controlled, reproduced in §7): `out/t92/measure.ps1`, `out/t92/gen_probes.ps1`, `out/t92/closure.ps1`.

I executed a **partial map** in order to write a method that is not fiction. §4 and §5 report numbers from real runs, not from reading code. Everything labelled *measured* has a command and its output below.

---

## 0. Corrections to the brief, stated first

Four premises in the brief are wrong or imprecise. They are cheap to fix now and expensive to build on.

| # | Premise as given | Measured | Consequence |
|---|---|---|---|
| 1 | "`runtime/miko_runtime.h` — the C runtime's public API, **160 functions**" | The `.c` **defines** 160 `miko_*` functions; the `.h` **declares 55**. | The 160/55 gap is itself a finding (§4, F1). The header is not the API surface; it is a *subset* that omits 105 defined functions, 36 of them with external linkage. |
| 2 | "`dist/miko.exe` is already built" + `build-vs-llvm\Release\miko.exe` | Both present and used. But `tools/self-stdlib-gate.ps1` **without** `-Compiler` selects the **C++** compiler and then refuses with `env-not-ready`. So the brief's harness description is right but the gate does not work bare. | Invoke it as `-Compiler <abs>/dist/miko.exe`. This is T81's shape again, in a harness not yet covered by `miko-compiler-find.ps1` (see §8 weakness 3 and §11 item 1). |
| 3 | "`docs/STDLIB_API.md` … `core.string` scalar functions (20/22)", "59 exported functions" | `string.miko` exports **25** `pub fn` (not 22); all of `stdlib/core` exports **62** (not 59). | Every "N/59" style ratio in `STDLIB_API.md` has a stale denominator. My map must not inherit it (§3.6). |
| 4 | "`vec` is rejected on the self backend" — used to conclude modules built on `vec` are dead | True for a **whole-module** compile; **false** for an `import` that calls only non-vec functions, because the self backend prunes to reachable functions. `import core.string` + `upper()` compiles **exit 0** with only `core__upper` defined. | "Reachable on self" is two different questions (§4, F2). This one changes the deliverable's headline number. |

The brief also says `T45`/`P0_STDLIB_SELFHOST_PLAN` may already cover this area. They do not, and this proposal builds beside them deliberately rather than duplicating them:

| Existing survey | What it actually maps | Why this map is not a duplicate |
|---|---|---|
| `docs/T45_BUILTIN_MATRIX.md` | **builtin → which backends offer it** (44 names vs 4 backends) | Different axis. T45 starts at builtins and asks "does this backend have it". This map starts at **stdlib functions** and asks "what does this function reach, directly and transitively, and does that reach C". T45 has no stdlib-function rows, no transitive column, no consumer column, and no per-engine C-symbol attribution. Its §三之二 finding (22 builtins already have runtime implementations) is *directly reused* here as input to F1. |
| `docs/BUILTIN_SPEC_INVENTORY.md` | **builtin → signature, category, impl location per backend, stdlib wrapper** | Also builtin-first. Useful as the canonical builtin *list* (44, matching `Builtins.h:71`), which I adopt in F3. It does not record which stdlib function reaches which builtin, so it cannot answer the purity question. |
| `docs/P0_STDLIB_SELFHOST_PLAN.md` | historical design record for P0-STD-001..004 | Header states "已完成，本文仅作历史记录" and warns the body is not a current-behaviour assertion. Its §3.1 blast-radius figure ("2/22") is **superseded** by F2 — not because its vec reading is false, but because the question it answers (which functions *mention* vec) is not the question that decides what a user can call. See the paragraph below. |
| `tools/self-stdlib-gate.ps1` | **per-module** state on the self backend (4 rows) | Closest overlap, and complementary rather than duplicate: it answers "can this file compile", my F2 answers "can a user call this function". They disagree for `string` and §4 F2 explains why both are right. |

One of the four is **wrong on a point that matters**: `P0_STDLIB_SELFHOST_PLAN.md` §3.1 states the vec dependency is confined to 2 of 22 functions ("其余 20 个函数零 vec 引用") and that therefore only `split`/`join` are affected. I verified the "zero vec *references*" claim directly — in `string.miko`, every `vec` token outside comments is on lines 171–204, i.e. inside `split`/`join` only, so the claim is **literally true**. What does not follow is the conclusion read from it. On the shipped compiler, importing `core.string` and calling a non-vec function **succeeds** (import pruning), while compiling the whole module fails — so neither "only 2 functions affected" nor "the module is dead" describes the real state. F2 replaces both with a per-function measurement: **20 of 62 exports blocked, 18 of them `collections`**. (The plan's population of 22 is also stale — `string.miko` now has 25 exports; the three its 20-item list omits are `is_valid_utf8`, `utf8_char_count` and `reverse_bytes`, all added or reworked after that plan was written. 20 + those 3 + `split`/`join` = 25, so the arithmetic is consistent, just frozen at an older revision.) The plan's route (c) decision — refuse, don't implement vec now — may still stand, but its blast-radius figure should not be re-quoted as 2/22.

---

## 1. The question this map answers, and the four it must not conflate

The Lead wants to write the runtime in Miko. That work has a hard floor: the new runtime may only call things that **still exist after `runtime/miko_runtime.c` is deleted**. So the operative question is not "how much of the stdlib is pure" in the abstract. It is:

> **If the C runtime were gone tomorrow, which stdlib functions would still have a definition?**

Answering that requires four separate facts per function, which the literature in this repo keeps collapsing into one:

| # | Fact | Why it is separate |
|---|---|---|
| **A** | Does this function **reach C** at all (directly or transitively)? | This is the C-removal blocker. |
| **B** | Is every builtin it reaches **implemented on engine E**? | `vec_push` reaches *no* C symbol and exists on cpp/interp — yet is unavailable on self. Opposite obstacle, opposite fix. |
| **C** | Is the function **reachable from anyone** (internal callers, exports, tests, examples)? | A leaf nothing calls is not a blocker; deleting it shrinks the map for free. |
| **D** | **What is the support for the claim** that it works on E? | `STDLIB_API.md` says its own ✓ marks are uneven: `core.math`'s 16 are three-engine ✓ but only interp survives "is the value right". |

**B and A must never share a column.** "Not implemented on this engine" is closed by writing codegen. "Calls C" is closed only by reimplementing in Miko or by keeping C. A plan that merges them produces the failure mode the brief warns about: it looks like progress when a module moves from ✗ to ✓ for reason B, while reason A is untouched — and C removal is exactly the goal that B does nothing for.

---

## 2. The schema

### 2.1 One row

One row is **one `(module, function, engine)` triple**, not one function. Engine is in the key because A, B and D are all engine-dependent — and §5.3 shows the *same* source operation lowering to *different* C symbols per engine, so a single engine-free row is not merely coarse, it is wrong.

```
Row = {
  # identity
  module            : string      # core.string | core.math | core.io | core.collections
  function          : string      # as written in source, e.g. pad_start
  visibility        : pub | private
  engine            : interp | cpp-llvm | self-llvm
  source_span       : file:line

  # (A) dependency, DIRECT — what this function's own body reaches
  direct_module_calls : [symbol]  # same-module functions, e.g. char_at
  direct_builtins     : [name]    # source-level builtins, e.g. str_index_of
  direct_operators    : [op]      # + on string, % , / , [i]  -- SEE 2.3
  direct_c_symbols    : [ {sym, surface} ]   # SEE 2.4: surface = own-runtime | libc

  # (A) dependency, TRANSITIVE — closure over direct_module_calls
  trans_c_symbols     : [ {sym, surface} ]   # union of direct_c_symbols over the closure
  trans_pure          : bool      # trans_c_symbols == []
  reaches_libc        : bool      # any surface == libc
  reaches_own_runtime : bool      # any surface == own-runtime

  # (B) capability, NOT dependency
  builtin_status      : { builtin -> available | unavailable(reason_id) }
  unavailable_reason  : null | not-implemented(engine) | tier-b-vec | tier-c-vec | environment

  # (C) consumers — who keeps this function alive
  consumers_internal  : [module.fn]
  consumers_external  : [ {kind: test|example|package|compiler, path} ]

  # (D) evidence
  evidence_kind       : value-assert(engine) | compiles-only | none
  evidence_path       : [path]

  # provenance
  measured_by         : script + artifact sha256
}
```

### 2.2 Why these columns, and not fewer

- **`direct_*` and `trans_*` both exist.** The brief's own example is the reason: `pad_start → char_at → miko_char_at`. Measured on cpp (§5.1): `pad_start`'s *direct* C symbols are `[miko_str_cmp, miko_str_concat]` — **`miko_char_at` is not among them.** It arrives transitively via `code_point_count`, `take_code_points`, `repeat`, `byte_at`. A table with only the transitive column cannot answer "which function should I fix first"; a table with only the direct column cannot answer "is this function pure". Both questions are asked, so both are stored.
- **`direct_operators` is not redundant with `direct_builtins`.** §5.2: `string.repeat` has **zero** source builtins and still emits `miko_str_concat`, because `+` on strings lowers to C. `math.is_even_i64` has zero builtins and emits `miko_runtime_fail` because `%` carries a division-by-zero guard. Any table built from *builtin call syntax* scores the whole `math` module as pure and is wrong about 5 of its 16 functions.
- **`builtin_status` is separate from `trans_c_symbols`.** Fact B vs fact A. `vec_push` has no C symbol anywhere (`runtime/` contains no `miko_vec_*` — T45 §三之二 measured this and I re-confirmed the absence) yet is unavailable on self. Its obstacle is codegen, not C.
- **`consumers_*` exists** because the brief asks who consumes the function, and because `STDLIB_API.md` already learned the lesson: 7 of its functions "have no execution support at all". A function nobody calls is deletable; a function called by `examples/` is a public commitment.
- **`evidence_kind` exists** so the docs' uneven ✓ marks cannot be laundered (§3.6).

### 2.3 The one column that is easy to leave out and must not be

`direct_operators` is the map's main claim to being better than a hand table. In Miko the compiler, not the source, decides that `+` on `string` means a C call, that `%` means a guard-and-abort, and that `v[i]` means a bounds check. **None of these appear as a builtin call in `stdlib/core/*.miko`.** They are invisible to any extraction that reads source syntax, and they are exactly where the surprising dependencies live.

Measured operator→C table (§5.2, both native engines):

| Source form | C symbol emitted | Surface | Engine |
|---|---|---|---|
| `a + b` on `string` | `miko_str_concat` | own-runtime | cpp, self |
| `a == b`, `a < b` on `string` | `miko_str_cmp` | own-runtime | cpp, self |
| `x / y`, `x % y` | `miko_runtime_error` (cpp) / `miko_runtime_fail` (self) | own-runtime | **differs** |
| `arr[i]` | bounds-check guard | own-runtime | cpp, self |
| `print(s)` | `printf` (cpp) / `miko_print_str` (self) | **libc** vs **own-runtime** | **differs** |

So the extraction cannot be source-only. That decides §3.

### 2.4 `surface`: which C is being reached, because "impure" is not one task

The Lead's scope ruling, recorded because it is the distinction that will be quoted:

> "I do not mean *all* native code. I mean this repository's own C/C++ source: `src/**/*.cpp` and `runtime/miko_runtime.c`. libc and clang are platform, on the same footing as the operating system — a release artifact realistically links them, and no self-hosting effort removes them."

So a C symbol is tagged with which surface it lives on:

| `surface` | Members (measured) | What removing it costs |
|---|---|---|
| `own-runtime` | every `miko_*`: `miko_str_concat`, `miko_char_at`, `miko_print_str`, `miko_runtime_fail`, `miko_runtime_error`, `miko_gc_alloc_object`, `miko_substring`, … | **write it in Miko** — this is the self-hosting work |
| `libc` | `printf`, `malloc`, `realloc`, `free`, plus the LLVM intrinsics `sqrt`/`floor`/`ceil`/`round` | **make the backend stop emitting it** — a codegen change, not a runtime rewrite |

Both are impure by the §5.2 rule, so this **does not change 18/62**. What it changes is the follow-up: `io.print_line` is impure on cpp via **libc** (`printf`) and impure on self via **own-runtime** (`miko_print_str`). Those are two different fixes, on two different teams, and a map with a single "impure" flag would send one ticket to the wrong owner.

This is exactly the case the Lead named: *"A function reaching `printf` and a function reaching `miko_print_str` are both impure today and both become pure under different amounts of work."*

---

## 3. How the map is produced, mechanically

### 3.1 Candidate mechanisms, and what each can and cannot see

| Mechanism | Sees | Blind to | Verdict |
|---|---|---|---|
| **(a)** static extraction from `stdlib/core/*.miko` | module calls, builtins, `pub`, consumers | operators (§2.3), per-engine lowering, transitive C | **necessary, insufficient** |
| **(b)** extraction from emitted IR, `--emit-ir --compile` (cpp) | every C symbol actually emitted, per `define` block | nothing about *source* intent; whole module present | **sufficient for A**, part of the map |
| **(c)** extraction from emitted IR, `--emit-ir` via self | per-engine lowering, pruning view | same as (b) | **required** — the engines disagree (§5.3) |
| **(d)** extraction from `runtime/miko_runtime.h` | declarations | definitions not in header (105 of 160!); lowering | **insufficient alone**, needed for F1 |
| **(e)** cross-reference of (a)+(b)+(c)+(d) | all of the above, and the differences between them | — | **chosen** |

### 3.2 Chosen mechanism: IR is the source of truth for dependencies; source is the source of truth for identity and consumers

- **Dependency facts (A)** come from **emitted IR**, parsed per `define` block. Reason: §2.3. The compiler's lowering is the only place that knows `+` on strings reaches `miko_str_concat`. A source scan cannot recover it, and a hand table does not know it exists.
- **Both native engines are compiled**, not one. Reason: §5.3 shows the same function reaching `miko_runtime_error` on cpp and `miko_runtime_fail` on self, and `printf` vs `miko_print_str`. One engine's IR is not a proxy for the other's.
- **Identity, visibility, consumers (C)** come from `stdlib/core/*.miko`. IR has no `pub`.
- **Capability (B)** comes from **actually running each engine** on a per-function probe, not from `STDLIB_API.md`. Reason: §4 F2 — the document's `vec` statement is true for whole-module compilation and false for imports, and only a probe shows that.
- **Header/definition sets (F1)** come from the two runtime files directly.

**Which IR product, and why both:** `--emit-ir` under `--compile` (cpp) does **not** prune the module — a program calling only `string.repeat` gets **33 `__miko_core_string__*` defines** (measured, §5.4). The self backend **does** prune — the same program gets **1** (`core__repeat`). That asymmetry is not a nuisance; it is why the method compiles **one probe per function** and then attributes C calls **per `define` block**. Per-block attribution makes the two engines directly comparable despite different pruning, and it was verified to agree: `string.repeat` → `[miko_str_concat]` and `is_digit_char` → `[]` on both (§5.4).

### 3.3 The generation procedure (exact)

1. **Enumerate exports** from `stdlib/core/*.miko` by regex on `pub fn`, stripping `//` comments first. → 62 rows (F2).
2. **Generate one probe program per function** (`out/t92/gen_probes.ps1`): `import core.<mod>;` + a `main` that calls that one function with type-correct literal arguments and prints the result. Functions taking a map are passed `collections.map_new()` inline. 62 probes generated, **62/62 compile on cpp, 42/62 on self** (F2).
3. **Compile each probe on both native engines** to IR.
4. **Parse each `.ll` into `fn → callees`** in a single pass (`out/t92/closure.ps1` — single pass matters; a naive per-block re-read is quadratic and I killed one such run at 2 minutes).
5. **Attribute**: for each `define` block, collect callees matching `miko_*` or a libc allowlist.
6. **Close transitively** over same-module callees only (`__miko_core_<mod>__*` / `core__*`), BFS.
7. **Join** with source-derived identity/consumers and with probe-derived capability.

### 3.4 The predicate for "reaches C" — and why `miko_*` alone is wrong

The first version of my script used `miko_*` as the C predicate. It reported `io.print_line` as **C-free**. That is false: on cpp, `print_line` emits `call i32 (ptr, ...) @printf`. Measured external targets in cpp IR, all non-module:

```
llvm, malloc, miko_char_at, miko_eprint_str, miko_gc_alloc_object, miko_input,
miko_runtime_error, miko_set_args, miko_str_cmp, miko_str_concat, miko_str_contains,
miko_str_index_of, miko_str_len, miko_substring, miko_to_string_char, miko_to_string_f64,
miko_to_string_i64, printf, realloc
```

So the predicate must be: **callee is not resolved to a Miko-defined function in the same compilation unit**. `miko_*` is a heuristic that happens to cover self and misses cpp's libc route. The `printf` miss changed a count from 4 to 3 pure functions in `string` and from 1 to 0 in `io`, i.e. it would have overstated purity by exactly the functions that do the most visible thing. **This is the map's own first negative-control lesson** and it is recorded rather than quietly fixed.

### 3.5 Single source of truth

Following `tools/lib/miko-compiler-find.ps1` (which exists because six harnesses each had a wrong path list):

> The map is **generated into one machine-readable artifact** — `docs/stdlib_dependency_map.json` — and every other representation (the human table in `STDLIB_API.md`, the summary counts in this document) is **rendered from it**.

Concretely: one script `tools/stdlib-depmap.ps1` owns generation; its output JSON is committed; a `-Check` mode regenerates and fails if the committed JSON differs (same shape as `rebuild-stage0.ps1 -Check`). **No document hand-writes a dependency row.** A reviewer who wants the table re-runs the script; a reviewer who edits the table by hand makes `-Check` go red. That is the only arrangement in which the map does not rot, and it is the specific failure the brief points at with the six-path-list precedent.

I recommend `tools/stdlib-depmap.ps1` be a **toolchain-owned tool** (it belongs in `tools/`, which is outside my write scope). If the Lead prefers, I will land it under `tools/` with toolchain's agreement, or ship it as `stdlib/tools/` — the Lead should route this. §6 covers the boundary.

### 3.6 Not laundering the ✓ marks

Fact D is stored, not inferred. Per `STDLIB_API.md`'s own evidence table, a ✓ can rest on three very different things:

| `evidence_kind` | What it actually asserts | Engines it may support |
|---|---|---|
| `value-assert` | output compared byte-for-byte | the engine it ran on |
| `compiles-only` | `--compile --emit-ir` exited 0, never linked or run | **none** as to correctness |
| `none` | no test calls it | — |

The map will therefore **not** carry a boolean "works". It carries `evidence_kind`, and the summary will quote two numbers separately: *usable* (compiles on that engine) and *value-verified* (an executed assertion exists). For `core.math` the difference is stark and already documented: 16 functions are three-engine ✓ but only interp has value assertions. My map must not turn that into 16 verified. The integrated report will say, for example, `math: 16/16 compiles on both native engines; 0/16 value-verified on either`.

---

## 4. Findings established now, with measurements

### F1 — The runtime's real surface is 160 functions; the self backend can call 41 of them

```
$ pwsh -NoProfile -File out/t92/measure.ps1
== FINDING 1: runtime surface vs self-backend declares ==
  A runtime.c unique miko_* definitions : 160
    static (TU-private)                 : 69
    external linkage                    : 91
  B miko_runtime.h unique declarations  : 55
  C self backend declares (miko_*)      : 41
  C' self backend declares (all @sym)   : 46
  A minus C                             : 119
    of which static                     : 69
    of which external                   : 50
  external, undeclared by self, AND unreferenced by the C++ backend: 47
```

**How measured.** `miko_*` definitions at column 0 in `runtime/miko_runtime.c` (`^(static\s+)?<type> (miko_\w+)\s*\(`), deduplicated (160 unique from 165 matches — 5 names appear twice as forward declaration + definition). Header declarations = `;`-terminated non-comment lines containing `miko_\w+\s*\(` (55). Self declares = `declare … @(miko_…)` strings built in `compiler/codegen_ll.miko` (41; 46 including libc `sqrt/floor/ceil/round/exit`).

**The three numbers that matter:**

- **160 defined, 55 declared in the header, 41 declared by self.** The header is not the API; it omits 105 defined functions. It is therefore *not* a usable source of truth for "what exists".
- **119 functions are defined and never declared by the self backend.** 69 of those are `static` — invisible outside the translation unit by construction, so their deletion is purely internal. **50 have external linkage and the self backend never names them.**
- **47 of those 50 are also referenced nowhere in the C++ sources** (`src/`, `include/`). That intersection is the cheapest deletion set in the whole self-hosting effort, and it is currently nobody's list. Examples: all eight `miko_file_*` handle functions, `miko_thread_*`/`miko_mutex_*`, `miko_gc_stats`, the `miko_gc_slab_*` instrumentation family, `miko_vec_new`/`miko_vec_reserve`.

**One of them deserves a flag, and the Lead confirmed it tree-wide and sharpened it.** `miko_gc_safepoint` is in that 47. Across the **entire tree** it has: one definition (`runtime/miko_runtime.c:1713`), one header declaration (`runtime/miko_runtime.h:78`), two calls in `tests/runtime_gc_threads.c` (lines 28, 39), and **zero calls in any emitted IR from either backend**. So:

> `docs/GC_VISIBILITY_CONTRACT.md` states the rules for references that cross `miko_gc_safepoint()`, and **no compiled program ever crosses one**. The contract currently governs a boundary that does not exist in generated code.

That does not make the contract wrong — it makes it *unexercised by construction*, which is a different and more uncomfortable thing. It is a finding about the runtime, not about the stdlib; the Lead is registering it as a separate task, and I am not acting on it here. What matters for this map is narrow and mechanical: **the map must not report the GC's collection points as part of the live surface**, and any plan to rewrite the runtime in Miko should know that the safepoint path is currently unreachable from real code before it decides what that path must preserve.

> **Note on the difference between "cheap to delete" and "safe to delete".** 47 is an *upper bound* on no-cost removals, not a to-do list. A function can be unreferenced by emitted IR and still be called from C++ through a different route (I checked `.cpp`/`.h` text, not link inputs), and `miko_str_alloc` sits in that 47 while almost certainly being called through inline helpers inside the same `.c`. The map's job is to produce the candidate set **with its evidence**; confirming each removal is a follow-up with a link check.

> **On the 91/69 vs 72 split.** The Lead measured 91 external-linkage and 72 static; I measured 91/69. The 3-name difference is forward declarations counted as definitions. **My number (69) is the one to use**, because it deduplicates by definition site: 165 textual matches → 160 unique names → 5 names appearing twice (forward decl + definition). The Lead has explicitly said not to cite 72.

### F2 — 62 exports; 42 are usable on the shipped compiler, 20 are not — and the two reasons are different

Exported `pub fn` per module, measured by regex on source (comments stripped):

```
    collections  18
    io            3
    math         16
    string       25
    total        62
```

Per-function engine probe (`out/t92/gen_probes.ps1` → one program per export, type-correct arguments, one print):

```
cpp:  ok=61 fail=1   (string_join, then fixed by giving it a typed vec)
self: ok=42 fail=20
```

The 20 self failures split cleanly by **reason**, which is fact B and not fact A:

| Reason (from the compiler's own diagnostic) | Count | Members |
|---|---|---|
| `vec<T> not available … tier B` (gap) | 18 | all 18 `collections.*` |
| `vec<string> … a gap rather than a boundary` | 2 | `string.split`, `string.join` |

So on the shipped compiler today, **42 of 62 exports (67.7%) can be reached; 20 (32.3%) cannot**, and every one of the 20 is blocked by one thing: `vec`. That is a much sharper statement than "collections is broken", and it is actionable: closing `vec` tier B on self would move **20 of 62** functions from dead to live in a single change.

**The premise I had to correct in order to get this number right.** Compiling `stdlib/core/string.miko` *as a program* fails (`tier-b-vec`) — this is what `tools/self-stdlib-gate.ps1` does, and its table records `string → tier-b-vec`. But a *user* writes `import core.string` and calls `upper`. That path **succeeds**, because the self backend prunes to reachable functions: only `core__upper` is defined. Measured:

```
$ dist/miko.exe stdlib/core/string.miko out/t92/direct_string      # whole module
error: vec<string> is not available … (P0-STD-003, a gap rather than a boundary)   exit=1
$ dist/miko.exe --emit-ir out/t92/p_string_upper.miko out/t92/self_string_upper2  # import + call
success                                                                           exit=0
```

**Consequence for the Lead's number.** "How many stdlib exports are dead on the shipped compiler" = **20, all vec-blocked**. It is *not* 43 (collections 18 + string's 25) as a whole-module reading would suggest, and it is not 0 as an import-only reading of `string` might suggest. The gate's `string → tier-b-vec` row is **not wrong**, but it answers "can this file be compiled standalone", which is a different question from "can a user call this function", and the two are now recorded separately.

### F3 — The stdlib uses 13 of 44 builtins, and every one of the 9 non-vec ones is declared by the self backend

```
== FINDING 3: stdlib builtins ==
  canonical builtin count (Builtins.h)  : 44
    collections   5 : len, vec_new, vec_push, vec_pop, vec_set
    io            3 : print, input, eprint
    math          0 :
    string        8 : len, char_at, substring, vec_new, vec_push, to_string_char, str_index_of, str_contains
  union used by stdlib                  : 13
    char_at, eprint, input, len, print, str_contains, str_index_of, substring, to_string_char, vec_new, vec_pop, vec_push, vec_set
```

Checking each of the 13 against the self backend's 41 declares: the **9 non-vec** builtins (`char_at, eprint, input, len, print, str_contains, str_index_of, substring, to_string_char`) all resolve to a self-declared `miko_*` symbol. The **4 vec** builtins resolve to nothing — `vec_new/push/pop/set/clear/reserve` do not appear in `compiler/codegen_ll.miko` at all (0 hits each) and there is no `miko_vec_*` symbol in `runtime/`.

**What this means for the C-removal plan.** The stdlib's dependency on C is **narrow**: 9 distinct `miko_*` symbols plus whatever operators add. It is not 160 and not 44. Writing those 9 in Miko would remove the stdlib's C dependency entirely — *except* that it would still need string allocation and GC, which is §3's line-drawing question and the real subject of §5.

**Where `STDLIB_API.md` is not borne out.** It claims `core.string.split`/`join` are ✗ on self "依赖 `vec<T>`", and `tools/stdlib-diff.ps1` agrees (`vec` case `SelfLLVM FAIL`, declared `interp,cpp-llvm`). But the doc's row for `core.string` scalar functions says **20/22** — the file has 25 exports, so the ratio's denominator is stale by 3. I checked the sample against actual verdicts rather than the document, per the brief: `stdlib-diff` today reports **9/9 pass, 0 real-defects, 0 unexpected-pass**, and its `vec` row is the only self-column FAIL — consistent with F2's 20/62, not with a doc that implies only `split`/`join` are affected.

---

## 5. Where "pure Miko" stops — the decidable criterion

### 5.1 The test

> **A function is *transitively C-free on engine E* iff, in the IR that engine emits for a probe calling it, the transitive closure of same-module callees reaches no callee that is unresolved within the compilation unit.**
>
> Decidable by parsing IR: build `fn → callees`, BFS from the target over same-module callees only, and test the union of external (non-module) callees for emptiness.

Two properties that make this a real criterion rather than a restatement of intent:

- It is **per engine**, because the engines disagree (§5.3). "Pure Miko" is not an engine-free property.
- It is **decided by the compiler**, not by reading source. The compiler is the only thing that knows `+` reaches C.

### 5.2 Where I draw the line, and why

The brief asks explicitly: does a function that calls `print` count as pure? Does one that allocates a string?

**My line: allocation and I/O are *not* pure; arithmetic on machine words is.** The operative reason is the one the brief supplies — *the answer determines how much of the stdlib survives the C removal*, so the line must be drawn where "survives" is true, not where it is flattering.

- **`print` is not pure.** It reaches `printf`/`miko_print_str`. Those do not exist without libc/the runtime, and no Miko-written runtime gets them for free. Counting it pure would claim a function works in a world with no C underneath, which is exactly the world being planned for.
- **String allocation is not pure.** `+`, `==`, `substring`, `to_string_char` all reach `miko_str_concat`/`miko_str_cmp`/`miko_str_alloc`. Strings *come from* the runtime; a "pure" function that produces one has a C dependency even if its own body has no call.
- **Integer/float arithmetic on declared-width values is pure**, *unless the operator carries a compiler-inserted guard*. `x / y` and `x % y` emit `miko_runtime_fail` (division by zero); `arr[i]` emits a bounds check. This is the one place my criterion is stricter than "does it call a builtin", and it is the one that catches the module everyone would have called pure: **`math` has zero source builtins and 5 of its 16 functions reach C** (`gcd_i64`, `lcm_i64`, `pow_i64`, `is_even_i64`, `is_odd_i64` → `miko_runtime_fail`).
- **`len` on a vec is pure** — measured, not assumed: `len(vec)` inlines to `getelementptr` + `load` on the vec header, no call. `len` on a *string* calls `miko_str_len`.

I am stating the line as a rule with a stated cost, so a reader can move it and see the number move. The three candidate answers, with their measured consequences:

| Line drawn at | Pure count (cpp) | What it means |
|---|---|---|
| "no call to C at all" (**RULED — this is the line**) | **18 of 71 defined / 18 of 62 exports** | honest floor; survives C removal with zero new work |
| "C calls OK if they are alloc/GC/guard only" | +9 → 27 of 62 exports | claims the runtime-under-construction as available; circular |
| "any defined function" | 71 defined / 62 exports | says nothing about C removal |

**This line is no longer my judgement; the Lead has ruled on it.** The ruling and its reason, recorded here so the number is not re-litigated:

> The question the map answers is "if the C runtime were gone tomorrow, which stdlib functions would still have a definition". A function that calls `miko_str_concat` would not. Treating the runtime-under-construction as already available is exactly the circularity that makes a plan look further along than it is. **Quote 18/62.**

**Sensitivity footnote — if the Lead had ruled the other way, this is what changes.** The +9 functions whose *only* C calls are allocation/GC/guard symbols, i.e. the exact set that would flip to "pure" under the looser line (measured):

| Function | C symbol it reaches |
|---|---|
| `collections.map_new` | `miko_gc_alloc_object` |
| `math.gcd_i64`, `math.is_even_i64`, `math.is_odd_i64`, `math.lcm_i64`, `math.pow_i64` | `miko_runtime_error` |
| `string.join` | `miko_runtime_error`, `miko_str_concat` |
| `string.repeat`, `string.string_concat` | `miko_str_concat` |

18 + 9 = **27 of 62**. The table stays in the document because the number is an input to a decision, and the decision-maker should see how far it moves and on whose names.

**The number to quote: 18 of the 62 exported functions (29.0%) are transitively C-free on cpp; 14 of 49 reachable on self (28.6%).** They are `math` (11), three character classifiers, and four `collections` length/key accessors — but see §5.5: the four `collections` ones are pure and *unreachable* on self. That is a real and uncomfortable answer: **the stdlib as it exists today cannot host a Miko-written runtime**, because the pieces a runtime needs most — strings, printing, allocation — are precisely the pieces that are not pure. The runtime must be written *beneath* the stdlib, not on top of it.

### 5.3 The engines disagree on the C symbol, so one column cannot hold the answer

Same source function, per-`define`-block attribution, both engines:

| Function | cpp C symbols | self C symbols |
|---|---|---|
| `math.is_even_i64` (`%`) | `miko_runtime_error` | `miko_runtime_fail` |
| `math.gcd_i64` (`/`) | `miko_runtime_error` | `miko_runtime_fail` |
| `io.print_line` | **`printf`** | `miko_print_str` |
| `string.string_eq` | `miko_str_cmp` | `miko_str_cmp` |

The *set of pure functions* is identical across engines (14 of them, §5.4) — but the *symbols* are not, and a map with one `c_symbol` column would be wrong on whichever engine it did not measure. This is why `engine` is part of the row key.

### 5.4 The measured pure set, and how far the two engines agree

```
cpp  : 18 of 71 defined  / 18 of 62 exports
self : 14 of 49 reachable
transitive-pure (cpp):
  math.abs_i32, math.abs_i64, math.abs_f64,
  math.max_i32, math.max_i64, math.max_f64,
  math.min_i32, math.min_i64, math.min_f64,
  math.clamp_i32, math.clamp_i64,
  string.is_alpha_char, string.is_digit_char, string.is_space_char,
  collections.map_len, collections.int_map_len, collections.map_keys, collections.int_map_keys
```

**How far "the engines agree" actually goes, stated exactly:** the self pure set is a strict **subset** of the cpp one — 14 of 18, with no function pure on self and impure on cpp. The 4 that differ are precisely the `collections` accessors, and they differ for reason **B** (unreachable on self), not reason **A** (they reach no C on either engine). So on every function both engines can compile, the dependency verdict is identical; the count differs only because self cannot compile 4 of them at all. That is the cleanest possible cross-engine agreement available, and it is worth noting *why* it is clean: fact A is a property of the function body, while fact B is a property of the type the engine accepts.

### 5.5 One row that proves the schema needs both columns

The four `collections.*_len` / `*_keys` functions are **transitively C-free** — `len(vec)` inlines to `getelementptr` + `load`, and returning a vec field is a field copy. Measured `map_len` body on cpp:

```llvm
%struct.field = getelementptr inbounds %miko.…StringMap, ptr %m1, i32 0, i32 0
%struct.field.load = load ptr, ptr %struct.field, align 8
%vec.field = getelementptr inbounds %miko.vec_header, ptr %struct.field.load, i32 0, i32 0
%vec.len = load i64, ptr %vec.field, align 8
ret i64 %vec.len
```

No call of any kind. So fact A says **C-free**, and fact B says **unreachable on self** (they fail with `tier-b-vec` because the `StringMap` parameter contains `vec<string>`). This single row is the clearest demonstration of why the schema needs both columns: merging them records either "pure" (wrong to act on — you cannot call it) or "impure" (wrong cause — nothing here calls C). The map keeps them apart, so the Lead reads: *closing vec tier B converts 4 already-C-free functions from dead to live, and costs nothing in C-removal terms.*

---

## 6. Negative controls — how I show the map is not printing a plausible table

Per `GLOBAL_QUEUE.md` §4. Three controls, all run.

### NC1 — Add a dependency, watch the map record it

Copied `stdlib/core/*.miko` to an isolated root (`out/t92/negctl/stdlib/core/`), added one call to `is_digit_char` — a function measured C-free:

```miko
return (code >= 48 && code <= 57) || str_contains(to_string_char(code), "5");
```

```
BASELINE  is_digit_char IR C-calls: []
MUTATED   is_digit_char IR C-calls: [miko_str_contains, miko_to_string_char]
```

The map went from `[]` to two symbols, and they are the two the injected line names plus nothing else.

### NC2 — Remove a dependency, watch it disappear

`math.is_even_i64` uses `%`, which carries a division guard. Replaced the body with a modulo-free comparison:

```
BASELINE  is_even_i64 C-calls: [miko_runtime_fail]
MUTATED   is_even_i64 C-calls: []
```

Both directions move. A table that only ever printed a plausible constant could not do this.

### NC3 — The case a hand-written table would miss (the important one)

This is the control that justifies the whole method. A hand table built by grepping `stdlib/core/*.miko` for builtin names produces:

```
collections  src-builtins=5   [len, vec_new, vec_push, vec_pop, vec_set]
io           src-builtins=3   [print, input, eprint]
math         src-builtins=0   []
string       src-builtins=8   [len, char_at, substring, vec_new, vec_push, to_string_char, str_index_of, str_contains]
```

That table says **`math` has zero builtins, therefore `math` is pure.** The IR says **5 of `math`'s 16 functions emit `miko_runtime_fail`** because `%` and `/` carry compiler-inserted guards (`gcd_i64`, `lcm_i64`, `pow_i64`, `is_even_i64`, `is_odd_i64`). Four more string functions similarly reach C through `+`/`==` with no builtin in sight.

So the hand table is wrong in a direction that matters: it **overstates purity by 5 functions in the module with the best purity story**, and it does so silently, because nothing about the source text hints that `%` calls C. The IR-based method catches it; a source grep cannot. That is the map's reason to exist.

A second, smaller instance of the same lesson came from my own script: using `miko_*` as the C predicate reported `io.print_line` as pure, because cpp lowers `print` to `printf`. The predicate had to be "unresolved within the compilation unit". **The map's own first draft had a false pure row, and only re-measuring on the second engine exposed it.**

---

## 7. Reproducing this

All scripts are under `out/t92/` (not version-controlled; the implementation step will promote them to `tools/`).

```powershell
cd C:\Users\Administrator\project\miko\miko-team-stdlib
$env:TMP="C:\Users\Administrator\project\miko\miko-team-stdlib\out\tmp"; $env:TEMP=$env:TMP
New-Item -ItemType Directory -Force -Path $env:TMP,out\t92\probe2,out\t92\cpp2,out\t92\self2 | Out-Null

pwsh -NoProfile -File out/t92/measure.ps1          # F1 + F3 + export counts
pwsh -NoProfile -File out/t92/gen_probes.ps1       # 62 per-function probe programs

# compile every probe on both native engines
foreach ($f in Get-ChildItem out/t92/probe2/*.miko) {
  & build-vs-llvm/Release/miko.exe --compile --emit-ir -o "out/t92/cpp2/$($f.BaseName).ll" $f.FullName
  & dist/miko.exe --emit-ir $f.FullName "out/t92/self2/$($f.BaseName)"
}

pwsh -NoProfile -File out/t92/closure.ps1 -Glob 'out/t92/cpp2/*.ll'  -PrefixRe '__miko_core_'   # transitive, cpp
pwsh -NoProfile -File out/t92/closure.ps1 -Glob 'out/t92/self2/*.ll' -PrefixRe '__miko_core_'   # (self needs the fixed variant, §8)
```

**Harness baselines re-confirmed this round** (so the numbers above are anchored to a tree whose gates are green):

```
stdlib-diff : pass=9/9  real-defects=0  unexpected-pass=0  environment-unready=0  ir-invalid=0
self-stdlib-gate -Compiler <abs>/dist/miko.exe -ObserveOnly : pass (4 modules in declared state)
```

---

## 8. Known weaknesses of this method (stated so they are not discovered later)

1. **Probe arguments are synthetic.** A function's C dependencies can depend on argument *types* (e.g. `len` on string vs vec). I used type-correct literals, but a function whose body dispatches on a runtime type could under-report. Mitigation: for `len` I verified both forms by hand (string → `miko_str_len`; vec → inlined GEP, no call).
2. **Per-function probes cannot see cross-function inlining.** If a future optimizer inlines `miko_char_at` away (T82's LTO direction), the map's direct counts would change without any source change. The map records the dependency *as emitted today*, with the artifact sha256, so a change is attributable.
3. **The self-backend closure script needed a second variant.** The shared `closure.ps1` infers the module from a `__miko_core_<mod>__` prefix, which self's `core__<fn>` symbols do not carry; I ran a corrected inline version for self (reported in §5.4). The implementation step must not have two closure implementations — that is the six-path-list failure again. The tool will take an explicit module map.
4. **`consumers_external` is not yet collected.** I have the internal call graph and the export list, but I have not scanned `tests/`, `examples/`, `packages/` for call sites. Fact C is therefore partly unmeasured; only `STDLIB_API.md`'s own 2026-11-30 reading (52/59 called, 7 uncalled) is available, and its denominator is stale (§0.3). **And per the Lead's correction, `compiler/` must not be on that scan list** — see §11 item 3 for the measured reason.
5. **`47 cheap deletions` is an upper bound**, not a verified list (§4 F1 note).
6. **Interp is not covered by IR** — it has no IR. Its dependency facts must come from dispatch in `src/runtime/Interpreter.cpp`, which is a different mechanism. The map's interp rows will carry `evidence_kind` but a weaker `dependency_source`. I have not measured interp dependencies in this step.

---

## 9. What I will not do, and why

- **I will not implement the map in this step.** The deliverable is the method and schema. The Lead asked for the method here and the executed map next; executing fully now would also commit to a JSON location and a `-Check` gate that need approval first.
- **I will not edit `compiler/codegen_ll.miko` to add the missing declares or remove the 47 dead functions.** That is runtime/frontend territory (write scope). I report F1; I do not act on it.
- **I will not put the tool in `tools/` without the Lead routing it.** `tools/` is toolchain-owned. I need one of: toolchain agrees I land `tools/stdlib-depmap.ps1`, or I ship it under `stdlib/tools/`. I recommend the former, because a map that lives apart from the other harnesses will drift from them — the exact precedent the brief cites.
- **I will not "fix" the stdlib.** I found nothing broken in `stdlib/core/*.miko` this round that poisons the map, but I did find two documentation-level problems I am reporting rather than fixing: `STDLIB_API.md`'s stale denominators (59 vs 62, 22 vs 25) and the whole-module-vs-import ambiguity in its `vec` rows. Both are `docs/STDLIB_API.md` — in my scope — but they belong to the implementation step so this proposal does not carry two changes.
- **I will not delete the 69 `static` functions or the 47 unreferenced externals**, even though F1 makes them look free. Verifying each is a link-level check, and doing it under a "just measuring" heading is how a measurement task becomes an unapproved refactor.
- **I will not claim the 20 vec-blocked functions are "the stdlib's C dependency"**, or that closing tier B advances C removal. It does not: those functions are blocked by *codegen*, and fact A is untouched by fixing fact B. That conflation is the specific failure the brief names, and the schema is built to prevent it.

---

## 10. Decisions the Lead has ruled on (formerly the open ones)

All three are resolved. Recorded with the ruling so the next reader does not re-open them.

1. **Where the purity line sits for allocation — RULED: 18/62 stands.** My stricter line is adopted. The sensitivity (+9 → 27/62, exact names listed in §5.2) stays in the document as a labelled footnote, because the number is an input to a decision. Reason given: *"a function that calls `miko_str_concat` would not [still have a definition]; treating the runtime-under-construction as already available is exactly the circularity that makes a plan look further along than it is."*
2. **`libc` in or out of the C predicate — RULED: in, but as a separate `surface` category.** Scope is *this repository's own C/C++ source*: `src/**/*.cpp` and `runtime/miko_runtime.c`. libc and clang are platform, on the same footing as the OS, and are not being removed. So the predicate keeps libc but tags it `libc` vs `own-runtime` (§2.4). This does not change 18/62 — both surfaces are impure — but it separates two different follow-up tasks: *rewrite in Miko* vs *stop the backend emitting it*.
3. **Row key** — `(module, function, engine)` is accepted. The third dimension (`argument-shape`) is **deliberately not modelled** in this version; `len` remains the known case where it would matter (string → `miko_str_len`, vec → inlined GEP). Recorded as a limitation in §8 rather than silently assumed away.

---

## 11. Implementation plan (approved by the Lead)

Ownership: **`tools/stdlib-depmap.ps1` is mine**, plus a lib file under `tools/` if needed, and nothing else under `tools/`. Changes to a shared helper in `tools/lib/` go through the Lead.

1. Promote the three scripts to **one** tool: `tools/stdlib-depmap.ps1 -RepoRoot <abs> -Out docs/stdlib_dependency_map.json [-Check] [-SelfTest]`, with an explicit engine→module-prefix map (kills weakness §8.3 — the Lead will not accept two closure implementations).
2. Emit the JSON with the §2.1 schema **including the `surface` = `own-runtime` | `libc` tag from §2.4**; render the human table in `docs/STDLIB_API.md` from the JSON; wire `-Check` into the gates.
3. `consumers_external` from **`tests/diff`, `tests/stdlib`, `examples/`, `packages/`** only — this makes fact C real and lets the Lead order the runtime rewrite by what is load-bearing. **`compiler/` is deliberately excluded and the exclusion is documented in the tool**, with the measured reason: `compiler/*.miko` contains **zero** `import core.*` statements; its nine imports are `token, ast, symbols, type, lexer, parser, sema, codegen_ll, codegen_ll/codegen_c, main_ll` — all sibling compiler modules. Scanning it would return zero and look like coverage. That sentence goes in the tool so a later reader does not re-add the directory.
4. `-SelfTest` carries **NC1/NC2/NC3 as a permanent gate**, run as part of `-Check`: inject a dependency and require it to appear, remove one and require it to disappear, and require the `io.print_line` row to report `printf` on cpp and `miko_print_str` on self.
5. Hand F1's 47-name candidate set to runtime/frontend as a separate, link-verified task — not bundled with the map.

**Acceptance criteria (the Lead's, adopted verbatim):**

| # | Criterion |
|---|---|
| 1 | `-Check` passes on a clean tree |
| 2 | `-Check` **fails** when one row of the JSON is hand-edited |
| 3 | `-SelfTest` passes |
| 4 | `stdlib-diff` stays **9/9**, 0 real-defects, 0 unexpected-pass |
| 5 | `difftest` stays **129 pass / 2 known / 0 fail** |
| 6 | The map reports `io.print_line` as reaching **`printf` on cpp** and **`miko_print_str` on self** — the case my first draft got wrong |

**Expected headline for the Lead:** *of 62 stdlib exports, 42 are reachable on the shipped compiler and 20 are blocked (all by `vec`, tier B); 18 are transitively free of C on cpp and 14 on self; the stdlib's entire C surface is 9 `miko_*` symbols plus the operator table, split into own-runtime vs libc work. The stdlib cannot host a Miko-written runtime — the runtime has to go underneath it.*
