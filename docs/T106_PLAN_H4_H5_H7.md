# T106 — H4 / H5 / H7: three defects, three answers, and one that is not a defect

**Status**: proposal only. No implementation.
**Owner**: stdlib. **Baseline**: `miko-team-stdlib`, HEAD `c17ad8f`.
**Artifacts**: `build-vs-llvm/Release/miko.exe` (cpp, sha256 `984D2D4E…`), `dist/miko.exe` (self, sha256 `0E151FC8…`).
**Probes**: `out/t106/` (git-ignored, not deliverables).

Sources read: `docs/PORTABILITY_STDLIB_AUDIT.md` (H4 §3, H5 §3, H7 §3), `stdlib/core/string.miko`, `docs/STDLIB_API.md`, and `docs/T_PAD_WIDTH_PLAN.md` / `T_H3_SPACE_SET_PLAN.md` for the precedent the Lead cited.

---

## 0. Answer to the question I was told not to dodge

**`upper` on non-ASCII should stay byte-oriented, and the fix is to stop calling it `upper`.**

The honest three options and what each costs, with the measurements that decide between them:

| Option | Cost, measured | What the user gets | Verdict |
|---|---|---|---|
| **Full Unicode case mapping** | **1163 non-ASCII uppercase mappings in the BMP**, expressible as **672 constant-delta ranges** (measured, §3.1). Needs a table shipped as data. | Correct `upper("é") == "É"` for all of BMP. | **Rejected** — see below. |
| **ASCII-only, but honest** | Rename/narrow the contract; add a checked variant that refuses non-ASCII. Zero tables. | `upper` documented as ASCII-only; a caller who hands it `é` finds out instead of silently getting `é` back. | **Chosen.** |
| **Give the user the tool, leave classification** | `lines()` (vec, so self-dead) + expose the code-point decoder. | The primitive to build correct case mapping *outside* stdlib. | **Partially chosen** — decoder yes, `lines()` per §4. |

**Why not full Unicode, stated as cost and not as taste.** The table is 672 ranges. Miko has no array-initialiser at module scope and no closures, so 672 ranges means either 672 `if` statements or a `vec` — and **`vec` is unusable on the self backend** (T92 F2 measured 20/62 exports blocked, all by vec tier B). So the "make it correct" option would ship a table that the shipped compiler cannot compile. That is not a costing detail; it is disqualifying until tier B lands.

**And the deeper reason, which is not about cost at all.** `to_string_char(code)` is a **byte** operation, domain 0..255, verified:

```
$ miko --run  out/t106/tsc.miko
t_ascii_65=A
t_233_len=1               <- to_string_char(233) produces ONE byte
t_233_ok=<0xE9 raw>
$ miko --run  out/t106/tsc2.miko
error: to_string_char code out of range     <- 20013 (U+4E2D) is refused
```

`upper`'s body is `out + to_string_char(code - 32)`. So **`upper` is structurally incapable of emitting any code point above 255**, regardless of what table you give it. Building `É` (U+00C9) requires emitting `C3 89`; `to_string_char(0xC9)` emits the single byte `0xC9`, which is **invalid UTF-8**.

I verified the byte-level route works, which is what makes the narrow option real rather than a shrug:

```
$ miko --run out/t106/build_up.miko
built_len=2
built_cp=1
built_valid=true
built_hex_is_C389=true     <- C3 A9 -> C3 89, valid UTF-8, built from two to_string_char calls
```

So the capability exists. What does not exist is a *table*, and what cannot exist without a compiler change is `to_string_char` accepting a code point.

**Therefore: H4 is a naming/contract defect, not a missing-tables defect.** `upper("é") == "é"` is exactly what an ASCII case mapper should do; the defect is that the name promises more. This is the same shape as H3's `is_space_char` — where the fix was a *unit* change — except here the honest fix is the opposite: **narrow the promise instead of widening the unit**, because widening the unit is impossible below 256 and unaffordable above it.

> **What the user loses:** `upper("é")` will still return `é`. They gain a compiler-checked or documented boundary instead of a silent no-op. That is a smaller gain than correctness and I am not going to dress it up: this proposal does not make Miko uppercase French correctly. It makes Miko *stop lying* about whether it does.

---

## 1. Are they one task or three? — **Three**, with evidence

The Lead's read is right, and the measurements sharpen why.

| | What kind of thing is wrong | Evidence that it is a different kind |
|---|---|---|
| **H4** | **Transform** semantics: a function that maps input to output produces the wrong *output* for non-ASCII. | Pure function of one argument. No unit confusion: `upper` takes a string and returns a string. The wrongness is "what it computes". |
| **H5** | **Classification argument unit**: the function is fine; the caller cannot supply a code point because `char_at` yields a byte. | Same defect family as H3 (`is_space_char` byte→codepoint), and the source **already says so** — see §2.2. |
| **H7** | **Missing function**: `split` behaves as specified. Nothing is wrong. | Measured: `split("a\nb","\n")[0] == "a"` is **true** (LF input). The defect only appears for CRLF input, and it is not `split`'s job. |

**They must not be merged**, and the reason is the one `GLOBAL_QUEUE.md` discipline 68 gives: a task carrying two verdicts lets one red name the wrong thing. H4's fix is a contract change; H5's is a signature/unit decision; H7's is an addition. If they shared a task, "H4/H5/H7 is green" would be three unrelated claims wearing one word.

**Are any prerequisites of each other?** No, and this is measurable rather than asserted:

- H4 does **not** need H5. `upper` walks bytes with `char_at` and only *modifies* the ASCII range; a code-point-aware `is_alpha_char` would not change one byte of its output. (H4 needs the *decoder*, which already exists privately — §3.1 — not the *classifier*.)
- H5 does **not** need H4. Classification touches no transform.
- H7 needs neither. It needs `vec`, which is the tier-B boundary and is unrelated to both.

**Proposed order: H7 → H5 → H4.** Rationale below the fold in §5. Short version: H7 is smallest and is a documented non-fix; H5 has an existing decided precedent (H3) so it is mostly a signature change; H4 is the one with a real product decision in it and should land last, when the other two have established the vocabulary.

---

## 2. H7 — `split` leaves `\r`, and the fix is a function that already exists in pieces

### 2.1 The measurement, and the positive control that reframes it

```
$ miko --run out/t106/h7.miko
h7_nparts=2
h7_p0_len=2                          <- "a\r"
h7_p0_eq_a=false
h7_p1_len=1
h7_p0_valid=true                     <- valid UTF-8, just not what you wanted
h7_lf_only_p0_len=1                  <- POSITIVE CONTROL: LF input is correct
h7_lf_only_p0_eq_a=true              <- true
h7_split_crlf_n=3
h7_split_crlf_p0_len=1               <- splitting ON "\r\n" also works
```

The two control rows decide the shape of this entry. `split` is **correct** for LF input and **correct** when told the real separator. It is not broken. What is missing is that a Windows file's `\n`-split leaves `\r`, and nothing absorbs it.

### 2.2 The surprising part: `trim_end` already absorbs it

```
$ miko --run out/t106/h7trim.miko
raw_p0_len=2
trimmed_p0_len=1
trimmed_p0_eq_a=true
```

`trim_end(p[0]) == "a"`. So the composition `split` + `trim_end` **already solves the user's problem today**, with zero new code. That changes what the honest recommendation is, and it is why I am not proposing `lines()` as the primary fix:

- **`lines()` would be vec-returning, therefore unusable on the self backend.** T92 measured that every vec-returning export is blocked by tier B; `lines(): vec<string>` would join that set. Shipping a convenience function that the shipped compiler cannot compile is worse than not shipping it.
- **The defect is a documentation gap plus a discoverability gap.** The audit says it plainly: *"这不是 `split` 的错…而 `stdlib` 没有 `lines()` 来吸收它"*. But `trim_end` **is** the absorber, and nothing says so.

**H7 as proposed:** document in `STDLIB_API.md` and in `split`'s own comment that `split` does not absorb `\r`, and that `trim_end` is the intended absorber, with the measured row above as the evidence. Add `tests/diff/350` asserting `trim_end(split("a\r\nb","\n")[0]) == "a"` so the documented recipe cannot silently stop working.

**What the user loses:** nothing, and that is the point — they gain a recipe rather than a function. **What they do not get:** a one-call `lines()`. I am recommending against it *only* because of tier B; if the Lead wants it anyway, it belongs to the task that closes tier B, not this one.

### 2.3 The calibration answers H3 demanded

1. **An expression identical before and after:** `split("a\nb","\n")[0] == "a"` → `true` today, `true` after. **This is the cell with no discriminating power**, and it would be the loudest-looking test — exactly H3's `pad_start("a",6,"中")` trap in a new place. It goes in the case file **labelled as a control, not as evidence**.
2. **The `len_is_width` equivalent (a cell whose number is right while the behaviour is wrong):** `h7_p0_valid=true`. The part is valid UTF-8 — the *validity* checks all pass while the *value* is wrong. Any case that asserts only `is_valid_utf8` on the parts would be green and would prove nothing. This is the sharper guard and `350` asserts the `==` instead.
3. **Public API change:** none. `split` is untouched. This is the weakest of the three and should be sequenced accordingly.

---

## 3. H5 — classification takes a byte; the module already contains the fix and the admission

### 3.1 The decoder exists, privately, and it is correct

This is the finding that changes H5's size. `string.miko` already contains a working code-point decoder, built for H3:

```
fn byte_at(text, index)          line 231   private
fn is_continuation_byte(one)     line 235   private
fn sequence_length(one)          line 244   private
fn code_point_step(text, start)  line 264   private
fn code_point_at(text, start, step) line 283  private
fn code_point_count(text)        line 425   private
fn take_code_points(text, units) line 438   private
```

**All seven are private.** I exposed two in a shadow copy and measured that the machinery decodes correctly:

```
$ miko --run out/t106/shadow/prog/cp.miko     # shadow copy, code_point_at/step made pub
cp_zhong=20013          <- U+4E2D correct
cp_e_acute=233          <- U+00E9 correct
cp_A=65
cp_smile=128512         <- U+1F600 correct (4-byte)
cp_alpha_zhong=false    <- still false: see 3.3
```

So H5 is **not** "write a UTF-8 decoder". It is "expose the one that works". That is a very different task and it is why H5 can precede H4.

### 3.2 The source already names H5 as a deferred unit change

`stdlib/core/string.miko:65-70`, verbatim:

> `// NOTE the difference in unit from is_space_char above, which takes a code point since`
> `// H3. is_digit_char and is_alpha_char still take a BYTE value in 0..255, so they accept`
> `// char_at(...) directly. That inconsistency is deliberate and temporary: making these`
> `// code-point aware is H5, a separate task, and changing their unit here would put two`
> `// unrelated semantic changes under one defect name.`

**This is the strongest possible evidence that H5 and H3 are separate tasks** — the previous author wrote the separation down for exactly the reason discipline 68 gives. It also means H5 is a **decided** task: the unit change is already ruled, only unimplemented.

### 3.3 Measured current behaviour

```
h5_alpha_cp_at_zhong=false    <- char_at("\xE4\xB8\xAD",0) is byte 0xE4, not a letter
h5_alpha_byte_e4=false
h5_alpha_A=true
h5_digit_7=true
```

The audit's second layer is confirmed and is the part I got wrong in T20: `is_alpha_char` takes `i64`, callers pass `char`, and `char → i64` **implicit promotion exists** (`docs/TYPE_RULES.md`). So a "no ch→i64 builtin" claim is true but irrelevant — classification is reachable with the raw code value and nothing forces `to_string_char`.

### 3.4 What H5 can honestly deliver, and the honest limit

Making the classifiers **code-point aware** (accept U+0020..) needs a Letter/Number predicate above ASCII, which is **data**:

- **Digits are affordable.** Measured: 370 `DecimalDigitNumber` code points in the BMP, in **37 contiguous blocks of exactly 10**. That is a 37-row table (or 37 range checks) — a stdlib can carry it.
- **Letters are not.** Letter categories are thousands of ranges with holes. Guessing ranges produces a *classifier that looks Unicode-aware and is wrong*, which is worse than a byte classifier that is honestly narrow.

**H5 as proposed, in two halves:**

1. **Expose the decoder** (`code_point_at`, `code_point_step` → `pub`). This is the tool the Lead asked about, it needs no tables, and it makes correct classification *possible* for callers.
2. **Do not silently re-unit `is_alpha_char`.** `is_alpha_char(0xE9)` returning `false` is *wrong* (é is `LowercaseLetter`, verified) and a code-point change would leave it wrong while making it look fixed. The honest moves are (a) rename to `is_ascii_alpha_char` / `is_ascii_digit_char` — **but see the API-break note below** — or (b) keep the names, document ASCII-only, and ship a separate `is_ascii_*` pair. I recommend **(b)**: add `is_ascii_alpha_char` / `is_ascii_digit_char`, deprecate the vague names in docs, and leave the existing pair's behaviour untouched so nothing silently changes meaning under existing callers.

> **If any of this changes a public signature, that is the headline, not a footnote** — the Lead's rule, and it applies here: `is_space_char`'s H3 unit change broke `is_space_char(char_at(s,i))` for existing callers. **The same break would happen to `is_alpha_char`.** That is the single strongest argument for the additive (b) route over the in-place re-unit: an in-place change silently breaks every existing caller of `is_alpha_char(char_at(...))`, and unlike H3 there is no correctness gain to trade for it (see 3.4: é stays `false` either way).

### 3.4a **The interface question the Lead asked, answered and measured**

The Lead's objection is correct and I verified it rather than argued it. Exposing the private pair unchanged makes a caller write two calls for one code point, and the second argument is a *byte length* the caller must have obtained elsewhere:

```
$ miko --run out/t106/h5shadow/prog/awkward.miko     # code_point_at/step made pub
step=3
cp=20013
next_index=3
```

That is a public function whose interface assumes its caller already called a private one. **Decision: expose a tidier entry point as well, and keep the pair private.**

```miko
// Proposed: one call, no `step` argument, out-of-range returns -1.
pub fn code_point(text: string, at: i64): i64 {
    if at < 0 || at >= len(text) {
        return -1;
    }
    return code_point_at(text, at, code_point_step(text, at));
}
```

Measured on a shadow copy:

```
cp0=20013            <- 中, correct
cp3=120              <- 'x', correct (byte index 3 is the next character's start)
cp_out_of_range=-1   <- 99 refused, no crash
cp_neg=-1            <- -1 refused
cp_e=233             <- é, correct
```

**Why this and not the pair:**
- **One call, one argument the caller can reason about** (`at` is a byte index, the same unit as `char_at` — so it composes with the API users already know).
- **`-1` for out-of-range** matches `utf8_char_count`'s existing sentinel for "no valid answer", so the module has one convention not two.
- **It is additive.** `trim_start`/`trim_end` keep using the private pair (lines 83-84, 105), so no existing caller changes and there is no H3-style break.
- **It is vec-free** (`len` + `char_at` only) — verified: `dist/miko.exe --emit-ir` on a probe using it returns `success`. So unlike a `lines()`, this one is usable on the shipped compiler.

**The `step` pair stays private** deliberately: exposing it would publish a two-call protocol whose intermediate value has no meaning outside the walk, and the only caller that wants it is `trim`'s forward scan, which lives in this module. If a future caller genuinely needs to walk with byte-level control, that is a `code_point_advance(text, at) -> i64` (returns the next index), not a re-export of `code_point_step`.

### 3.5 The calibration answers

1. **Identical before and after:** every ASCII input. `is_digit_char(55) == true`, `is_alpha_char(65) == true` — unchanged by any of these options. A case built only on ASCII would be a green test that measures nothing, which is why `351` is built on `é` and `中` specifically.
2. **The number-right/behaviour-wrong cell:** **`is_alpha_char(0xE9) == false` is the H5 analogue of `len_is_width`.** The call *succeeds*, returns a *well-typed* `false`, and is wrong. There is no error, no length off by one — just a plausible boolean. If the plan only asserted "`is_alpha_char` still compiles for ASCII", this defect would survive the fix.
3. **Public API change:** **yes if in-place, no if additive.** Proposed additive.

---

## 4. H4 — the option space, costed

### 4.1 What full correctness would cost (measured, not estimated)

```
BMP code points whose UPPERCASE differs from themselves : 1189  (1163 non-ASCII)
BMP code points whose LOWERCASE differs                 : 1172  (1146 non-ASCII)
non-ASCII uppercase, as constant-delta ranges           : 672 rows
```

Largest ranges, i.e. what a table buys cheaply:

```
U+AB70..U+ABBF  delta -38864  (80 cps)      U+0430..U+044F  delta -32  (32 cps)
U+2C30..U+2C5F  delta    -48  (48 cps)      U+FF41..U+FF5A  delta -32  (26 cps)
U+10D0..U+10FA  delta  +3008  (43 cps)      U+00E0..U+00F6  delta -32  (23 cps)
```

672 rows is not an absurd table. It is nonetheless unshippable for three independent reasons:

1. **No module-scope array literal** — 672 rows means 672 `if`s or a `vec`.
2. **`vec` is dead on self** (tier B) — a table built on vec makes `upper` self-unavailable, converting a documented narrowness into a capability regression.
3. **`to_string_char` cannot emit >255** — even with a perfect table, `upper` cannot produce `É` from U+00C9. §0 verified this.

Point 3 is the decisive one and it is *not* about cost: **no table makes `upper` correct while its output primitive is byte-only.**

### 4.2 What the near-fix would cover, and why I am not proposing it as "the fix"

There is a tempting middle: for 2-byte UTF-8, `é (C3 A9) → É (C3 89)` is lead-byte-unchanged, trailing-byte `-0x20`. I measured exactly how far that reaches:

```
2-byte range U+0080..U+07FF, code points WITH an uppercase mapping: 468
  covered by "lead same, trail -0x20"                              :  61   (13%)
  NOT covered                                                      : 407
```

The 61 are four blocks: `U+00E0..U+00F6`, `U+00F8..U+00FE`, `U+03B1..U+03BF`, `U+0430..U+043F`.

**This is the T87 trap in its purest form.** A rule that handles `é`, `à`, `ö`, Greek and Cyrillic lowercase would pass every test an author would naturally write, and silently miss `ÿ → Ÿ` (lead byte *changes*, `C3 BF → C5 B8`), `µ → Μ`, and all 407 others. **13% coverage presented as "upper now handles Unicode" is worse than 0% presented as "upper is ASCII-only."** I am recording it because it is the option a future implementer will reach for, and I want the 61/468 measured in the record before they do.

### 4.3 The proposal

**`upper`/`lower` keep their current behaviour and stop implying more.**

- Document both as **ASCII-only** in `STDLIB_API.md` with the measured table (`upper("é") == "é"`, `len(upper("ß")) == 2`).
- Add `is_ascii_upper_boundary`-style clarity in the comment: state that the range test is *correct* — measured, `upper` on `[ \ ] ^ _ ` {` and `@` all return the input unchanged (no off-by-one).
- The real defect is the **name**, and the minimal honest fix is a documented contract plus a refusal path if one is wanted later. A `upper_checked` that errors on non-ASCII bytes would need an error channel, and **pure Miko has none** (`STDLIB_API.md`: "不在 `trim` 里抛错（纯 Miko 无错误通道）"). So even the checked variant is not available today. **That is a finding, not a preference.**

### 4.4 The calibration answers

1. **Identical before and after:** `upper("abc") == "ABC"` — and every ASCII case. This is **the H4 `pad_start("a",6,"中")`**: the loudest and weakest test. `352` uses it as the ASCII control row only.
2. **The number-right/behaviour-wrong cell:** **`utf8_char_count(upper("é")) == 1`.** The count is *correct* (one code point in, one out) while the transform did nothing. Any case asserting only lengths or validity would be green. The discriminating row is `upper("é") == "É"`, which fails today and will **still fail** after this proposal — so it must be written as a **documented-expectation** case (`.expected` recording `é`), not as a TODO.
3. **Public API change:** none if documented-only. This is the least invasive of the three and the least valuable, which is why it goes last.

---

## 5. Order, and what each step is worth

| Step | Task | Kind | New cases | Risk | Worth |
|---|---|---|---|---|---|
| 1 | **H7** — document `trim_end` as the CR absorber | docs + 1 case | `350` | none (no code) | Removes a guaranteed Windows-file gotcha with zero new API |
| 2 | **H5** — expose the decoder, add `is_ascii_*` | additive API | `351` | low (additive only) | Makes correct classification *possible*; leaves a misnamed pair documented |
| 3 | **H4** — document ASCII-only | docs + 1 case | `352` | none (no code) | Stops `upper` lying; does **not** make it correct |

**Total code change if the Lead accepts all three as proposed: roughly 4 lines** (two `pub` keywords, two new one-line wrappers). That is the honest size, and it is small because I am *not* proposing to make any of the three "correct" — I am proposing to make three silent behaviours explicit and give the user the primitive that was already there. **If the Lead wants `upper("é") == "É"` or `is_alpha_char(0xE9) == true`, neither is reachable in stdlib alone**, and both need the same upstream item:

### The one thing that needs routing (not mine to build)

**`to_string_char` accepting a code point and emitting UTF-8** would unblock real H4 correctness. It is a builtin in `runtime/miko_runtime.c` (`miko_to_string_char`) with a documented 0..255 domain guarded by `tests/diff/36`/`37`. Widening it is a **runtime/frontend + spec decision**, and per the Lead's instruction I stop here and report it rather than build it:

- it changes a documented builtin domain (a public contract),
- `tests/diff/36_to_string_char_range` and `37_to_string_char_negative` currently assert the 0..255 refusal, so they would have to be rewritten deliberately rather than quietly,
- and it wants a new builtin (`to_string_code_point`) more than a widened one, because `char` is a byte in Miko's type system (T4b) and widening `to_string_char` would make `char` and "code point" the same thing — which they are not.

**Recommendation:** file `to_string_code_point(cp: i64) -> string` as a frontend/runtime item. With it, H4's full table becomes *possible*; without it, no amount of stdlib work gets there. This is the single load-bearing upstream dependency behind H4 and it should be in the queue before anyone schedules the tables.

---

## 6. Negative controls for the three cases

Per `GLOBAL_QUEUE.md` §4, each case must be able to go red.

| Case | Control | Must be able to go red by |
|---|---|---|
| `350_h7_split_cr_absorbed` | `split("a\nb","\n")[0]=="a"` (LF, no `\r`) | changing `trim_end`'s space set to exclude `\r` |
| `351_h5_classify_units` | `is_digit_char(55)==true` (ASCII) | re-uniting `is_alpha_char` in place and breaking `char_at` callers |
| `352_h4_upper_ascii_only` | `upper("abc")=="ABC"` | *only* if someone widens `upper` and the documented rows go stale → **`UNEXPECTED-PASS`**, which is the correct red for "our statement of fact expired" |

`352` is deliberately a **documented-expectation** case (asserting today's ASCII-only output), so it goes red from the *other* direction: if a future fix makes `upper("é")` return `É`, `352` fails as `UNEXPECTED-PASS` and announces that the documentation needs updating. That is the mechanism `STDLIB_API.md` §8 already uses for capability boundaries, and it is why this case is worth having even though it asserts a non-ideal behaviour.

---

## 7. What I will not do

- **I will not implement any of the three.** This step is the proposal.
- **I will not merge H4/H5/H7 into one task** — §1 gives the evidence that they are three mechanisms, and discipline 68 is why.
- **I will not ship the 61/468 near-fix as "Unicode support"** — §4.2 measures why that is 13% coverage wearing a correct-looking badge.
- **I will not change `is_alpha_char`'s unit in place.** It silently breaks `is_alpha_char(char_at(...))` callers (the H3 break, repeated) and, per §3.4, buys **no correctness** — `é` stays `false` either way. An API break with no gain is the worst trade available.
- **I will not propose `lines()` as the H7 fix** because it returns `vec<string>` and is therefore unusable on the self backend; `trim_end` already absorbs `\r` and is the honest answer.
- **I will not touch `to_string_char`** (§5) — it is a documented builtin domain guarded by two cases, and it belongs to runtime/frontend.
- **I will not edit `tools/`** beyond `stdlib-depmap.ps1`, which this task does not need.

---

## 8. Decisions I am least sure about

1. **Whether H4 deserves a task at all.** Its proposed deliverable is two paragraphs and a case that asserts today's behaviour. The Lead may reasonably rule that this is documentation, not a defect, and close it — in which case the finding worth keeping is §4.2's 61/468 and the `to_string_char` blocker. I am proposing it as a task because the *name* currently promises something false, and a false name is a defect that costs users time.
2. **`is_ascii_*` naming vs in-place re-unit.** I recommend additive, but if the Lead's position is that a documented-ASCII `is_alpha_char` is itself the defect, then only an in-place change fixes it — and it would break callers for no measured correctness gain. I would want that ruled explicitly rather than inferred from "make it correct".
3. **Whether the digit table (37 blocks) is worth carrying.** `is_digit_char` genuinely could become Unicode-correct cheaply. I left it out because a *half*-Unicode classifier pair (`is_digit_char` correct, `is_alpha_char` ASCII) is a new inconsistency, and this proposal is already arguing that mixed units inside one module are a cost. If the Lead wants digits correct, it should be a fourth task with its own name, not a rider on H5.
