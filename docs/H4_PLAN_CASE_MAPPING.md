# H4 — Unicode case mapping for `upper` / `lower` (plan)

**Status**: approved (option A) and implemented. Verification record in §9.
**Owner**: stdlib. **Baseline**: `miko-team-stdlib` HEAD `a71ca5a` (the working tree also carries the Lead's
uncommitted `docs/GLOBAL_QUEUE.md` and `tools/fixedpoint-ledger.json`; I have not touched either).
**Probes**: `out/h4/` (git-ignored).

---

## 0. The decision

**`upper(s)` and `lower(s)` become Unicode simple case mapping over code points, and two public
per-code-point helpers `to_upper(cp: i64): i64` / `to_lower(cp: i64): i64` are added.**

T106's three blockers are gone, each by measurement on this tree (§1). T107's
`to_string_code_point(cp)` is the missing output primitive; T112's chunked function-local arrays
show a table compiles on both engines; .NET 10's `Rune.ToUpperInvariant` / `Rune.ToLowerInvariant`
supplies a Unicode 16.0 oracle, the same one T112 used.

The mapping is **simple 1:1 only** (UnicodeData-level): `upper("ß") == "ß"`, not `"SS"`; no
context-sensitive final sigma; no locale-sensitive rules. That boundary is the headline of the
`docs/STDLIB_API.md` text, not a footnote (§3).

## 1. What T106 said that no longer holds

Measured on the current tree (readings, not inference):

| T106 statement | Current state, measured |
|---|---|
| `to_string_char(233)` is 1 byte, `utf8_char_count` -1; any code point above 255 is unreachable from `upper` | T107 landed: `to_string_code_point(233)` is the 2-byte `C3 A9`, count 1 (tests/diff/204–212). The output primitive exists. |
| Full mapping needs a table of 672 constant-delta ranges for 1163 BMP non-ASCII uppercase mappings | Reproduced with .NET 10.0.11: BMP non-ASCII 1163 / 672 ranges for upper. Extending to the whole scalar range (astral included) gives **1449 upper mappings in 683 ranges** and **1432 lower mappings in 667 ranges** (§2). |
| A table needs module-scope data or `vec` (dead on self) | T112 shipped `is_letter` as function-local `[i64; 170]` chunks + binary search on both engines. Same shape works here; 9 chunks, no `__chkstk`. |
| "no table makes upper correct while its output primitive is byte-only" | The antecedent is gone: T107. `upper("é") == "É"` is now buildable. |

Current pre-change values (interp, measured): `upper("é") == "é"` true, `upper("é") == "É"` false,
`len(upper("é")) == 2`, `utf8_char_count(upper("é")) == 1`, `upper("ß") == "ß"`,
`len(upper("ß")) == 2`, `upper("abc") == "ABC"`, `upper("ÿ") == "Ÿ"` false, `upper("µ") == "Μ"`
false, `upper("𐐨") == "𐐀"` false.

So H4 is reopened as a **transform** defect, not as the naming-boundary task T106 chose when
`to_string_code_point` did not exist.

## 2. The two shapes, costed

| Option | Measured cost | Result |
|---|---|---|
| **A. `upper`/`lower` become Unicode simple case mapping** (chosen) | 2 tables, 683 + 667 constant-delta ranges; 9 arrays of ≤170; +41 950 B source, +1 572 lines; one-call self IR 19 762 → 173 983 B; cpp one-call 211 617 → 481 998 B | `upper("é") == "É"`, `lower("É") == "é"`, astral `upper("𐐨") == "𐐀"` |
| B. ASCII-only + docs, T106's choice | 0 code | `upper("é") == "é"` stays; the defect is recorded but present |
| C. ASCII-only + a per-cp `to_upper(cp)` only | needs the same table as A | leaves the string-level call wrong; a helper that costs a whole table should finish the job |

**Chosen: A**, because the 154 KB IR is in the same band as T112's `is_letter` (current one-call
probe 119 841 B) and it is the only option that makes the call right. A table is a real cost, given
below so the Lead can veto it; the alternative B is now only a choice to leave the defect in.

Cost details (§4 has the measurements): the new table is only paid by a consumer that calls
`upper` or `lower`. `import core.string` bare is 13 722 → 13 730 B (+8); the self backend's
function-level trimming means a module that never calls these stays effectively the same (+8 B
only). The ladder does not import `core.*` at all (compiler imports are nine sibling modules),
so bootstrap cost is 0.

## 3. Boundary text for `docs/STDLIB_API.md` (what we state, exactly)

> **`upper(s)` / `lower(s)` — Unicode simple (1:1) case mapping.** Each code point of `s` is
> mapped using Unicode 16.0's simple uppercase / lowercase mapping (the `System.Text.Rune` table:
> `Rune.ToUpperInvariant` / `Rune.ToLowerInvariant`), then re-encoded with
> `to_string_code_point`. Same source: .NET 10.0.11, as T112.
>
> **Simple, not full.** There is no multi-code-point expansion and no context or locale rule:
> `upper("ß") == "ß"` (not `SS`), `upper("ﬁ") == "ﬁ"` (not `FI`), `upper("straße") == "STRAßE"`,
> `lower("ΟΣ") == "οσ"` (not final sigma), `to_upper(0x0130) == 0x0130`. These are boundaries,
> asserted by tests.
>
> **A mapping can move a byte.** Naive rules ("lead byte same, trailing byte −0x20") cover 61 of
> 468 two-byte mappings (13%); `ÿ → Ÿ` (U+00FF → U+0178, lead byte changes) and `µ → Μ`
> (U+00B5 → U+039C) are outside them. The table covers all 1449 upper / 1432 lower mappings.
>
> `to_upper(cp: i64): i64` / `to_lower(cp: i64): i64` — the same mapping at a code point.
> They return the mapped code point, or `cp` when there is no mapping. `cp < 0`,
> `cp > 0x10FFFF` and surrogate U+D800..U+DFFF come back unchanged (like `is_letter` returns
> false for them); these helpers do not throw.

Also add: `upper`/`lower` decode with the existing structural `code_point_step`/`code_point_at`
(no new validation), so invalid UTF-8 has undefined content (same boundary as `is_valid_utf8`);
identity cases copy the original byte span with `substring(text, i, step)`, never re-encode.
Also update the unit table row for `upper`/`lower` to "code point" and the export count lines.

## 4. Data and representation — the measured numbers

Oracle: `dotnet` runtime 10.0.11, `System.Text.Rune.ToUpperInvariant` / `ToLowerInvariant`
(Unicode 16.0). Full scalar scan 0..0x10FFFF, surrogates skipped.

| | upper | lower |
|---|---:|---:|
| code points whose mapping differs | **1449** (BMP 1189 + astral 260) | **1432** (BMP 1172 + astral 260) |
| after the T106 filter (BMP non-ASCII) | 1163 — matches T106 | 1146 |
| constant-delta ranges | **683** (673 BMP-start, 10 astral-start; 623 neg, 60 pos) | **667** (657, 10; 62 neg, 605 pos) |
| delta range | −38864..42319 | −42319..38864 |

Reproduces T106's 1163 / 672 for the BMP non-ASCII upper case exactly. For the full
scalar table, excluding the one ASCII range gives 682 ranges; including it gives 683.
The full scan is required: astral has 260 mappings on each side.

**Packing (one i64 per range record).**
`record = (lo * 2097152 + hi) * 131072 + (delta + 65536)`
(2097152 = 2^21 > 0x110000, the T112 pair pack; 131072 = 2^17 covers the delta span after the
65536 offset). Max record ≈ 3.1e17 < 2^63. Unpack with `/` and `%` only: no bit operators
exist (T104). Search is the T112 binary search (lo/hi against the decoded range), returning
`delta` from the matched record or 0 for no hit; 0 is not a mapping delta, so 0 doubles as
"no mapping". Verify by full scan in Miko shadow: sums match the .NET oracle exactly —
`sumU=620504129105 cntU=1449`, `sumL=620509566939 cntL=1432`.

**Chunking (the T112 limit, reused).** T112 measured a 170-entry function-local array links;
340 does not (a >5 KB stack frame makes clang emit `__chkstk`, which the mingw gcc linker does
not provide). Split the 683/667 records into **5 + 4 = 9 array chunks** (upper
170×4+3, lower 170×3+157), one private helper per chunk in strict sorted order. After the
build: `clang -c` VALID on both engines' IR and no `__chkstk` in the emitted IR.

**Measured cost** (shadow copy `out/h4/shadow/`, all 8 probes are git-ignored):

| probe | before | after |
|---|---:|---:|
| `import core.string` bare, self IR | 13 722 | 13 730 |
| one-call `upper("abc")`, self IR | 19 762 | 173 983 |
| one-call `upper("abc")`, cpp IR | 211 617 | 481 998 |
| one-call `is_letter(65)`, self IR (reference) | 119 841 | |
| source: `stdlib/core/string.miko` | 47 542 B, 1487 lines | 89 492 B, 3059 lines (+41 950 B, +1572) |

## 5. Files changed

- `stdlib/core/string.miko`:
  - replace the two `upper`/`lower` bodies (currently the 97–122 / 65–90 arithmetic) with the
    decode→`to_upper`/`to_lower`→`to_string_code_point` loop; identity cases use
    `substring(text, i, step)` so unchanged bytes are copied (also the invalid-UTF-8 path);
  - add the generated table section: `to_upper_delta_0..4`, `to_lower_delta_0..3` (private),
    `pub fn to_upper(cp: i64): i64`, `pub fn to_lower(cp: i64): i64`; header comment gives oracle,
    version, generator recipe, pack formula, the chunk limit and the boundary;
  - the block comment above `upper` replaces the old implicit "ASCII-only" prose.
- `docs/STDLIB_API.md`: the §3 boundary text plus evidence rows (tests) and export-count fixups.
- `docs/stdlib_dependency_map.json`: **regenerated** by `tools/stdlib-depmap.ps1` (see below).
- `tools/stdlib-depmap.ps1`: no change.
- Tests: `tests/diff/364`–`369` (§6).
- NOT touched: `docs/GLOBAL_QUEUE.md`, `tools/fixedpoint-ledger.json`.

**Pre-existing red, measured, must be said before the numbers mean anything.**
`pwsh tools/stdlib-depmap.ps1 -RepoRoot <abs> -Check` exits **1** on the tree as received before
any of my edits: the committed JSON is stale after the T107 merge — the regenerated map adds
exactly 4 tests (204/205/209/211) as `utf8_char_count` consumers (both engine rows; 93 885 →
94 353 B). I will regenerate the map as part of this task (it is a generated artifact; the
difference, not a hand edit). Baseline `difftest` one run: **170 pass, 2 known, 0 fail / 172
cases** (the two T84 flakes did not fire in my sample; GLOBAL_QUEUE's 168/2/2 is the other
sample). `rebuild-stage0.ps1 -Check`: verdict current, fingerprint `bb18a980…`.

## 6. Tests `tests/diff/364`–`369`, all `[backends=interp,cpp-llvm,self-llvm]`

Values are from the .NET 10 Unicode 16.0 oracle; every row is `to_string_bool(...)` printed as a
line, like 361/362.

| # | file | discriminating assertions (not the full list) | pre-fix red? |
|---|---|---|---:|
| 364 | `364_h4_upper_nonascii` | `upper("é") == "É"`; `upper("ÿ") == "Ÿ"` (lead byte changes); `upper("µ") == "Μ"`; `upper("α") == "Α"`; `upper("д") == "Д"`; `upper("𐐨") == "𐐀"`; `upper("U+AB70")`-class long range | yes (all false today) |
| 365 | `365_h4_lower_nonascii` | `lower("É") == "é"`; `lower("Ÿ") == "ÿ"`; `lower("Μ") == "µ"`; `lower("Α") == "α"`; `lower("Д") == "д"`; `lower("𐐀") == "𐐨"`; `lower("ẞ") == "ß"` | yes |
| 366 | `366_h4_case_simple_boundary` | boundary: `upper("ß") == "ß"`; `len(upper("ß")) == 2`; `upper("ﬁ") == "ﬁ"`; `upper("straße") == "STRAßE"`; `lower("ΟΣ") == "οσ"`; `to_upper(0x0130) == 0x0130`; `to_lower(0x0130) == 0x0130` | statement of the boundary (a later full-casing change turns it red) |
| 367 | `367_h4_case_point_helpers` | `to_upper(0x61) == 0x41`, `to_lower(0x41) == 0x61`, `to_upper(0xE9) == 0xC9`, `to_upper(0x10428) == 0x10400`, `to_lower(0x10400) == 0x10428`, `to_upper(0xDF) == 0xDF`, `to_upper(-1) == -1`, `to_upper(0x110000) == 0x110000`, `to_upper(0xD800) == 0xD800`, `to_upper(0x10FFFF) == 0x10FFFF` | yes for the positive rows; negatives are controls |
| 368 | `368_h4_case_ascii_control` | the ASCII block only: `upper("abc") == "ABC"`, `lower("ABC") == "abc"`, `upper("MiKo") == "MIKO"`, `upper("") == ""`, `len(upper("é")) == 2` + `utf8_char_count(upper("é")) == 1` | no — labelled control, never evidence (the T110 calibration rule) |
| 369 | `369_h4_case_mixed_text` | mixed: `upper("héllo wörld") == "HÉLLO WÖRLD"`, `lower("HÉLLO WÖRLD") == "héllo wörld"`, `upper("中文abc") == "中文ABC"`, `utf8_char_count(upper("héllo")) == 5`, surviving-CJK rows | yes for the accented rows, green for CJK |

**Negative controls (run pre-change, in `out/h4/negative_controls.miko`, to be written):**
1. today's `upper("é") == "é"`: 364's headline row is red before the change — the criterion can red.
2. T106 §4.2's 61/468 near-fix ("lead byte same, trail −0x20", four blocks): it gets `é→É`,
   `à→À`, Greek, Cyrillic, and misses `ÿ→Ÿ`, `µ→Μ` and the 407 others; 364 includes those rows so
   a near-fix table can never pass it.
3. a table that answers everything (e.g. `to_upper(cp)=cp+32` blindly): `upper("a")` etc. would
   still be right but 366 (`upper("ß") == "ß"`) / 368 non-letter rows must catch it.
4. boundary off-by-one: `to_upper(0x10FFFF)`, `to_upper(0xD800)` unchanged — the table has no
   out-of-domain value.
5. chunking: build the same 683 records as one array; the link reports `__chkstk` / fails
   (T112 measured 170 links, 340 does not) — that is why the table is 9 chunks.

## 7. Verification after implementation

1. `difftest.ps1 -RepoRoot <abs>` **3×**: total 178 cases (172 + 6 new); all new cases pass in
   all three backends; the only non-pass is the 2 known ledger cases; record the sample honestly
   (the T84 pair may flake). Measured after implementation: all three runs 176 pass / 2 known /
   0 fail / 178 cases (the flake did not fire).
2. `tools/stdlib-depmap.ps1 -RepoRoot <abs> -Check` → exit 0 after regeneration (measured base
   state is 1; §5).
3. `tools/bootstrap.ps1 -RepoRoot <abs> -Generations 3` → gen1 == gen2 == gen3 converged (the
   ladder has no `core.*` import; expect the fixed point to hold).
4. `tools/ircheck.ps1` / `clang -c` on emitted IR for a case that uses the new table (both
   engines VALID, no `__chkstk` — measured on the shadow already).
5. `rebuild-stage0.ps1 -Check` before and after.

## 8. The one ruling I ask the Lead for

Accept the 154 KB per-calling-consumer IR cost (a one-call probe) for a correct `upper`/`lower`.
If vetoed, the fallback is T106's option B, which adds no code and leaves `upper("é") == "é"`
documented as true; I have measured both and this plan recommends A.

## 9. Verification record (post-implementation)

- `difftest` ×3: **176 pass / 2 known / 0 fail / 178 cases**, three runs (335 s / 308 s / 289 s).
  All six new cases 364–369 pass in interp, cpp-llvm and self-llvm. The T84 flake pair did not
  fire in any run. The 2 known are the two ledgered module-error cases.
- `stdlib-depmap.ps1 -Check`: **pass**, 69 exports / 69 probes / 138 rows. Baseline exit 1 was the
  stale T107 map (§5); regenerated map also carries the two H4 exports and their test consumers.
- `bootstrap.ps1 -Generations 3 -NoLedger`: **converged**, gen1 == gen2 == gen3, each
  5 221 692 B / 117-of-117 cases / `4743717dae8d7ea8`, exit 0.
- `clang -c` on test 364: **VALID** for both `out/h4/364.self.ll` (197 133 B) and
  `out/h4/364.cpp.ll` (492 513 B); `__chkstk` matches = 0 in each.
- `rebuild-stage0.ps1 -Check`: **verdict current** (fingerprint `bb18a980…`, unchanged).
- Full scalar shadow check before insertion: sums equal the .NET oracle exactly
  (`sumU=620504129105 cntU=1449`, `sumL=620509566939 cntL=1432`); the committed table is that
  same generated body, and all new tests re-run on the real tree.
