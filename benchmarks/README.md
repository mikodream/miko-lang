# benchmarks

Programs that measure one thing each. They exist because "fast" is a claim, not a
property: without a number in front of it, a language can regress by 30x and
nobody notices.

Every `.miko` here has a same-shaped `.go` beside it except `str_scan.miko` and
`str_build.miko`, which measure language-level defects rather than comparing
against Go.

Run one:

```
dist\miko.exe benchmarks\str_scan.miko out\str_scan      # -O2 via dist\miko-link.bat
out\str_scan.exe
```

## str_scan

`str_scan.txt` is 20 000 bytes of `abcdefghij` repeated. `str_scan.miko` reads it
with `read_file`, then scans it 20 times with

```
while i < n { total = total + char_at(s, i); i = i + 1; }
```

The string has to come from a file rather than a literal: with a literal, clang
sees the constant length and hoists every `strlen` out of the loop, which hides
exactly the defect this benchmark exists to show.

What it caught: `len()` was `strlen()`, and `char_at` computed `strlen` itself to
bounds-check. So each character visit re-walked the whole string, and the loop was
O(n²) while touching each byte once.

| | before | after |
|---|---|---|
| 20 KB, 20 scans | 278 ms | 8 ms |
| `strlen` in emitted IR | present | none |
| n = 10k / 20k / 40k | quadratic | 8 / 8 / 7 ms |

The fix put the byte length in a header before the text (see
`MikoStringHeader` in `runtime/miko_runtime.c`), so the length is a load. The
flat row is the point: 4x the input, same time, because the per-character cost no
longer depends on the string's size.

## str_build

`str_build.miko` builds the same string two ways: `s = s + piece` and
`s = append_str(s, piece)`. This is the write-side counterpart to `str_scan`, and
it was the second half of the same defect - `str_scan` fixed reading, this fixed
writing.

| n (pieces) | `s + piece` | `append_str(s, piece)` |
|---|---|---|
| 20 000 | 85 ms | <1 ms |
| 40 000 | not measured | <1 ms |
| 100 000 | not measured | <1 ms |
| 400 000 | not measured | 1 ms |
| 1 600 000 | not measured | 4 ms |

Reproduce with:

```
out\str_build.exe 20000           # both paths
out\str_build.exe 1600000 append
```

The concat column stops at 20 000 on purpose: the shape is quadratic, so 8x that
input is roughly 64x the time, about 5 seconds, and the extra points would only
restate what one point already proves. The program itself refuses to run the
concat path above 20 000 for that reason.

The append column is flat where it matters: 16x the work (100 000 to 1 600 000)
costs 4 ms more, and the per-piece cost keeps falling. The buffer grows by
doubling and the append writes in place, so a long run of appends is amortised
O(1) per byte.

The `<1 ms` entries are below the 1 ms resolution of `mono_ms`, which is why the
larger sizes are in the table: a benchmark reporting "0 ms" at every size it
tries has stopped measuring.

### The cost this removed from the compiler

The self-hosted compiler accumulated its token stream, AST dump and IR text with
`stream = stream + piece`. Every one of those is a quadratic loop over a growing
string, so the compiler was unusable past about 50 KB of input.

| input | before | after |
|---|---|---|
| 23 337 B (200 functions) | 2 173 ms | 291 ms |
| 46 737 B (400 functions) | 6 408 ms | 298 ms |
| 93 537 B (800 functions) | 70 375 ms | 320 ms |
| `compiler/main_ll.miko` (29 096 B) | - | 279 ms |
| `compiler/codegen_ll.miko` (142 275 B) | 67 245 ms (did not finish linking) | 1 780 ms |

The before column is not a smooth curve: 2x the input cost 3x, then 11x. That is
the signature of a quadratic loop, and it is why the compiler felt like it hit a
wall rather than slowed down gradually.

The after column is essentially flat across 4x of input because what remains in
those 300 ms is process start plus the clang link, not compilation. Measured per
phase on the 800-function input, before and after:

| phase | before | after |
|---|---|---|
| lex | 47 074 ms | 17 ms |
| parse | 5 763 ms | 17 ms |
| sema | 30 ms | 18 ms |
| static rules | 16 ms | 3 ms |
| codegen | 17 ms | 8 ms |

Lexing was 85% of the time. `token.append_token` did
`return stream + kind + "|" + ... + "\n"`, rebuilding a multi-megabyte stream for
every one of ~40 000 tokens.

## fib / loop / nest / perf_compare

Straight comparisons against Go, kept for regression watching rather than
headline numbers. `perf_compare.miko` and `perf_compare.go` are the pair used when
quoting a ratio.

## Known gap

Nothing here measures allocation volume or peak memory. `append_str` removes the
repeated copying but the buffers are never freed, so a long-running program still
grows. Measuring that needs a way to report peak RSS, and fixing it needs the
reclamation half of item 7 in `ROADMAP.md` - `append_str` is the ownership rule,
not the reclamation strategy.

## gc_churn

`gc_churn.miko` builds one short string per iteration and drops it, so the live set
stays near zero while total allocation grows with `n`. It is the shape a collector
exists for, and the shape that used to grow without bound.

It is committed rather than described because the comment at the top of
`runtime/miko_runtime.c` used to quote a peak-RSS figure with no workload behind it.
A number whose measurement cannot be repeated is not a measurement, so the paragraph
was replaced with a table this file can regenerate.

Peak RSS, sampled every 10 ms by `tools/bench.ps1`; "off" means `MIKO_GC_NO_FREE=1`,
which is the pre-collector behaviour:

| n | collector on | collector off |
|---|---|---|
| 500 000 | 17.0 MB | 42.3 MB |
| 1 000 000 | 17.1 MB | 78.8 MB |
| 2 000 000 | 17.8 MB | 154.8 MB |
| 4 000 000 | 17.8 MB | 303.4 MB |

Read the columns against each other: with the collector off, memory roughly doubles
every time the workload doubles. With it on, memory is flat.

What it guards: `tools/bench.ps1` asserts `peak(4M) <= 2 x peak(500k)`. That is a
ratio, not a duration, so a slow or loaded machine cannot make it fail - and it is
the assertion that goes red if the collector ever stops collecting.

## Cross-language benchmarks (`benchmarks/xlang/`)

Nine programs, each measuring one thing, built in five columns: Miko (`--opt 2`),
Go, Rust (`-C opt-level=2`, **not** the release default of 3), and C by both gcc and
clang at `-O2`. One C source per benchmark, two compilers, two columns - because on
this host the same C source at the same optimisation level differed by 64% between
gcc and clang.

Run them:

```
pwsh -NoProfile -File tools/build-xlang.ps1 -RepoRoot .     # build + H0 verify
pwsh -NoProfile -File tools/floor-xlang.ps1   -RepoRoot . -Json
pwsh -NoProfile -File tools/bench-xlang.ps1   -RepoRoot . -Rounds 9
```

`-Rounds 3 -CiTier` is the CI tier: fewer rounds, and a correspondingly wider ledger
tolerance. The two tolerances are not the same number and must not become one - see
"How a row earns its place" below.

### What these numbers do not say

- **They do not say "Miko is faster than X".** The ratio depends on the shape: the
  same Miko scored 0.24x against Go on `array_walk` and 1.08x on `int_loop`. Any
  claim of the form "Miko is N times faster/slower" has to name the benchmark.
- **`array_walk` vs Go is a compiler difference, not a language one.** Go does not
  vectorise this indexed loop at this shape while clang vectorises the C and Miko
  columns. The cell carries a footnote for that reason and must not be quoted as
  "Miko is 4x faster at array traversal".
- **They do not transfer across machines.** Only ratios measured in the same
  interleaved round, on the same machine, at the same optimisation level are
  comparable. A different machine is a different conclusion.
- **They do not measure memory.** Only time. `vec_growth`'s growth cost and
  `str_build`'s unreclaimed buffer (F5) are not in this table.
- **"Same tier" is not "fair".** Go has no optimisation knob; Rust's release default
  is 3 and we use 2; gcc and clang differ by 64% on identical C. Fairness here means
  "the tier is written down and asserted", not "the two sides are equivalent".
- **They are microbenchmarks.** Nine programs covering nine language mechanisms say
  almost nothing about a real application.

### `str_build` and `str_scan`: a located defect, not a measurement error

These two are **6-8x slower than the comparators**, and that is a property of Miko
rather than of the benchmark. The mechanism has been measured both as time and as IR:

| same 72 million byte visits | time | what the IR shows |
|---|---|---|
| array `a[j]` | 19.5 ms | inline `getelementptr` + `load` |
| string `char_at(s, j)` | 130.4 ms | `call i32 @miko_char_at` - a cross-module call |

Every per-character access is a function call where C, Go and Rust inline an address
computation. Turning off gcc's vectoriser changes gcc by 59% and Miko is still 3.5x
slower than *that*, so vectorisation is not the explanation. This is tracked as
**T82** and belongs to the runtime, not to this directory.

Read the two rows as **"this is a known language-level performance defect"**, not as
"the benchmark is broken". The distinction matters: an earlier version of `loop.miko`
looked like a broken benchmark when it was actually a silent i32 wraparound, and
fixing the benchmark would have left the defect in place for users.

### How a row earns its place

A ratio is only reported for a benchmark x column pair whose median is at least **10x
that column's own startup floor**, measured in the same session. Below that the number
is mostly the loader. The floor comes from a committed `floor` program per column,
never a hard-coded constant.

The summary always prints both counts, and lists what was omitted:

```
xlang: 45/45 (bench, column) pairs passed H3 -> 45 rows carry a ratio, across 9 of 9 benchmarks
xlang: 12/45 pairs FAILED H3 -> omitted from the ratio table (listed below, not silently dropped)
       omitted: foo/miko (W/t = 3.1x < 10)
```

A table that quietly shrank would be read as "that is how big it always was".

Tolerances are per round count, because the reported median moves more between runs
when it is built from fewer samples. Measured with `tools/xlang-run-to-run.ps1` (4
sweeps per count, spread of the per-sweep median over all 45 pairs):

| rounds | run-to-run p90 | worst observed | tolerance |
|---|---|---|---|
| 3 (CI) | 30.3% | 61.9% | **65%** |
| 9 (local) | 3.0% | 5.7% | **10%** |

The tolerance is `max(1.5 x p90, worst observed)` rounded up to the next 5. The
`worst observed` term is not decoration: deriving the tolerance from the p90 alone
gave 5% at 9 rounds against a worst spread of 5.7%, which is a gate that is red by
design on one benchmark. A threshold that does not cover the worst case it has
already measured is a threshold that fails on the next run.

The within-run p90/min spread is a different quantity and was the wrong input for
this. At 3 rounds it measured *narrower* than at 9 (median 1.4% vs 10.4%), because
with three samples the 90th percentile is essentially the maximum of three while with
nine it is the eighth of nine, which has more chances to catch a slow run. Within-run
spread answers "how noisy was this run"; a tolerance has to answer "how much will
today's number differ from yesterday's".

Using the 9-round tolerance on a 3-round run would fail ordinary variance; using the
3-round tolerance on a 9-round run would hide a real regression.

### The assertions, and how they were shown to fail

Machine-independent assertions gate; absolute milliseconds only go to a ledger.

| | assertion | what it catches |
|---|---|---|
| H0 | every artifact exists, is non-empty, and runs before any timer | a binary that was never built, timed as "the fastest ever measured" |
| H1 | every implementation prints the same lines | a type or semantics difference between engines |
| H2' | 4x the work must cost >= 2.0x the time | work removed by the optimiser |
| H3 | ratio only when median >= 10x that column's floor | process startup read as throughput |
| H4 | the build used the declared optimisation level | a table about a tier nobody ships |
| - | `BELOW-RESOLUTION` | a median within three digits of the timer tick |

Each was watched failing: `tools/xlang-negative-controls.ps1` breaks one thing at a
time and requires the matching assertion to notice. Two of the nine benchmarks in this
directory were rewritten because H2' caught them measuring nothing - `int_loop` had its
`sum += i` folded into `n(n-1)/2` (4x the work, 0.90x the time), and `str_build` had a
constant payload that let the compiler delete the loop (1.05x for 4x the work).

### Two files called `str_scan`, and what each is for

There are two, and they are not interchangeable. This has already misled one
reviewer, so it is written down here.

| file | scale | what it is for |
|---|---|---|
| `benchmarks/str_scan.miko` | **20 scans, hard-coded** | the T1 relative-regression line in `tools/bench.ps1`: *time must not grow with string length*. Raising the input from 10k to 40k leaves the time flat, and that difference cancels process startup. |
| `benchmarks/xlang/str_scan.miko` | **scans and file from argv** | the cross-language ratio. Nothing is asserted unless the workload clears the floor first. |

**`benchmarks/str_scan.miko` is not a `char_at` throughput benchmark.** At 20 scans it
runs in **5.86 ms against a 5.08 ms empty program** - 1.15x, i.e. process startup. Its
400 000 `char_at` calls contribute about 0.3 ms, which is below this machine's
run-to-run noise. That is why T1 uses it for a *relative* property (flat across input
sizes) and never quotes it as a speed.

### A benchmark's scale is part of its conclusion

The same file, at different doses, is judged differently by the workload-floor
assertion (H3: a ratio is only reported when median >= 10x that column's startup
floor). Measured on this machine, `benchmarks/xlang/str_scan.miko`, Miko column:

| scans | median | W/t | H3 verdict |
|---|---|---|---|
| 20 | 4.94 ms | **1.0x** | `NO-RATIO` |
| 200 | 7.02 ms | **1.5x** | `NO-RATIO` |
| 2 000 | 34.34 ms | **7.3x** | `NO-RATIO` |
| **28 000** | **411.58 ms** | **87.3x** | **ratio reported** |

At 20 scans this benchmark would have reported a ratio that is really the difference
between four languages' process start-up. At 28 000 it reports the cost of a character
visit. **The dose is not a detail; it is the difference between a measurement and a
misreading.**

The dose was chosen by the assertion, not by taste: raise the scale until the
**worst** column clears 10x, not the average one. All five columns at the sizes in use:

| benchmark | scale | miko | go | rust | c-gcc | c-clang |
|---|---|---|---|---|---|---|
| `str_scan` | 28 000 scans | 87x | 22x | 21x | **16x** | 17x |
| `str_build` | 16 000 000 pieces | 122x | **13x** | 15x | 16x | 17x |

`str_build`'s linearity was checked separately: 16M / 32M / 64M pieces cost
577 / 1183 / 2640 ms, about 2.1x per doubling, so the work is real and grows with the
input rather than being folded away.

### When to believe this table: the measurement-validity conditions

These readings are only comparable to each other when they were taken under the
same conditions. The conditions are stated here because they are not visible in the
numbers, and a reader who does not know them will compare two things that are not
comparable.

**Required for a whole-table reading to be valid:**

| condition | why | how it is checked |
|---|---|---|
| host load **< 30%** to judge, **< 10%** to record | a reading taken on a busy machine is a reading about a different machine - not false, just not comparable | `bench-xlang.ps1` warns above 30% and `-StrictQuiet` exits 78; `-Record` refuses above 10% |
| all five columns built at their declared levels | a table about a tier nobody ships | H4, against `out/xlang/build.json` |
| every benchmark clears 10x its own start-up floor | below that the number is mostly the loader | H3 |
| one interleaved round, one machine | cross-round absolute values are not comparable; only ratios measured inside one interleaved round are | the loop structure, and H5's ordering record |

**Two load thresholds, and why they are not one number.** Recording a baseline requires
**< 10%**; judging a single run tolerates **< 30%**. A baseline is written once and
quoted for months, so it has to come from the quietest condition available; a judgement
only has to be right about today, and the tolerance already absorbs some noise.
Collapsing them into one parameter would destroy one of the two: at 10% almost every
everyday run would be refused, and at 30% the baseline would be recorded under load and
the tolerance would then be describing that load.

**Verifying the ledger is a different question from verifying the numbers.**
`-VerifyOnly` reads the ledger and checks its shape without timing anything, so it
answers "is the file readable and correctly formed" at any load. "Are the numbers still
accurate" needs a quiet host and a full sweep. Running one to answer the other means a
busy host reports "not verified", which is indistinguishable from "the ledger was never
written".
**Measured on the machine this was developed on (a developer laptop running an agent
session and a browser):**

```
9-round sweep duration:        ~4 minutes
quiet samples (<10% load):     2 of 12 over a minute
```

Those two numbers do not fit together. **A four-minute window below 10% load does not
exist on that host**, and a first baseline attempt that started at 1% load finished at
59%; its ratios deviated from two known-quiet runs by up to 11.8%, outside the
tolerance, and it was deleted rather than kept.

This is not a defect in this machine. **It is a standing constraint of doing
performance measurement anywhere a developer also works**, and it is written down so
the next person recognises the situation instead of concluding the benchmark is
unstable.

**If your host cannot hold a quiet four-minute window:**

- a **split-sweep** baseline (`tools/xlang-record-split.ps1`, one benchmark per quiet
  window) is available, and it is **only valid per benchmark**. Nine windows are nine
  conditions, so a split baseline answers "did this benchmark's ratio move" and cannot
  answer "is this benchmark slower than that one". The ledger records
  `source: split-sweep` and says so in its `scope` field.
- an authoritative whole-table baseline needs a genuinely idle machine. That is a
  different environment, not a longer run.

**What to do when the load warning fires:** do not widen the tolerance. A threshold
that grows to cover a loaded host describes a loaded host forever, and every later
quiet run then passes by default. Either wait for quiet, or accept that you measured a
busy machine and label the reading as such.


