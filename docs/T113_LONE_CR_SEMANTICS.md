# T113 — `line_at` and a lone `\r`: the answer, and why the oracles disagree

**Status**: found while answering a review question; the fix is one documented sentence plus a case.
**Owner**: stdlib. **Baseline**: `miko-team-stdlib`, HEAD `79f0d9b`.
**Probes**: `out/t112/`.

The Lead asked: `line_at` is tested on `\n` and `\r\n`. What does it do with `"a\rb"` — a lone CR, which is a line terminator in no convention the H7 documentation names?

---

## 1. What `line_at` actually does

Measured:

```
line_at("a\rb", 0)  -> text = "a\rb"   (len 3, the whole string)
                       next = 4, done = false
line_count("a\rb")  == 1
```

**A lone `\r` is not a line boundary.** `line_at` scans for `\n` only, so `"a\rb"` is one line whose text is `"a\rb"`. Note the text retains the `\r` **in the middle** — `trim_end` only strips *trailing* whitespace, and this `\r` is not trailing.

More shapes, measured:

| Input | `line_count` | first line's text |
|---|---|---|
| `"a\rb"` | 1 | `"a\rb"` |
| `"a\r"` | 1 | `"a"` (trailing `\r` trimmed) |
| `"\r"` | 1 | `""` (one line, empty after trim) |
| `"a\r\rb"` | 1 | `"a\r\rb"` |
| `"a\rb\rc"` | 1 | `"a\rb\rc"` |
| `"a\r\nb"` | 2 | `"a"` |

So the rule is precisely: **`\n` terminates a line; `\r` is content unless it is the last thing before the `\n` or the end of the string, where `trim_end` removes it.** That is a coherent rule and it is what the implementation does. What was missing is that **it was never written down**, and a lone CR is exactly the input where a reader would guess differently.

---

## 2. The oracles disagree about lone `\r`, which is the interesting part

This is the first place in this effort where the external references I used for `line_count` **do not agree with each other**. Measured:

| Input | Miko `line_count` | Go `bufio.Scanner` | .NET `StringReader.ReadLine` |
|---|---|---|---|
| `"a\rb"` | **1** | **1** | **2** |
| `"a\r\nb"` | 2 | 2 | 2 |
| `"a\n\rb"` | 1 | 1 | **3** |
| `"a\r"` | 1 | 1 | 1 |
| `"\r"` | 1 | 1 | **0** |
| `"a\r\rb"` | 1 | 1 | **3** |
| `"a\rb\rc"` | 1 | 1 | **3** |

- **Miko matches Go on every row.**
- **.NET differs on five rows**, because `StringReader.ReadLine` treats a lone `\r` as a line terminator (an old Mac convention).

**So "the oracles agree" is false for lone CR, and my earlier eight-input table was right only because none of those eight inputs contained one.** That is a real limitation of the earlier evidence and it is worth stating: the T108 table was not wrong, but its agreement was narrower than "three oracles agree on line semantics". `Python str.splitlines()` sides with .NET (it splits on `\r` alone — I could not re-run it here, `python` resolves to the Windows Store stub, exit 9009; the Lead verified it earlier).

**Which is right? For Miko, Go's answer, and the reason is not "Go is better":**

1. `\r`-only line endings are a **pre-OS X Mac** convention, dead for two decades; `\r\n` and `\n` are what exist.
2. Miko's `split` splits on a caller-supplied separator, and `line_at` scans `\n`. Treating a bare `\r` as a boundary would make `"a\rb"` two lines while `split("a\rb","\n")` gives one — **a divergence between the two line-scanning primitives**, which is a worse outcome than either convention.
3. Go is the closest analogue in the table of references: a byte-oriented language whose `Scanner` splits on `\n` and strips one trailing `\r`. Miko is also byte-oriented.

**What I am not claiming:** that .NET is wrong. `StringReader.ReadLine` is documented to break on `\r`, `\n`, and `\r\n`; it is answering a slightly different question (it is a *reader*, parsing a stream against a spec that permits all three). The honest statement is that **line semantics are not universal**, and Miko picks the two-terminator convention and must say so.

---

## 3. What changes

### 3.1 One sentence in `STDLIB_API.md`, next to `line_at`

> **`\n` 是行终止符；`\r` 只有紧挨在 `\n` 前或字符串末尾时才被去掉（`trim_end`），单独出现的 `\r` 是内容。** 所以 `"a\rb"` 是**一行**，内容 `"a\rb"`。这与 Go 的 `bufio.Scanner` 一致；.NET 的 `StringReader.ReadLine` 会把 `\r` 当终止符（旧 Mac 约定），那是另一套取舍。

The last clause matters because a reader who checks against .NET will find a disagreement and needs to know it is a decision, not a bug.

### 3.2 The case

`tests/diff/360_h7_lone_cr_is_content.miko`, three engines, vec-free:

| Row | Asserts | Why |
|---|---|---|
| A1 | `line_count("a\rb") == 1` | the discriminating value; .NET would say 2 |
| A2 | `line_at("a\rb",0).text == "a\rb"` | the `\r` is *content*, not stripped |
| A3 | `line_count("a\r\nb") == 2` | the two-terminator case still works |
| A4 | `line_at("a\r",0).text == "a"` | trailing `\r` IS stripped — the boundary of the rule |
| A5 | `line_count("\r") == 1` and text `""` | degenerate: one empty line, not zero |
| C1 | `line_count("a\nb") == 2` | control: no `\r` at all |

**A1 and A2 are the pair that matters.** A1 alone would pass if `\r` were silently converted to `\n` and then re-joined oddly. A2 alone would pass if the `\r` were preserved but the count were still 2. Together they pin "one line, and the CR is inside it", which is the actual contract.

**A4 is the boundary that makes the rule checkable.** Without it, a reader could implement "never touch `\r`" and pass A1–A3. With it, "strip only at the end" is required.

### 3.3 What does not change

- **`line_at`'s implementation.** The measured behaviour is the intended behaviour; nothing is wrong. This is the T110 shape again — the defect was an unwritten rule, not a wrong one.
- **The H7 recipe.** `trim_end` absorbing a trailing `\r` is still true and still what `line_at` does.
- **`split`.** Untouched, and `split("a\rb","\n")` still gives one part — which is now consistent with `line_at` by construction rather than by luck.

---

## 4. The general finding worth keeping

The T108 evidence said "three oracles agree on eight inputs". **That was true and it was not the same claim as "three oracles agree on line semantics".** Eight inputs that contain no lone `\r` cannot distinguish a convention that treats `\r` as a terminator from one that does not.

That is the same shape as the calibration discipline this project uses elsewhere: **a test set chosen by the person who already knows the answer tends to omit the input that would have shown the answer was a choice.** The eight inputs came from me; I picked `\n`, `\r\n`, empty, trailing-newline, and blank-line. Lone `\r` only appeared because the Lead asked what the test did not cover — which is the argument for someone other than the author naming the missing case.

**The rule to carry:** when a behaviour is justified by external oracles, state the *input classes* the oracles were compared on, not just that they agreed. Agreement on a sample is evidence about the sample.
