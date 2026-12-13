# T108 — Should `lines()` return a `vec<string>` the shipped compiler cannot use?

**Status**: proposal only. No implementation.
**Owner**: stdlib. **Baseline**: `miko-team-stdlib`, HEAD `f43555b`.
**Artifacts**: `build-vs-llvm/Release/miko.exe` (cpp), `dist/miko.exe` (self, sha256 `0E151FC8…`).
**Probes**: `out/t108/` (git-ignored).

Read first: `docs/T106_PLAN_H4_H5_H7.md` §H7 (the tier-B note this answers), `docs/STDLIB_API.md` §"`split` 不吸收 `\r`" (the current recommendation), `docs/PORTABILITY_STDLIB_AUDIT.md` H7.

---

## 0. The answer

**Build option 3 — an iterator-shaped `lines` — and do not build the vec one.**

Not because two engines beat three, and not as a compromise. Because the measurements say the iterator is **better on every axis I can measure**, including ones where I expected the vec form to win: it is the only shape that works on all three engines, it is 1 ms instead of 13 097 ms for the common "read the first line" case at 200k lines, it allocates strictly less, **and it is the only one of the three whose counting semantics matches POSIX and Go**. The vec form is wrong on trailing newlines and on empty input, and those are not edge cases — a file that ends with `\n` is the normal case.

The "an API shaped by the weakest backend is a cost paid by everyone on the strongest" worry is real and it was my main doubt. It does not survive the measurements: the cost is a loop instead of one call, and the escape hatch is nine lines of caller code that I verified.

---

## 1. What was measured, and the one result that decided it

### 1.1 The three shapes, all actually built and run

I implemented all three as working code, not sketches.

| | Shape | Compiles on self? | Runs on self? |
|---|---|---|---|
| 1 | `lines(text) -> vec<string>` | **No** — `vec<string> is not available in the self-hosted backend yet … a gap rather than a boundary` (measured) | No |
| 3 | `line_at(text, at) -> LineView` (struct: `text`, `next`, `done`) | **Yes** — `success` | **Yes** — linked in the VS env and executed |

Option 3's output is byte-identical on all three engines:

```
interp                       self (compiled → linked → run)
A0|text=[a]|len=1|next=3|done=false    A0|text=[a]|len=1|next=3|done=false
A1|text=[b]|len=1|next=6|done=false    A1|text=[b]|len=1|next=6|done=false
A2|text=[c]|len=1|next=8|done=false    A2|text=[c]|len=1|next=8|done=false
A3|text=[]|len=0|next=8|done=true      A3|text=[]|len=0|next=8|done=true
```

I checked that a struct holding a **`string` field** compiles and works on self, because that is what makes the iterator viable there — `vec` is the blocked type, not strings-in-structs:

```
$ dist/miko.exe --emit-ir linestruct.miko   -> success
$ miko --run linestruct.miko                -> a|1
```

Callbacks are not an option at all: `README.md:176-183` lists 闭包 under "第一阶段暂时不要实现", and a `fn`-typed parameter does not parse. So "two-call protocol" and "struct cursor" are the only shapes available; the callback form is not on the table.

### 1.2 The decisive measurement: eager vs lazy

The vec form must read the **whole** string to produce the list. The iterator reads only what you ask for.

First, the dose-response at sizes where `clock_ms` can resolve the lazy side:

| lines | iter (one line) | vec (all lines) |
|---|---|---|
| 2 500 | 0 ms | 15 ms |
| 5 000 | 0 ms | 44 ms |
| 10 000 | 0 ms | 104 ms |
| 20 000 | 0 ms | 241 ms |
| **200 000** | **1 ms** | **13 097 ms** |

**The `0 ms` cells are below `clock_ms`'s resolution and I am not claiming them as zero work.** I checked: at 200 000 lines (a 1 MB string) the lazy path does register — **1 ms** for the first line, **4 ms** for the first ten. So the honest reading of the table is not "the iterator is free", it is **"the iterator is ~0–4 ms where the vec form is 15 ms to 13 s, and it stays proportional to the lines you actually read rather than to the file."**

The vec column is superlinear (15 → 44 → 104 → 241 for a 2× step, ratios 2.9 / 2.4 / 2.3, then 13 097 at 10× more) because each `vec_push` reallocs and the substrings accumulate. At 200 000 lines the ratio is **13 097 : 1**.

**An earlier version of this document quoted 241 ms as the headline and called the iterator "0 ms".** Both were wrong in the same direction — the `0` hid a resolution limit and the 20 000-line sample hid the growth. The corrected numbers make the same argument more strongly, which is exactly why the correction is worth recording rather than quietly fixing: I had a real effect and I overstated it by under-measuring.

The one case where the vec form wins is random access — `lines[i]` in a loop, repeatedly, out of order. That is real, and §3.3 costs it honestly.

### 1.3 The result I did not expect: the vec form is semantically wrong

This is the finding that turns the decision from a trade-off into a correction.

```
input              vec split   iter lines   Go bufio.Scanner
"a\nb\nc"             3           3              3
"a\nb\nc\n"           4           3              3     <- DISAGREE
""                    1           0              0     <- DISAGREE
"only"                1           1              1
"a\n\nb"              3           3              3
```

A `lines()` built on `split(text, "\n")` returns **4 lines for a 3-line file** whose last line ends in a newline, and **1 line for an empty file**. Those are wrong under every line-oriented convention: a trailing `\n` *terminates* the last line, it does not start a new empty one, and an empty file has no lines.

I checked this against an external oracle rather than asserting it. Go's `bufio.Scanner` — the reference implementation most likely to be copied — agrees with the **iterator** on all five cases and disagrees with `split` on exactly the two above:

```
go run main.go
"a\nb\nc"    scanner=3 splitAndTrim=3
"a\nb\nc\n"  scanner=3 splitAndTrim=3
""           scanner=0 splitAndTrim=0
"only"       scanner=1 splitAndTrim=1
"a\n\nb"     scanner=3 splitAndTrim=3
```

**So option 1 as specified would ship a function that is wrong on the most common file shape in existence** — a text file that ends with a newline. Its 2-of-3 availability is the smaller problem. Anyone who writes `lines()` on top of `split` without handling the trailing empty part gets this wrong, which is precisely why the iterator is worth having: the trailing-newline question is answered once, inside the library, instead of in every caller.

Note that this also means **the H7 documentation is subtly incomplete.** It recommends `split(text, "\r\n")`, which is correct for field extraction but yields the same phantom trailing empty line. §5 proposes the fix.

---

## 2. The three options, costed

### Option 1 — Build `lines(): vec<string>`

**Cost.** Available on 2 of 3 engines. Miko has no `vec` reflection, so the self backend refuses at codegen (measured, verbatim above). Adds an export that permanently divides the stdlib into "usable on the shipped compiler" and "not" — and per the T92 dependency map that set is already 20 of 64, all of them `vec`, so this makes it 21.

**What the user gets.** One call, `lines[i]` indexing, `len(lines)`, and `join(lines, "\n")` round-trips.

**What the user loses.** All of it on the shipped compiler. And, unless the implementer is careful about the trailing empty part, correct counting on the common case (§1.3).

**Verdict: rejected.** Not mainly because of tier B — because it would be wrong on trailing newlines unless it is not really built on `split`, at which point you have written an iterator internally anyway and are only choosing whether to also materialise it.

### Option 2 — Do not build anything; document `split(text, "\r\n")`

**Cost.** Zero. Zero new API, zero new failure modes.

**What the user gets.** The H7 recipe, which handles CRLF correctly.

**What the user loses.** The trailing-empty-line trap is not avoided — `split("a\r\nb\r\n", "\r\n")` gives 3 parts for a 2-line file. And every caller who wants to stop early pays the full eager cost (§1.2). And "how do I read a big file's first line" has no good answer at all: `split` reads everything.

**Verdict: rejected as the whole answer.** It is the correct answer *for the narrow question "what do I do today"*, and it stays in the docs. But it leaves two measured defects (phantom trailing line, eager cost) with no library-level fix, and it makes every caller rediscover the same trailing-newline bug.

### Option 3 — Iterator-shaped: `line_at(text, at) -> LineView`

```miko
struct LineView {
    text: string,   // this line, trailing \r and \n removed
    next: i64,      // byte index where the next line starts; use as `at`
    done: bool,     // true when there are no more lines
}
pub fn line_at(text: string, at: i64): LineView
```

**Cost.** The caller writes a loop:

```miko
let at: i64 = 0;
let going: bool = true;
while going {
    let v = line_at(text, at);
    if v.done { going = false; } else {
        use(v.text);
        at = v.next;
    }
}
```

That is the whole cost, and it is the honest one: **six extra lines per call site.** No allocation beyond the substrings each line already needs; no vec; works on all three engines (verified by execution, not compilation).

**What the user gets.** (a) Availability everywhere, including the shipped compiler. (b) Lazy reads — 1 ms vs 13 097 ms at 200k lines. (c) **POSIX/Go counting semantics, correct on trailing newline and empty input**, verified against `bufio.Scanner`. (d) `\r` absorption built in (it trims), so it subsumes H7's recipe rather than competing with it.

**What the user loses.** Random access. `line_at(text, at)` where `at` is a byte offset means "get the line starting at this offset" — it is O(n) from the start of the string, and there is no `lines[i]`. For repeated out-of-order indexed access, the caller either walks once and collects (§3.3) or is in the wrong shape.

**Verdict: chosen.**

### 3.3 The ergonomic counter-cost, and the escape hatch

The "an API shaped by the weakest backend taxes everyone" objection has a concrete form here: a caller who genuinely wants a materialised list must write the collection loop. I verified that this is 9 lines and works:

```miko
fn collect(text: string): vec<string> {
    let out: vec<string> = vec_new();
    let at: i64 = 0;
    let going: bool = true;
    while going {
        let v = line_at(text, at);
        if v.done { going = false; } else { vec_push(out, v.text); at = v.next; }
    }
    return out;
}
```

```
n=3
0=[a] 1=[b] 2=[c]
```

**Why that is the right split, and not a dodge.** Materialising is the *rarer* requirement and it is the one that needs `vec`, so it belongs at the call site — where the caller already knows whether their target engine has `vec`. Putting it in the library would mean the library answers a question only two engines can ask, and everyone else pays an upfront eager scan for lines they may not read. **The tax the objection predicts is real but it lands on the minority use, and it is nine lines.**

If T89 closes tier B, `collect` can move into the library as `lines_to_vec` (or `lines`) as a pure addition, with no change to `line_at`. The iterator does not have to be undone to get the vec version later; that is the property that makes it the safe choice now.

---

## 4. Calibration, in the form the Lead asked for

**Identical before and after (regression guards, not criteria).** Any input with no trailing newline, no `\r`, and a single line: `line_at("only", 0)` gives `text="only", done=true` — the same values a `split`-based implementation would give, because there is nothing for the two shapes to disagree about. These are the cells that would look like evidence and separate nothing, and they must be labelled `C` in the case, not `A`.

**Right number, wrong behaviour.** This is H7's `h7_p0_valid=true` in a new place: **`len(line_at("a\r\nb\r\n", 0).text) == 1` is *correct* while the naive implementation reads a 2-line file as 3 lines.** Every individual line looks right; only the *count* is wrong, and only for inputs that end in a newline. A case that asserted per-line content and never counted would be fully green and would prove nothing. So the case must assert the count on `"a\r\nb\r\n"` and on `""` — the two cells that separate the shapes.

**Public API change.** None to existing functions. `line_at` is additive; `split` is untouched. This is the only one of the three options with that property.

---

## 5. What this changes in the docs, and what it does not

**Changes.** `docs/STDLIB_API.md` §"`split` 不吸收 `\r`" currently says `split(text,"\r\n")` is the recommendation. That stays true for field extraction, but the H7 section should gain the trailing-empty-line caveat (§1.3) and point at `line_at` as the line-oriented answer. The H7 text also says "没有 `lines()`，且短期内不会有" — that becomes "有 `line_at`，iterator 形状，三引擎可用" once this lands.

**Does not change.** H7's core finding stands: `split` is not broken, `trim_end` absorbs `\r`, and the recipe is real. `line_at` *subsumes* the recipe rather than contradicting it — it calls `trim_end` internally. Nothing about H7's case 350 changes.

**Also worth recording:** `split` yielding a trailing empty part is not a defect in `split`. Splitting `"a\n"` on `"\n"` giving `["a",""]` is what a splitter does; the empty string after the final separator is a real field. The defect would be in anyone who builds `lines()` on it without deciding what to do about that field. That distinction is why option 1 needed care and option 3 sidesteps it: the iterator never materialises the phantom field, so it never has to decide.

---

## 6. What I will not do, and what would change my recommendation

**Will not:** ship the vec form (§2), build a callback form (closures are out of scope and `fn` parameters do not parse), or change `split` (it is correct).

**Would change my recommendation if:**
- **T89 closes tier B** → add the vec form as a pure addition on top of `line_at`. The iterator stays; nothing is undone.
- **Random access turns out to dominate real usage.** I have no measurement of stdlib consumer code doing `lines[i]` in a loop, because no `lines()` exists to be depended on. If the Lead knows of a workload that is index-heavy, that is the one argument I cannot refute from data and it would push toward shipping both.
- **Someone shows a case where the POSIX trailing-newline rule is not what Miko wants.** I am treating "matches `bufio.Scanner`" as an argument, and it is a strong one, but it is a convention rather than a law.

---

## 7. Decisions I am least sure about

1. **Whether `line_at` should trim `\r` at all, or expose it.** I have it trimming, on the grounds that H7 established `\r`-in-fields is a gotcha and `line_at` is the line-oriented function where absorbing it is unambiguous. But that makes `line_at` lossy for a caller who genuinely wants CRLF fidelity — and `split` remains the escape hatch for that. I think trimming is right; I am flagging that it is a choice with a cost.
2. **Whether the struct should carry `done` or a sentinel `next = -1`.** `done` is one extra field but makes the loop read as a loop; a `-1` sentinel matches `code_point`'s convention from H5. I chose `done` because a three-field struct is not worth optimising and `done` cannot be confused with a valid offset. The Lead may prefer consistency with `code_point`'s `-1`.
3. **The name.** `line_at` describes the mechanism (offset-based) rather than the intent (iterate lines). `next_line(text, at)` would read better at the call site but implies `at` is a line number, which it is not — it is a byte offset. I would rather have a clumsy honest name than a natural one that lies about its unit; the same reasoning as `code_point_advance` in H5.

