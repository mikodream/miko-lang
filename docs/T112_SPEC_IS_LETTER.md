# T112 — `is_letter(cp)`: specification, and the compile limit measured first

**Status**: specification only. Nothing implemented.
**Owner**: stdlib. **Baseline**: `miko-team-stdlib`, HEAD `79f0d9b`.
**Artifacts**: `build-vs-llvm/Release/miko.exe` (cpp), `dist/miko.exe` (self).
**Probes**: `out/t112/` (git-ignored).

The Lead's instruction was to measure the compile limit **before** specifying the table, because *a table too large to compile is not a table*. That is §1, and it changes the specification: the obvious encoding is the one that fails.

---

## 1. The compile limit, measured first

### 1.1 The obvious encoding fails at 74

A 677-range table has ~1354 comparisons. The natural way to write it is a `||` chain, which is what `compiler/codegen_ll.miko:1983` (`is_builtin_name`, 40 terms) and `main_ll.miko:809` (`nr_is_keyword`, 18 terms) already do. Generating chains of increasing length and compiling:

| `||` terms | cpp-llvm | self-llvm |
|---|---|---|
| 50 | ok | ok |
| 55 | ok | ok |
| 70 | ok | ok |
| **72** | **ok** | ok |
| **74** | **`0xC00000FD` STATUS_STACK_OVERFLOW** | **ok** |
| 100 | crash | ok |
| 200 | crash | ok |
| 700 | crash | ok |
| 1400 | crash | ok |

**cpp dies at 74 terms with a stack overflow**, and it dies by *crashing*, not by refusing: exit `-1073741571` = `0xC00000FD`, no diagnostic, no source line. The self backend compiles all 1400.

That asymmetry is why this had to be measured rather than assumed. **The backend that would ship the release artifact is the one that cannot compile the table**, and it fails silently enough that a generator run would produce a segfault with no explanation of which function was too big.

### 1.2 The limit is nesting depth, not table size — so the encoding decides

A `||` chain is **left-nested**: `((((a || b) || c) || d) …)`. That is 74 levels of recursion in the cpp parser. The table's *size* was never the problem. Measured, same 200 terms in two encodings:

| Encoding | 200 terms | 400 | 800 | 1400 |
|---|---|---|---|---|
| `a \|\| b \|\| …` (nested) | **crash at 74** | crash | crash | crash |
| `if cp == n { return true; }` × n (flat) | **ok** | ok | ok | **ok** |

Flat statements have constant nesting depth regardless of count. **So the specification's first requirement is: the generated code is a flat sequence of `if` statements, never a `||` chain.** A generator that emits `||` will produce a file that compiles at 72 ranges and segfaults at 74, which for a 677-range table means always.

### 1.3 At real scale, all three engines are happy

Generated a 677-range `is_letter` in the flat form and compiled it:

```
source: 682 lines, 33 783 bytes
cpp  : exit 0, prints true / false   (correct at both boundaries)
self : exit 0, success, IR 940 956 bytes
```

And the **chunked** form also works if a single function is ever judged too large:

```
40 chunks x 35 terms = 1400 comparisons, 124 lines
cpp  : ok, prints true / true / false
self : ok, and LINKED + RUN in the VS environment -> true / true / false
```

So there are two viable encodings and both are verified on both engines. §3 chooses between them.

---

## 2. What `is_letter` answers

> **`is_letter(cp)`** — true when `cp` is a Unicode code point in a Letter general category (`Lu`, `Ll`, `Lt`, `Lm`, `Lo`), **including the astral planes**; false otherwise. It is the question `is_alpha_char` was commonly assumed to answer, and which that function cannot answer at any input above ASCII.

Deliberately **not** `is_alpha`: "alpha" is the name that already means two things in this tree (T110 §1.1: `is_alpha_char(95) == false` vs `lexer.is_alpha('_') == true`). A third function with "alpha" in its name would make it three.

Deliberately **not** an `is_alpha_char` behaviour change: T106/T110 both ruled the unit stays, because re-uniting it breaks callers and changes no answer.

### 2.1 Scope: 677 ranges, astral included

| | Code points | Contiguous ranges |
|---|---|---|
| BMP letters | 48 973 | 380 |
| Astral letters | 92 055 | 297 |
| **Total** | **140 028** | **677** |

Astral is **in the definition** per the T110 ruling. If the implementation later ships a subset for size reasons, the subset must be visible in review — the failure mode being guarded against is the T106 one: a partial implementation whose tests only reach the 87% it covers.

**What would be missed by the obvious shortcut, stated so a reviewer can check:** the top 10 ranges cover 42 608 of 48 973 BMP letters (87.0%), and the single largest is U+4E00..U+A48C (22 157 CJK). A table built from "the ranges I thought of" lands near 87% and looks complete.

---

## 3. The specification

### 3.1 Generator input

**Input: the Unicode Character Database's `UnicodeData.txt` plus `DerivedCoreProperties.txt`**, filtered to general category `Lu|Ll|Lt|Lm|Lo`. Not a hand-written list, not a Wikipedia table, not another language's runtime — those are all derived, and a derived table cannot be checked against its source.

The UCD is versioned (`Unicode 16.0.0` currently); **the version string goes in the generated file's header**, so a table's age is readable without archaeology. Re-running the generator on a newer UCD produces a diff whose size is the interesting number.

### 3.2 Where the generated source lives

`stdlib/core/unicode_letter_table.miko`, a **generated, committed, machine-produced** file:

- **Committed**, because the build must not require network access or a UCD checkout.
- **Generated**, because 677 hand-typed ranges is 677 chances to be wrong.
- **With a `-Check` mode**, the same shape as `tools/stdlib-depmap.ps1`: regenerate and fail on drift. Precedent is explicit — the depmap exists because six harnesses each kept a wrong hand-list.

The generator itself is `tools/gen-unicode-table.ps1`, **toolchain-owned**, not mine. That is a routing request, not a claim.

### 3.3 Size

Measured on a synthetic 677-range function in the flat form:

| | Value |
|---|---|
| Source lines | 682 |
| Source bytes | 33 783 |
| Emitted IR (self) | 940 956 bytes |
| Comparisons per call (worst case) | 1 354 |

The IR size is the number to watch: ~940 KB for one function, against a compiler whose own `dist/miko.exe` is ~1 MB. **This is a real cost and the thing most likely to make the table be rejected on reflection.** A binary-search encoding over the ranges would cut worst-case comparisons from 1354 to ~10 and the IR substantially, at the cost of a sorted literal array — which Miko cannot express today (no module-scope array literal, `vec` self-dead). **So binary search is blocked on the same T107 that blocks everything else here**, and this specification ships the linear form knowing that.

### 3.4 The function

```miko
// stdlib/core/unicode_letter_table.miko
// GENERATED from Unicode 16.0.0 UCD (UnicodeData.txt + DerivedCoreProperties.txt),
// categories Lu/Ll/Lt/Lm/Lo. Do not edit by hand: tools/gen-unicode-table.ps1 -Check.
//
// Flat if-statements, NOT a || chain: measured, cpp-llvm dies with 0xC00000FD
// STATUS_STACK_OVERFLOW at 74 chained terms (see T112 §1.1) while the flat form
// handles 1400. The table's size was never the limit; the nesting depth was.
pub fn is_letter(cp: i64): bool {
    if cp < 0 { return false; }
    if cp >= 65 && cp <= 90 { return true; }        // A-Z
    ...
    return false;
}
```

Two things the generated body must do that a naive one would not:

1. **`cp < 0` early**, because `code_point` returns `-1` for out-of-range; a linear scan would otherwise just fall through and return `false` correctly, but the explicit guard documents the interface with H5's sentinel.
2. **Ascending order**, so the ranges are readable and so a future binary-search encoding is a mechanical rewrite rather than a re-derivation.

### 3.5 Tests

Per the T110/T106 calibration discipline:

| Case | Asserts | Discriminating? |
|---|---|---|
| `356` ASCII letters and digits and `_` | `is_letter('A')`, `is_letter('z')`, `!is_letter('5')`, `!is_letter('_')` | **no** — every partial table passes these. Regression guards, labelled C. |
| `357` the three scripts a "ranges I thought of" table would miss | `is_letter('é')`, `is_letter('α')`, `is_letter('д')` | **yes** — a top-10-ranges table gets 87% and these are in the 13% |
| `358` CJK and astral | `is_letter('中')`, `is_letter('𐐀')` (U+10400, astral) | **yes** — astral is the part a size budget drops first |
| `359` non-letters that look like letters | `!is_letter('٣')` (Arabic digit), `!is_letter('²')` (No), `!is_letter('_')`, `!is_letter('中' + combining)` | **yes** — over-wide ranges are the other failure direction |

**The pair that matters**, in the T110 sense: a table that returns `true` for everything passes 357 and 358 and fails 359 only if 359 is written. A table that returns `false` for everything passes 359 and fails 357/358. Neither half alone proves the table; the two directions together do.

---

## 3.6 What 940 KB of IR does to `bootstrap` — measured

The Lead asked for this number rather than leaving it implied. Answer: **it does nothing to the ladder today, and it would be a 20% increase in the ladder's product if the compiler ever imported the table.** Both halves measured.

### The ladder does not carry the table

`tools/bootstrap.ps1:383` compiles with `--self`, and `--self` compiles `compiler/*.miko` via `combine_modules`. **`compiler/*.miko` contains zero `import core.*`** — verified: its six imports are `ast`, `codegen_ll`, `lexer`, `parser`, `sema`, `types`, all sibling compiler modules. So no stdlib module is in the ladder's input, and the table cannot enter it by being added to `stdlib/`.

Measured ladder product on this tree:

```
$ dist/miko.exe --self out/ladder_probe
success, 140.2 s wall
--self IR: 4 618 035 bytes
```

That is the real number the 940 KB would be compared against — **not the 4.6 MB the Lead quoted from a different reading, but 4.618 MB, and it takes 140 seconds to produce.** (Which is a separate observation worth having: one ladder generation is 2.3 minutes of emitters, and `-Generations 3` means roughly seven.)

### If a user program imports the table, the cost is 234× on a small program

The number that actually matters for a *user*, measured on a shadow stdlib with a real 677-range module (682 lines, 35 122 bytes of source):

| Probe | self IR |
|---|---|
| `import core.string` + one call | 4 037 bytes |
| `import core.unicode_letter_table` + one call | **942 808 bytes** |

So importing the table takes a tiny program's IR from 4 KB to 943 KB — **234×**. The table dominates the product completely; everything else in the program is rounding error.

### What this means, stated as the trade it is

1. **The ladder is unaffected.** No bootstrap cost, no fixed-point change, no release-workflow change. The 940 KB is a per-consumer cost, not a project-wide one.
2. **A consumer pays it once per compilation unit that imports it.** For a program already using the stdlib broadly this is 20% of a 4.6 MB product; for a program using one function it is 234×.
3. **The IR, not the source, is the cost.** 35 KB of source becomes 943 KB of IR — a 26.8× expansion — because 677 ranges become 1354 compares and 1354 branches with debug metadata.

**This is the number that should decide whether `is_letter` ships as one flat function.** A binary-search encoding over the same 677 ranges would cut the compare count from ~1354 to ~10 and the IR correspondingly, and it is blocked on a sorted literal array — which is blocked on T107. **So the honest recommendation is: ship `is_letter` after T107, in a form T107 makes possible, rather than ship it now and rewrite it.** I am not going to declare 943 KB acceptable on the project's behalf, and I am not going to call it unacceptable either — it is a per-consumer expansion whose acceptability depends on what consumes it, and that is the Lead's call with this number in hand.

**Unmeasured, stated as unmeasured:** the 140 s ladder time was measured once, on this tree, with this binary. I have not measured whether a table in the ladder's input would change it, because the ladder's input does not contain the table and I did not construct that hypothetical. If the compiler ever imports `core.*`, this section needs redoing.

---

## 4. The dependency, named

**T107 (`to_string_code_point`) is upstream of this in two independent ways**, and the second was not obvious before this measurement:

1. A user who has a *string* needs to decode it before `is_letter` is usable at all — that is `code_point`, already shipped, so strictly this is satisfied. But:
2. **The table cannot be generated into source that compiles until the flat-vs-chained encoding question is settled, and the binary-search encoding that would make it cheap needs a sorted literal array — which needs T107's precedent that Miko can express data at module scope.** Today the linear flat form *works*, at ~940 KB of IR. It is viable; it is not good.

So: **the table is possible today and poor today.** T107 is what makes it good. That is a different and weaker claim than "blocked", and it is the accurate one.

---

## 5. What I am not deciding

- **Whether ~940 KB of IR for one function is acceptable.** That is a judgment about the compiler's output size and belongs to whoever owns the release artifact's budget, not to me. I have measured it and stated it; I am not going to declare it fine.
- **The generator's implementation.** `tools/gen-unicode-table.ps1` is toolchain scope.
- **Whether the table should ship at all**, given the cost — the Lead may reasonably rule that `is_letter` waits for a binary-search encoding and therefore for T107, and my §3.3 makes that a defensible reading.
- **The exact Unicode version to pin.** 16.0.0 is current at the time of writing; whoever generates should state what they used.

---

## 6. The hazard this specification exists to prevent

Restating, because it is the whole reason for the document: a `||`-chain generator would have been the natural implementation, it would have compiled the first 72 ranges, and it would have **crashed with a bare `0xC00000FD` and no diagnostic** on the 74th. The person who wrote it would have seen a stack overflow with no source line in a file they did not hand-write, and the likeliest next step is to blame the generator's output rather than its encoding.

**One measurement — 74 terms, two encodings — turns that into a one-line rule in the generator's header.** That is the entire return on measuring before specifying.
