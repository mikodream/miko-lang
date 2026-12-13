# T118 — Auditing my own oracle claims: what each sample did not contain

**Status**: audit of prior work. No code change.
**Owner**: stdlib.
**Baseline**: `miko-team-stdlib`, HEAD `fbb27c8`.

The Lead asked me to apply the T113 lesson to my own prior use of external oracles: **for each, state the input set and what shape it does not contain.** T113's finding was that *"three oracles agree"* was true of eight inputs and none of them contained a lone `\r`, so the agreement was a property of the sample.

I have used external oracles three times. Audited below. **One of the three found a new divergence, and one found that my own report's stated reason was wrong.** Both are recorded as findings, not as corrections to make quietly.

---

## 1. Oracle use 1 — T108's `lines()` counting rule

**The claim**: `line_count` matches POSIX / `bufio.Scanner`, and a `split`-based `lines()` is wrong on trailing newlines and empty input.

**The input set (8 inputs, verifiable from `docs/T108_PLAN_LINES_SHAPE.md:79-83`):**

```
"a\nb\nc"   "a\nb\nc\n"   ""   "only"   "a\n\nb"
"a\r\nb\r\nc"   "a\r\nb\r\nc\r\n"   "\n"
```

**What shape it does not contain:**

| Absent shape | Does it matter? | Measured |
|---|---|---|
| lone `\r` | **yes** | Miko 1 / Go 1 / .NET 2 — found in T113 |
| mixed endings in one string | no | `"a\nb\r\nc\rd"` → Miko 3, Go 3. Agree. |
| `\r` at the very start | no | `"\ra\nb"` → Miko 2, Go 2. Agree. |
| multibyte content between newlines | no | `"中\n文"` → Miko 2, Go 2. Agree. |
| `\r\n\r\n` (blank CRLF line at end) | no | Miko 2, Go 2. Agree. |
| **a line longer than Go's 64 KB token limit** | **yes, but inverted** | see below |
| NUL bytes / binary content | untested | — |
| lines with no terminator at all in a huge string | covered by "only" | — |

### 1.1 The new divergence: Go's 64 KB token limit

`bufio.Scanner` fails silently on a token larger than its buffer (64 KB default). Measured on a single 70 000-character line:

```
Go bufio.Scanner  -> 0 lines   (Scan() returns false, Err() is ErrTooLong)
Miko line_count   -> 1 line
```

**Here Miko is right and the oracle is wrong**, and the failure mode is the dangerous one: `Scanner` returns **0**, not an error, unless the caller checks `Err()`. So a naive "count lines with a Scanner" comparison would report that Miko disagrees when in fact Go gave up.

**This does not change the T108 decision** — no input in the decision was 64 KB — but it is a second case where the oracle's answer is a property of the oracle's configuration. A 64 KB line is entirely ordinary in minified JSON, a CSV export, or a log line.

**What I would state now**: `line_count` agrees with `bufio.Scanner` **for inputs whose longest line is under 64 KB**. Above that, Go's Scanner is not an oracle at all.

### 1.2 The honest summary of oracle use 1

Two of eight input *classes* that mattered were missing, and both were found only after the fact — one by the Lead asking what the test did not cover, one by me auditing now. The agreement was **narrower than it was presented**, and the presentation did not name its scope.

---

## 2. Oracle use 2 — T110's Unicode statistics

**The claim**: 48 973 BMP letters in 380 ranges, 92 055 astral in 297, 370+390 digits, "not thousands of ranges".

**The oracle was .NET's `System.Globalization.CharUnicodeInfo`.** What was never stated: **which Unicode version**, and why .NET is an acceptable substitute for the Unicode Character Database.

**The input set**: every code point in `0..0x10FFFF` except surrogates — **that part is complete**, unlike the other two uses. No code point was skipped.

**What shape it does not contain**: **any code point assigned after .NET's data version.** Measured:

```
.NET runtime 10.0.16
U+10570  Vithkuqi (Unicode 14.0)  -> UppercaseLetter
U+1E4D0  Nag Mundari (15.0)       -> OtherLetter
U+16D40  Kirat Rai (16.0)         -> ModifierLetter
U+1E5D0  Ol Onal (16.0)           -> OtherLetter
```

So this runtime carries Unicode 16.0 data, and **the T110 numbers are correct for 16.0** — but my document said "the Unicode Character Database" and cited .NET without pinning the version. A reader in two years, on a different runtime, would get different counts from the same script and conclude the numbers were wrong.

**The general defect, stated**: `.NET`'s `CharUnicodeInfo` is **the platform's** Unicode version, not the project's pin. Any table generated from it inherits .NET's update cadence silently. The T112 specification already says the generator's input must be `UnicodeData.txt` + `DerivedCoreProperties.txt` with the version in the generated file's header — **that requirement is the fix for this gap**, and it came from knowing the UCD is versioned rather than from this audit. But T110's statistics were taken from the wrong kind of source for a citable number.

**What I would state now**: the counts are **for Unicode 16.0 as implemented by .NET 10.0.16**, and a generator against a different UCD release will produce a different table with the same shape.

---

## 3. Oracle use 3 — T116's corpus scan

**The claim**: *"a grep for the shape in `tests/diff` found exactly one file — 360, mine — so it was never covered."*

**The input set**: `tests/diff/**/*.miko`, after stripping `//` comments.

**What shape it does not contain** — and here I have to report that **my stated reason was wrong**:

| What my grep missed | Reality |
|---|---|
| field names other than `.value`/`.found`/`.text`/`.keys` | I listed four names. A correct audit is *any* `.<ident>`. |
| `tests/stdlib`, `examples`, `packages` | I never scanned them. |
| index access on a call result, `f()[0]` | not covered by the pattern |
| nested calls, `f(g()).x` | not covered by the pattern |

Re-ran with a correct pattern (`\<call>\s*\.\s*<ident>`, any field name, all four trees):

```
tests/diff     hits=0
tests/stdlib   hits=0
examples       hits=0
packages       hits=0
```

**Zero, not one.** So the claim "exactly one file, mine" was wrong about *why*: the one file was 360 **before** I applied the `let` workaround. After the workaround, the corpus contains **zero** instances — because the only one ever written was mine, and I removed it in the same commit that reported the defect.

**The conclusion survives and gets stronger**: the shape is genuinely uncovered. But my report said "a grep found exactly one file" as evidence for "it was never covered", and the more accurate statement is:

> The shape appears **zero** times in the corpus. The only instance ever written was in the test I wrote to report the defect, and the workaround removed it. So the defect is not merely uncovered — **there is no surviving example of it anywhere in the project**, which is why nothing caught it.

That is a different and stronger finding than the one I wrote, and the difference is exactly the audit's point.

---

## 4. What the audit says about the rule

**Three oracle uses. All three had a scope that was not stated. Two had a gap that mattered.**

| Use | Scope gap | Changed a conclusion? |
|---|---|---|
| T108 lines | lone `\r`; >64 KB lines | No — the decision holds, but by a narrower margin than stated |
| T110 Unicode | which UCD version | No — numbers right for 16.0, wrongly unattributed |
| T116 grep | field names, trees, shapes | **Yes** — my stated evidence for "uncovered" was incorrect in its reasoning |

**None of the three conclusions was wrong.** Two of the three *arguments* were.

That is the sharper version of the lesson, and it is worth writing down as a rule for the next oracle I use:

> **An oracle claim has three parts: the oracle, the input set, and what the input set excludes. Stating two of three is a preference, not evidence.**

T108 stated the oracle and the inputs, and did not state exclusions. T110 stated the oracle and the inputs, and named the source in a way that hid the version. T116 stated the inputs and the result, and got the pattern wrong.

**And the operational rule**: when an oracle agrees, ask **what input would make it disagree** and test that one. For T108 the answer was "an input with a bare `\r`" — which nobody asked until the Lead did. For T116 it was "a field name I did not list", which I could have found by not listing field names at all.

---

## 5. What I am not claiming

- **That the T108 decision should be revisited.** The counting rule is right, matches POSIX and Go, and the 64 KB case is where Miko is *better* than the oracle. The decision stands; only the claim's scope narrows.
- **That T110's numbers should be regenerated.** They are correct for a real, current Unicode version. What changes is that the version must be named, and the generator (T112) already requires it.
- **That the audit found a fourth oracle use.** Three is the full set: T108, T110, T116. The T92 dependency map used the compiler's own IR (not external), and T112's measurements used the Miko compiler (also not external).
