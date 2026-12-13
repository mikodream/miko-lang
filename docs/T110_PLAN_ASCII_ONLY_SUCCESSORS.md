# T110 — Successors for `is_alpha_char` / `is_digit_char`

**Status**: proposal + the documentation half implemented. **Ruled** by the Lead; rulings recorded in §8.
**Owner**: stdlib. **Baseline**: `miko-team-stdlib`, HEAD `873a23d`.
**Artifacts**: `build-vs-llvm/Release/miko.exe` (cpp), `dist/miko.exe` (self).
**Probes**: `out/t110/` (git-ignored).

Constraints from the Lead, observed: **do not re-open `is_alpha_char`'s unit; do not propose Unicode tables before T107.** This document names T107 as a dependency and stops there.

---

## 0. Two corrections to my own T106 analysis, stated first

T106 said "letters are thousands of ranges with holes". **That was wrong**, and the error was in the direction of making letters look unaffordable when the real obstacle is different. Measured now:

| | T106 said | Measured |
|---|---|---|
| BMP letters | "thousands of ranges" | **48 973 code points in 380 contiguous ranges** |
| Astral letters | not counted | **92 055 code points in 297 ranges** |
| Total ranges for a correct letter classifier | "thousands" | **677** |
| Digits | 370 in 37 blocks of 10 (BMP) | 370 in 37 blocks — **plus 390 astral in 34 blocks**, total 760 in 71 |
| Digit blocks all exactly 10 wide? | implied yes | **no — 2 astral blocks are 20 and 50 wide** |

So a *correct* letter classifier is **677 ranges**, roughly 400–700 lines of source, in a file that is currently 700 lines. That is expensive, but it is not "thousands", and I should not have written a number I had not measured. **A bounded 677-row gap and an unbounded "thousands of holes" are different findings that lead to different decisions** — the bounded one can be closed by a generator, the unbounded one cannot.

**The conclusion does not change, but the reason does.** Letters are not unaffordable because the table is unmanageably large. They are unaffordable for now because **the table cannot be a table**: Miko has no module-scope array literal and no `vec` on the self backend (T92: 20 of 66 exports blocked, all vec), so 677 ranges means 677 hand-written `if` lines. That is a maintenance cost, not a size limit — and it is a cost that T107 changes, because with `to_string_code_point` (T107) the table can be *generated into source* by a tool rather than typed. **T107 is therefore not only the H4 dependency; it is the thing that makes a letter table mechanically producible rather than hand-typed.**

---

## 1. What the two functions are, in one sentence each

Written for a reader who will not look at the implementation.

> **`is_digit_char(code)`** — true when `code` is one of the ten ASCII digits `0`–`9` (48–57), and **only those**; it answers "would `str_to_i64` accept this character as a digit", not "is this character a digit in Unicode".

> **`is_alpha_char(code)`** — true when `code` is one of the 52 ASCII letters `A`–`Z` / `a`–`z` (65–90, 97–122), and **only those**; it is `false` for `_`, for every accented letter, and for every non-Latin script.

Both sentences name the numeric range and both say what is excluded. The second half is the part that was missing: today the doc says nothing, so `false` reads as "not a letter" when it means "not an ASCII letter".

### 1.1 The divergence that makes the `is_alpha_char` sentence urgent

I found a second definition of "is alpha" inside this project that disagrees with the stdlib's:

```miko
// compiler/lexer.miko:58-60
fn is_alpha(ch: char): bool {
    return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_';
}
```

Measured:

```
string.is_alpha_char(95)  == false    // '_' is NOT alpha to the stdlib
lexer.is_alpha('_')       == true     // '_' IS alpha to the lexer
```

Two functions named "is alpha", both ASCII-only, **different answers for `_`**. Neither is wrong for its purpose — the lexer is classifying identifier starts, where `_` belongs; the stdlib is classifying letters, where it does not. But a user who reaches for `is_alpha_char` to validate an identifier gets the *wrong answer for the lexer's question*, and nothing in either name warns them. That is the concrete harm the one-sentence contract is meant to prevent, and it is a better argument for it than any abstract appeal to clarity.

---

## 2. What a caller should use instead, today, with the code

**Three cases, three answers, and the third is the one that matters.**

### 2.1 "Is this character a digit I can parse?"

Nothing better exists, and **nothing better should** — see §3.1. The current function is correct *for this question*, because `str_to_i64` accepts exactly ASCII digits and nothing else. Measured:

```
str_to_i64("123")                 -> 123
str_to_i64("١٢٣")   (Arabic-Indic) -> error: invalid integer '١٢٣'
str_to_i64("１２３") (fullwidth)    -> error: invalid integer '１２３'
str_to_i64(" 42")                 -> 42        (leading space accepted)
str_to_i64("42 ")                 -> error     (trailing space rejected)
str_to_i64("+42") / ("-42")       -> 42 / -42
str_to_i64("1_0") / ("0x10")      -> error / error
```

So the caller's code is already right:

```miko
let cp = code_point(s, i);            // H5
if is_digit_char(cp) {
    // this character is safe to hand to a parser
}
```

**And note the trap this closes**: a `code_point`-aware caller who assumes `is_digit_char` takes the same unit as `is_space_char` is *accidentally* still correct for ASCII digits, because `code_point("5",0) == 53 == char_at("5",0)`. It only diverges for non-ASCII input, where the answer `false` is right for the parser. **The digit function's unit mismatch is benign today** — that is a measured claim, not a hopeful one, and it is the reason §3.1 refuses to change it.

### 2.2 "Is this character a letter?"

There is no correct answer available in the stdlib today. What a caller can do:

```miko
// (a) If what you mean is "can this be an identifier character",
//     use the lexer's rule explicitly rather than a classifier named alpha:
fn is_ident_start(cp: i64): bool {
    return (cp >= 65 && cp <= 90) || (cp >= 97 && cp <= 122) || cp == 95;
}

// (b) If what you mean is "is this a letter in the user's language",
//     the honest answer today is: you cannot ask this of the stdlib.
//     Check what you actually need instead - e.g. for word splitting,
//     split on White_Space and treat everything else as a word:
let parts: vec<string> = split_on_space(text);   // no such function yet either
```

**(b) is the uncomfortable part and I am not going to dress it up.** A user with a French or Japanese string who wants "is this a letter" has no library call that answers it, and `is_alpha_char` returning `false` for `é` is not a usable substitute. The successor is *named*, not built: see §3.2.

### 2.3 "I have a byte, not a code point"

The H5 lesson, restated because two of these three functions still take a byte:

```miko
let b = char_at(s, i);        // a BYTE
is_alpha_char(b)              // WRONG for multibyte text - b is a lead/continuation byte
let cp = code_point(s, i);    // the CODE POINT
is_alpha_char(cp)             // right unit for the question, but ASCII-only answer
```

Measured, so a reader can see both the wrong answer and the right-but-narrow one:

```
char_at("中", 0)                  == 228
is_alpha_char(228)                == false      // wrong unit
code_point("中", 0)               == 20013
is_alpha_char(20013)              == false      // right unit, still false
is_space_char(20013)              == false      // this one takes a code point
```

The hazard is that all three calls *compile* and all three return `bool`. There is no type-level protection and there will not be one until `char` and "code point" are distinct types — which is the T4b discussion, not this one.

---

## 3. What would make a real fix possible, named as a dependency

### 3.1 Digits: the fix is **not** Unicode digits, and the dependency is a decision about `str_to_i64`

**`is_digit_char` should stay ASCII-only on purpose, because it is coupled to `str_to_i64`.** Verified: the builtin rejects Arabic-Indic and fullwidth digits. If `is_digit_char` returned `true` for U+0665, the canonical caller

```miko
if is_digit_char(cp) { n = str_to_i64(some_substring) }
```

would enter a branch that then **throws**, and the classifier would have become a trap. A category-aware digit predicate is only meaningful alongside a parser that accepts those digits.

So the successor for digits is: **keep the behaviour, fix the sentence, and do not add a Unicode-digit classifier until a Unicode-digit parser exists.** If that parser is ever wanted, the honest shape is not `is_digit_char` widened but a pair:

- `digit_value(cp) -> i64` — the value 0–9 of a decimal digit, `-1` if none (matches `code_point`'s sentinel);
- `str_to_i64_radix` / `str_to_i64_unicode` — a parser that actually consumes them.

**That pair is a frontend/runtime item** (`str_to_i64` is a builtin, `miko_str_to_i64` in `runtime/miko_runtime.c`), and I am naming it as a dependency, not proposing to build it. And note the measured cost if it were built: 760 digit code points in **71 ranges**, of which **2 are irregular** (U+116D0..U+116E3 is 20 wide, U+1D7CE..U+1D7FF is 50) — so "all blocks are 10 wide" is false and a `cp % 10`-style shortcut would silently mis-parse two ranges.

### 3.2 Letters: the dependency is T107, and then a **generated** table

A correct letter classifier needs 677 ranges (§0). It cannot be a literal table today because Miko has no module-scope array literal and `vec` is unavailable on the shipped compiler. So:

**Dependency chain, in order:**

1. **T107 — `to_string_code_point(cp) -> string`** (registered, frontend). Needed for H4 and also the thing that lets a table be *emitted as source* by a generator instead of typed. Without it, a 677-range classifier is a hand-maintained file with 677 chances to be wrong.
2. **A `letter` table task** after T107: generate the 677 ranges from the Unicode Character Database into a Miko source file, with the generator checked in so the table is reproducible rather than trusted. That is the same discipline as the T92 depmap: generated, with a `-Check`.
3. **`is_letter(cp) -> bool` as a NEW name**, never `is_alpha_char` re-united. The Lead has ruled the unit stays; §3.3 explains why an additive name is also better on its own merits.

### 3.3 Why neither function's unit should change, stated as the trade it is

For `is_digit_char`: changing the unit would break the `str_to_i64` coupling (§3.1) and produce a classifier whose `true` leads to a throw. Strictly worse.

For `is_alpha_char`: changing the unit from byte to code point would (a) break every existing caller that passes `char_at(...)` — `examples/std_string.miko:29` does exactly that — and (b) **change no answer for any input**, because an ASCII range check gives the same result whether you feed it a byte 0x41 or a code point 0x41, and both return `false` for every multibyte character's bytes and for every non-ASCII code point. So the change costs an API break and buys **zero correctness**. That is the same conclusion T106 reached, now with the caller count measured (one in `examples/`, one in `tests/diff/351`).

**The additive shape is strictly better:** new names, old names documented as ASCII-only, nothing breaks, nothing silently changes meaning.

---

## 4. The two successors, stated as deliverables

| | `is_digit_char` | `is_alpha_char` |
|---|---|---|
| **Behaviour change** | none | none |
| **Doc change** | one sentence naming 48–57 and citing `str_to_i64` | one sentence naming 65–90/97–122, saying `_` is excluded, and naming the lexer divergence |
| **New function today** | none — nothing better is possible without a Unicode parser | none — nothing correct is possible without a table |
| **Named successor** | `digit_value(cp)` + a Unicode parser, **frontend** | `is_letter(cp)` over a **generated** table, after **T107** |
| **Blocked on** | `str_to_i64` widening (frontend) | T107, then a table-generation task |
| **Risk of the doc-only step** | low: behaviour already matches the sentence | low: behaviour already matches the sentence |

**Both land as documentation plus a test, exactly as H4 will.** The value is not new capability; it is that `false` stops being ambiguous. Given §1.1's lexer divergence, that is a real defect with a real user cost, not a style preference.

---

## 5. Calibration

**Identical before and after (regression guards, not criteria).** Every ASCII input, for both functions: `is_digit_char(53)`, `is_alpha_char(65)`, `is_alpha_char(95)`. Nothing in this proposal changes any output, so *every* row is a no-discrimination row — that is the honest statement, and it means a test for this task can only assert that the documented values are the actual values.

**Right number, wrong behaviour.** `is_digit_char(code_point("١", 0))` returns `false` — a well-typed, successful, *correct* answer to the coupled question and a *wrong* answer to the question the name suggests. The discriminating assertion is therefore not a boolean but the **pair**: `is_digit_char(cp) == false` **and** `str_to_i64("١") ` fails. One without the other proves nothing; together they pin the coupling that justifies the behaviour.

**Public API change:** none proposed. That is the point of §3.3.

---

## 6. What I will not do

- **Will not change either unit.** Lead's ruling; §3.3 gives the measured reason it would also be wrong on its own merits (an API break with zero correctness gain).
- **Will not propose Unicode tables now.** T107 first (§3.2), and even then as a *generated* table.
- **Will not widen `is_digit_char`** — §3.1: it would become a classifier whose `true` leads to a throw.
- **Will not touch `examples/std_string.miko`** even though its `is_alpha_char(char_at("5",0))` call encumbers any future unit change; §3.3 makes that moot by keeping the unit. Editing an example to enable a break I am not proposing would be work in search of a justification.
- **Will not claim the letters table is unaffordable** — I measured it at 677 ranges and T106's "thousands" was wrong. The obstacle is that it must be hand-typed until T107, which changes with T107.

---

## 7. Decisions I am least sure about

1. **Whether the doc-only step is worth a task at all.** It changes no behaviour. My argument is §1.1 — two disagreeing "is alpha" in one project, and `false` meaning two different things — but the Lead may reasonably call this documentation and fold it into the H4 task rather than tracking it separately.
2. **Whether `digit_value` is the right successor shape, or whether the whole digit question should wait for a Unicode parser that may never be wanted.** Adding `digit_value` now would be a function with no consumer — the T92 map's `consumers_external` column would show it as uncalled, which is exactly the "leaf nothing uses" case. I lean toward not adding it until a caller exists.
3. **Whether the astral plane should be in scope for the letter table at all.** 92 055 of the 140 000 letters are astral, 297 of the 677 ranges. Excluding them would cut the table by 44% and be wrong for emoji-adjacent scripts and rare CJK extensions. I do not know which way Miko should go, and it is a question for whoever owns the table task, not this one.

---

## 8. The rulings, and what was implemented

All three settled. Recorded so the next reader does not re-open them.

### Ruling 1 — the doc step is a task, and it is **not** doc-only. **Implemented.**

> "A public name that answers a narrower question than its name suggests should be documented; a private name that answers a different question should be renamed."

- **`is_alpha_char` keeps its name and behaviour.** `docs/STDLIB_API.md` now carries the one-sentence contract (§1), the underscore divergence with both numbers, and an executable `is_ident_start` recipe for the identifier question. The recipe is also **executed** by `tests/diff/354` row A5, so the documented answer cannot rot.
- **The private rename is `compiler/`-scoped, so it is not mine to make.** What I measured for whoever does it: there are **three** `is_alpha` definitions in this tree, not two —

| Location | Body | `is_alpha('_')` |
|---|---|---|
| `compiler/lexer.miko:58` | `(a-z) \|\| (A-Z) \|\| '_'` | `true` |
| `compiler/type.miko:235` | **byte-identical copy of the above** | `true` |
| `stdlib/core/string.miko:75` (`is_alpha_char`) | `(65-90) \|\| (97-122)` | `false` |

  The two compiler copies are identical, both private, both used for the same job (identifier scanning: `lexer.miko:144/147`, `type.miko:286/289`). Renaming therefore means **two files and four call sites**, and they must move together or the pair silently diverges. Suggested name, per the ruling: `is_identifier_start` — it says "identifier", which is the question both actually answer.

### Ruling 2 — `digit_value` is **not added**. Recorded as blocked-on-a-caller.

The ruling and my reason agree: it would have no consumer, and the T92 map's `consumers_external` column would show it as the "leaf nothing uses" case that the same schema exists to surface. It appears when a Unicode number parser does.

The coupling that justifies `is_digit_char`'s narrowness is now pinned by **two files that must be read as a pair**, because difftest refuses a case declaring both a positive and an error expectation (measured: *"declares both .reject and .error; exactly one expectation is allowed"*):

- `tests/diff/354` A1 — `is_digit_char(code_point("١",0)) == false`
- `tests/diff/355` — `str_to_i64("١")` must **fail at run time** (`.error` marker)

Either alone proves nothing; together they pin the relationship, which is the thing that would break if someone widened the classifier without widening the parser. **355 was verified to actually catch that**: appending a `parsed=...` line to its `.expected` produced `DIFF` on all engines, confirming that a successful parse would be announced rather than silently accepted.

### Ruling 3 — astral **is** in the table's definition, with the number stated.

> "If the scope decision is made now by omission, the table's own claim ('all letters') becomes false and nobody will revisit it."

`docs/STDLIB_API.md` now states **677 ranges including astral (92 055 of 140 000 letters in 297 of 677 ranges)** as the definition, and says that if a size budget later ships 380, that is visible in review rather than a silent narrowing. That closes the loop with T106's 13%-presented-as-Unicode lesson: the failure is not picking a smaller scope, it is picking one without saying so.

### Numbers after implementation

Unchanged, as expected for a documentation task: **66 exports, cpp 66 available / 18 pure, self 46 available / 14 pure.** The dependency map's consumer lists for `is_alpha_char`/`is_digit_char` now include `tests/diff/354`, which is the map recording a real new consumer rather than a count moving.

`difftest`: 133 pass / 2 known / 2 fail over 137 cases (the 2 are the documented T84_2 GC-layout flakes, verified stable across three runs). `stdlib-diff` 9/9. depmap `-Check` pass.
