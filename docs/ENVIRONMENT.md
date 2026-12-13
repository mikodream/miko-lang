# Environment preparation

There is one implementation of "prepare the environment so the C toolchain works", and this file
says where it is and why that matters.

Owner: toolchain seat.

---

## 1. The single implementation

`tools/lib/miko-env.ps1` — `Find-Vcvars64`, `Read-VcvarsEnvironment`, `Initialize-MikoTempDir`,
`Get-MikoEnv`, `Write-MikoEnvReport`.

Everything that needs a prepared environment calls it. `tools/run-in-vs-env.ps1` is a thin runner
that asks `Get-MikoEnv` for the environment and then runs a target under it; it contains no
discovery logic of its own.

> Two environment preparations are two environments, and two environments are incomparable
> readings. Every measurement disagreement this round traced back to this.

An earlier `tools/run-in-vs-env.ps1` reimplemented vcvars discovery next to the shared helper. It
was deleted rather than reconciled: a second copy that agrees today drifts tomorrow, and the
disagreement would surface as two readings of the same thing that differ for no visible reason.

`Get-MikoEnv` takes a `-Mode`:

| Mode | Behaviour | Who uses it |
|---|---|---|
| `auto` | bootstrap what can be bootstrapped (enter vcvars64, create a writable TMP), then prove the result with a positive control | local runs, `run-in-vs-env.ps1` default |
| `require` | diagnose only, never bootstrap | CI, so a failure is a property of the image and not of the harness's improvisation |
| `off` | strip the SDK/CRT variables, so "no environment" is reproducible on a machine that has one | testing the `ENV_UNREADY` path |

`run-in-vs-env.ps1` forwards `-Mode` through, so a run can state which contract it was taken under.

---

## 2. Two things are needed, and they are different things

Measured in a bare shell on this host:

| Command | Result |
|---|---|
| `clang -c probe.c` | exit 1, `fatal error: 'stdio.h' file not found` |
| `run-in-vs-env.ps1 -Target ... clang -c` | exit 0, object written |

The failure is not miko's. The same one-line `#include <stdio.h>` fails through `clang` with no
project involved at all.

**`vcvars64.bat`** puts the Windows SDK's `INCLUDE`/`LIB` on the environment. `dist/miko-link.bat`
documents the same constraint for the release build: LLVM's official installer relies on the
Windows SDK being present, while llvm-mingw carries its own headers and does not.

**`TMP`/`TEMP`** must point somewhere a spawned program can write. Two symptoms, one cause:

```
error: unable to make temporary file: permission denied        (the link step)
error: failed to write LLVM IR '...\Temp\x.ll': permission denied   (the intermediate .ll)
```

A spawned program here cannot write outside the workspace, while PowerShell itself writes to those
same directories without complaint. The temp directory is created inside the checkout.

Getting only one of the two produces a different failure that looks unrelated, which is why one
wrapper does both.

### 2.1 What the TMP redirection does NOT mean (measured 2026-12-14)

The sentence above — "a spawned program here cannot write outside the workspace" — is true of the
case it was measured on and **false as a general statement**. It was over-read once, by the Lead and
then by the T91 gate, and the cost was a gate that exited 78 in 0.6 s while reporting that the
environment was not ready.

What was measured:

| Requirement | Whose requirement | Constraint that actually applies |
|---|---|---|
| a directory to hold a **package / long-lived tree** | the caller | it must be writable by **the harness process**, and (for the self-bootstrap gate) outside any checkout |
| a writable directory for **a spawned program's intermediates** | clang, the compiler | `TMP`/`TEMP` in the child's environment, which `Get-MikoEnv` points at `out/tmp-env` |

These are **independent**, and both can be satisfied at once. Direct measurement: a package at
`C:\Temp` with the child's `TMP` set to `<repo>\out\tmp-env` runs `--self` to completion, exit 0,
IR produced.

So the original failure — `failed to open file ...probe.ast for writing`, in
`tools/lib/miko-stage0.ps1:491-495` — was **not** "system temp is unwritable". It was: a probe used
`GetTempPath()` to choose a directory that a **child** was going to write into, while the child's
`TMP` had already been redirected elsewhere. Two different directories, and the probe checked the
wrong one's writability.

**The scope of the convention is: the child's intermediate files.** It is not "all temporary files"
and it is not "where a package may live".

### 2.2 `GetTempPath()` is the wrong call in this repository

Because `Get-MikoEnv` sets `TMP` to `<repo>/out/tmp-env`, and `[System.IO.Path]::GetTempPath()`
reads `TMP`, **`GetTempPath()` returns a directory inside the checkout under every harness that
prepares an environment** — `bootstrap.ps1`, `run-in-vs-env.ps1`, `difftest.ps1`, and anything
invoked through them.

That makes it the wrong answer for two different purposes at once:

- **for a tree that must be outside the checkout** — the self-bootstrap package, where a package
  inside the repository has the checkout as an ancestor and a working-directory leak becomes
  undetectable;
- **for a directory a child writes into** — the `probe.ast` incident above.

Use `Find-MikoPackageRoot` (`tools/lib/miko-package.ps1`) when you need a directory that is
writable and outside any checkout. It tries `MIKO_PACKAGE_ROOT`, `%SystemDrive%\Temp`,
`%ProgramData%\Temp`, `/tmp`, and `GetTempPath()` **only if it is outside any checkout**, prints
which one it chose and why the others were rejected, and fails with a named error rather than
returning a path inside the repository.

This trap has now been recorded three times: the `probe.ast` incident, the T91 gate, and twice more
inside the negative-control harness written to test the T91 fix. **A trap that recurs inside the code
written to fix it is not an attention problem; it is a missing function.**

---

## 3. POSIX degenerates

On Linux and macOS there is nothing to prepare: the C library headers are in the compiler's
standard search path, so `Get-MikoEnv` finds nothing to fix and `run-in-vs-env.ps1` simply runs the
target.

This is written as a **degeneration**, not as "Linux is unsupported". The first wording invites
someone to add a skip; the second is false.

---

## 4. Failing loudly

If the environment is `Unready`, `run-in-vs-env.ps1` exits **78** and prints each problem with a
command that fixes it. It never runs the target without the environment.

The distinction it protects:

> A measurement taken under an environment nobody set is worse than no measurement, because it
> looks like one.

Downstream, `tools/ctest-run.ps1` maps 78 to a **failing** test that keeps the reason in its
output. ctest would otherwise render 78 as "Skipped" and return 0, which is the oldest silent
green in this project.

---

## 5. `-Mode off` makes "no environment" reproducible, and is itself tested

A gate that can only be observed passing has not been shown to be able to fail. The environment
check is the hard case, because a machine with Visual Studio installed is always ready. `-Mode off`
strips the SDK/CRT variables so the unready state is *reachable on purpose*.

`tools/env-off-mode-test.ps1` asserts three things:

1. `-Mode off` produces an Unready state;
2. every reported problem carries a `Fix`;
3. **the wrapper refuses to run the target at all** — proven with a target that would leave a marker
   file, so "did it run?" is answered by the filesystem rather than by reading the wrapper's intent.

The third is the one worth the test. A wrapper that printed the right words and then ran anyway
would pass every other assertion.

**It caught two real defects on its first run.**

First, my own test was wrong: it passed `-SkipControl` and then asserted the mode had no effect.
The control probe *is* the detector — with the SDK variables stripped, clang cannot compile the
probe, and that failure is the evidence. Skipping the detector and concluding there is nothing to
detect is the exact shape this suite exists to catch.

Second, and not my test: `tools/run-in-vs-env.ps1` was calling `Get-MikoEnv` with `-SkipControl`.
That switch exists for callers that are about to *create* the compiler, where demanding a working
compiler would deadlock the recovery with its own diagnosis. A runner that is about to *use* the
compiler is the opposite case. With `-SkipControl` the wrapper could not distinguish "the
environment was prepared" from "the environment was reported as prepared", so it would have run
harnesses under a broken environment and reported their failures as harness defects.

---

## 6. Why the `stdlib-diff` column test uses a stub compiler

`tools/stdlib-diff-ir-invalid-test.ps1` proves the self column reports "exit 0 but the IR is
invalid" as its own status. It does **not** use the real self compiler, and that is deliberate —
do not make it "more realistic" later.

The first version used the real compiler with a program calling an undefined function. It did not
reproduce: the compiler rejected that shape outright (exit != 0), so the column reported an ordinary
FAIL and the test proved nothing about fail-open. Depending on which program shapes the compiler
happens to accept makes the test measure **the compiler's current moods**, not **the column's
logic**.

The stub does one thing: exit 0 and write IR clang will reject. That reduces the fail-open signature
to its essentials, and it cannot be flattered by the real compiler behaving better than it does
today. The object under test shrinks from "compiler + column" to "column" — the same reason a
control group moves one variable at a time.

The same reasoning applies to the summary: `ir-invalid` and `ir-unvalidated` are separate counts
because they are separate facts, and both appear in **every** summary including when zero. A count
that only appears when non-zero disappears once it reaches zero, and then nobody remembers the
category exists.

---

## 7. Metadata must have a consumer

`ir=unvalidated` was written in `tests/stdlib/prune_failopen.expected` and read by nothing. The case
said its IR was not validated, the gate never looked, and the declaration was decoration. It is now
parsed, and an unknown value throws instead of silently taking a default.

That is one key out of several. `backends=`, `symbols=`, `absent=`, `ir=`, `capability=` — each has
to be able to answer "who reads this, and what does the harness do differently because of it".
Tracked as **T30**: a declared-but-unread key must be detectable by machine, by diffing the keys
present in `.expected` files against the keys the harness actually reads.

---

## 8. Consequence for `miko_bench_t1`

Before this existed, `miko_bench_t1` was **registered and red**: ctest does not call `vcvars64`, so
the native build failed with `stdio.h` not found. It now goes through `run-in-vs-env.ps1` and
passes.

The way that stayed invisible is recorded as `F6` in `docs/PERF_FINDINGS.md`:

> Registered is not run. A test that has never been run by itself is unknown, not green.

Registering leaves a trace in `CMakeLists.txt`; running leaves none. Whoever inspects the trace
believes they inspected the behaviour.

---

## 9. Working in a shared checkout

This repository is one working tree shared by several seats, and they edit files at the same time.

> **Never `git add -A`, `git add .` or `git commit -a` here.** Stage by name, and print
> `git diff --cached --name-only` before committing to check each path's owner.

The reason is not "the commit gets messy". It is that **another seat's unfinished change gets frozen
into history and that seat does not know**, after which its baseline readings and its gate readings
are anchored to a tree it never meant to publish. Those readings look normal, which is what makes it
survive.

This has already happened once. A commit was made with `git add -A` and swept in another seat's
`compiler/main_ll.miko`, `dist/miko-link.*`, a dozen untracked process documents, and one file this
seat was explicitly told not to touch. It was undone with `git reset --soft HEAD~1` and re-committed
by name, and the untracked files were left exactly as found.

What a shared tree looks like legitimately, and is not a defect: modified files pending another
seat's commit, and untracked planning documents. That is the normal state, and it is precisely why
the rule above has to exist.

### 9.1 The known limit of staging by name

Staging by name prevents sweeping someone else's work **in**. It does not prevent leaving your own
work **out**, and that case is harder, because:

> **The missing thing is not in the staging list, so the list cannot show its absence.**

`git diff --cached --name-only` is a list of what you are about to commit. Extra entries are
visible; absent ones are not. A dirty tree hides the omission completely — the working tree contains
both halves, so every reading taken there is correct, and only a fresh checkout would be missing a
piece.

This has happened: `src/main.cpp` was committed calling `miko-link --print-cc`, and the implementation
of that flag in `dist/miko-link.bat|.sh` stayed uncommitted for three days. HEAD was a half-feature.
`miko doctor` printed `link: ... -> no compiler found` on a machine with a working compiler, and
nothing went red, because the working tree was fine.

### 9.2 The general rule: assert the contract from the other end

> **Whenever A depends on B providing an entry point — a flag, a symbol, a key, a field — there must
> be a test that calls B *from A*, not separate tests of A and of B.**

Static checks, staging lists, and code review all inspect **things that exist**. A broken contract is
a **missing** thing, so none of them can see it. Only a call from one end to the other can.

Three instances in this project, which look like three defects and are one:

| Instance | A side (written) | B side (missing or unread) |
|---|---|---|
| `--print-cc` | `src/main.cpp:1330` invokes it | link script did not implement it |
| `ir=unvalidated` | `prune_failopen.expected` declares it | nothing parsed it |
| `capability=` | matrix declares capabilities | no consumer read the declaration |

Each was closed by a test that asks from the dependent side:
`miko_link_script_answers_print_cc` runs the script the way the caller does;
`miko_doctor_names_link_compiler` reads the line the caller produces;
`miko_stdlib_diff_reports_failopen` drives the harness with a case that declares the key.

The rule is not "test more". It is **test the seam**: the pair of tests that both pass while the seam
is broken is the normal state of a half-written contract.

---

## 10. Switches that disable the only detector

`Get-MikoEnv -SkipControl` turns off the lineage control probe — the one check that can distinguish
"the environment was prepared" from "the environment was reported as prepared". Everything else in
that function is configuration checking: it can report `VcvarsPath` set and `TMP` writable while
clang still cannot find `stdio.h`.

It carries a warning in its parameter comment and emits `Write-Warning` when used. It has one
legitimate caller: the rebuild path, which is about to *create* the compiler and would otherwise
deadlock the recovery with its own diagnosis.

Its misuse is what this section is about. `run-in-vs-env.ps1` passed it for a while, and the effect
was not a failure — the wrapper printed a readiness report and proceeded, running harnesses under a
broken environment and reporting **their** failures as harness defects. Environment failures wearing
the costume of defects is the single most expensive confusion in this project's history, and here it
was living inside the environment preparer itself.

> A switch that can turn off the only detector is the most easily misused thing in the family.
---

## 11. A misclassified symptom disables the detector

`tools/snapshot-identity.ps1` used `Trim()` on `git status --porcelain` output. That format encodes
staged and unstaged state in **two leading columns**, so an unstaged-only change starts with a space:

```
 M compiler/main_ll.miko
```

`Trim()` removed that space, the per-path loop skipped three columns to reach the path, and landed
one character late:

```
M   ompiler/main_ll.miko   (absent - deleted)
```

A path that does not exist, reported as a deleted file. **Nothing failed.** It printed an entry that
looked like data.

The repair is in the classification, not the parser. A failed read now has two names:

| Condition | Message |
|---|---|
| status contains `D` | `deleted in the working tree - nothing to hash` |
| anything else | `UNREADABLE - git reports this path but it cannot be hashed; the snapshot is incomplete` |

> Calling the second one a deletion buries a broken snapshot inside a line that looks normal.

This is the general form: when a detector can produce two different causes and you give them one
name, the detector stops detecting. The same rule produced separate names for `ENV_UNREADY` and
`LINK_PROBE_UNSUPPORTED`, and for `ir-invalid` and `ir-unvalidated`.

---

## 12. A discipline is not a detector

Written down because the rule below it was written first, was correct, and did not help.

Three times in one session, work was left uncommitted:

1. `src/main.cpp` committed calling `miko-link --print-cc`; the implementation in `dist/miko-link.*`
   stayed uncommitted for three days.
2. §9.1 was then written down: *the missing thing is not in the staging list, so the list cannot show
   its absence.*
3. `tools/link-script-print-cc-test.ps1` was written, registered in CMakeLists, run green, and left
   uncommitted.

Step 2 is a correct rule and step 3 broke it anyway. **The rule did not fail; it was simply not
running.** What found it was a tool that enumerates state independently of anyone's intentions.

> **A discipline is not a detector. A rule written in a document does not see anything while nobody
> is looking; the only thing that sees for you is a check you do not have to remember to run.**

Fifty-odd disciplines exist in this project and every one of them depends on somebody looking. The
three missed commits, the dead metadata, and the registered-but-never-run test all happened while
nobody was.

### 12.1 The operational corollary

> **Anything that should exist but might be missing needs a check that enumerates one side and
> verifies the other, without depending on memory.**

| What must exist | Enumerated from | Verified against |
|---|---|---|
| a test file referenced by `CMakeLists.txt` | the `add_test` command lines | exists **and is tracked by git** |
| the key in a `.expected` file | the declaration | something reads it (T30) |
| a link-script entry point | `src/main.cpp`'s invocation | the script answers it (`miko_link_script_answers_print_cc`) |
| the working tree's `dist/` | `HEAD` | `sha256` matches |

The first row is **not implemented yet** - it is queued behind the freeze window, and saying otherwise
here would be the same sin as the three entries above it: a declaration with no consumer. When it
exists it must verify *tracked*, not merely present, because an untracked file exists in this working
tree and in no other checkout - which is exactly the state all three missed commits were in.
---

## 13. Two results from one gate are not comparable unless they measured the same artefact

During the freeze window `miko_difftest` failed inside `ctest` and passed when run directly:

```
ctest          miko_difftest  ***Failed   47.33 sec
standalone     difftest: 59 pass, 2 known, 0 fail, 0 env-unready  (61 cases)
```

Same test, opposite results, because the two invocations ran **different binaries**: `ctest` uses
`$<TARGET_FILE:miko>` (`build-vs-llvm/Release/miko.exe`), while the direct run used
`dist/miko.exe`. The two files were eight commits apart at the time.

**Criterion**: the first thing to do with any "green when run directly, red under ctest" difference
is to compare what each side measured — the `--version` commit stamp and the `sha256` of both
artefacts, not the test logic. Otherwise the search is for a defect that is not there.

This is the same rule as "absolute numbers are not comparable across rounds", applied across
**invocation paths** instead of across time. In this instance rebuilding the host did not clear the
failure, so a second cause exists and is tracked as T33 — the rule did not explain the difference,
but it did eliminate the wrong explanation first.

---

## 14. `out/` must contain no build or gate dependency

Nothing under `out/` may be required by a build, a gate, or a measurement. `out/` is ignored by
git, so anything living there exists on exactly one machine, and every reading taken through it is
unreproducible. This already happened once: environment preparation lived in `out/` and was promoted
into `tools/run-in-vs-env.ps1` with a single implementation in `tools/lib/miko-env.ps1` (§1).

Scratch files, per-run work directories and logs are what `out/` is for. If a gate needs a file that
currently lives in `out/`, the file moves to `tools/` and becomes tracked; it does not acquire a
note saying "run this first".
---

## 15. A parameter that is validated and then unused, and a label that swallows its neighbours

Two defects found on the same morning, both of the shape "the check passed, but on a set that is not
the one it names".

**`-BuildDir` was decorative.** `tools/harness-tests-registered.ps1` accepted `-BuildDir`, checked it
with `Test-Path`, and never used it. ctest discovers tests from the `CTestTestfile` in its *working
directory*, so from the repository root every label reported `Total Tests: 0` and all five floors
failed at once. The script had only ever worked when the caller had already changed into the build
directory. It now sets the working directory itself.

> A parameter that is validated and then not used is worse than no parameter: it tells the caller the
> location was specified when it was not.

**`bootstrap-c` swallowed `bootstrap-c-text`.** `ctest -L` takes a *regular expression*, not a label
name, so `-L bootstrap-c` also matched every test labelled `bootstrap-c-text`. Measured before the
fix: `-L bootstrap-c` reported 23 tests while 15 carry that label and 8 carry the other. The floor for
`bootstrap-c` then passed on a count that included eight tests it was not written for.

Queries are now anchored with `^label$`, and `tools/lane-labels-disjoint-test.ps1` asserts both the
partition and the hazard: the anchored sets must be disjoint, their union must be the parent lane,
and the unanchored query must be shown to differ. That last assertion is deliberate — it makes the
test itself prove that the anchoring is load-bearing rather than leaving it as a claim in a comment.

> A label whose name is a prefix of another label silently enlarges its own count.

Both defects share a shape with `ir=unvalidated` and `--print-cc`: something was present, nameable
and countable, and counted the wrong thing.
---

## 16. Recorded deletions: five codegen assertions removed, and what took over

An earlier version of the C bootstrap lane contained eight tests named `*_codegen_c_run`. Five were
deleted. They are listed here because a deleted test leaves no trace anywhere else - `git status`
cannot show it, a staging list cannot show it, and a reader who remembers the name will conclude
they misremembered.

Each of the five asserted one fragment of the generated C. That shape of assertion always goes red
when the fragment is removed, so a red proves only that the assertion looks for that text; it cannot
tell a defective product from a correct one. Measured: all five were green on output that clang
rejects.

| deleted test | why deleted | taken over by | how the successor's coverage was demonstrated |
|---|---|---|---|
| `miko_bootstrap_structs_codegen_c_run` | tautological: `typedef struct`, a single fragment | `miko_bootstrap_structs_c_e2e` | green on the fixed tree, **red** with the compiler pinned at `84a93dc` |
| `miko_bootstrap_arrays_codegen_c_run` | tautological: `long long nums[]` | `miko_bootstrap_arrays_c_e2e` | green fixed, **red** at `84a93dc` |
| `miko_bootstrap_strings_codegen_c_run` | tautological: `miko_str_concat` | `miko_bootstrap_strings_c_e2e` | green fixed, **red** at `84a93dc` |
| `miko_bootstrap_compiler_main_codegen_c_run` | tautological: `miko_read_file` | `miko_bootstrap_compiler_main_c_syntax` | green fixed, **red** at `84a93dc` |
| `miko_bootstrap_compiler_main_args_codegen_c_run` | tautological: `(argc - 1) >= 2` | `miko_bootstrap_compiler_main_c_syntax` | green fixed, **red** at `84a93dc` |

A successor that was also green on the defective product would not have been a replacement, only a
better-looking version of the same weakness - which is why that column exists rather than "some other
test covers this".

Three `*_codegen_c_run` tests remain and are labelled `bootstrap-c` like the rest: `codegen_c_run`
(an existence sentinel asserting `#include <stdio.h>`), `functions_codegen_c_run` and
`control_codegen_c_run`. The last two were the only ones whose injection was non-tautological - their
assertions are conjunctions, and the injected defect removed one conjunct while leaving the other, so
the failure was caused by the property rather than by the deletion. The separate
`bootstrap-c-text` label was removed along with the five, and its floor entry with it: a floor for a
label no longer present is a check over an empty set, which passes.

## 17. BUILDINFO is regenerated on configure; the binary is not

Measured while preparing a rebuild:

```
BUILDINFO file      commit: 7dc1f1f21c95-dirty     (= HEAD)
miko.exe --version  commit: 725c92d02a03-dirty     (compiled in at 06:02:18)
HEAD                 7dc1f1f
```

`BUILDINFO` is written by the configure step, and `--version` is a string compiled into the
executable. Any `cmake -S . -B build` therefore refreshes the file to the current `HEAD` while the
binary keeps reporting the commit it was actually built from. Running configure eight times in a day
makes `BUILDINFO` eight commits newer than the thing it claims to describe.

So the evidence used to decide what a gate measured is itself refreshed by an unrelated action.
There are two distinct states and only one of them is a defect in the code:

- **STALE-BUILD** - the binary is older than `HEAD`. Expected after a commit; not a failure.
- **INCONSISTENT** - `BUILDINFO` and `--version` disagree. Indicates the file was refreshed after
  the build, which makes any provenance claim about the binary untrustworthy.

Missing from this file, and needed, is which of the two a disagreement represents. That is T34.

## 18. Which compiler each gate actually runs

The question this answers is not "is the gate correct" but "what did it measure". Rows marked
unmeasured are unmeasured - they are not guesses with the hedging removed.

| gate / tool | compiler it invokes | commit of that compiler | == HEAD? |
|---|---|---|---|
| `ctest` `*_c_*` family (18 + 9 e2e/syntax) | `build-vs-llvm/Release/miko.exe` via `$<TARGET_FILE:miko>` | `725c92d` (from `--version`) | **no** - binary built 06:02:18, `HEAD` is `7dc1f1f` |
| `bootstrap-c` lane via `AssertCFile.cmake` | same, unless `-DDRIVER` is given | `725c92d` | **no** |
| `miko_codegen_assertions_can_fail` | `build-vs-llvm/Release/miko.exe` (fixed) and `out/head-compiler/` (pinned `84a93dc`) | by construction, both named in the test | intentional |
| `difftest` `cpp-llvm` column | not measured this round | unknown | unknown |
| `stdlib-diff` | not measured this round | unknown | unknown |
| `dwarfcheck` | not measured this round | unknown | unknown |
| `rebuild-stage0` | takes its input from `dist/miko.exe`; not measured this round | unknown | unknown |
| `bench` (`miko_bench_t1`) | not measured this round | unknown | unknown |

The first two rows are the load-bearing ones: every C-lane reading taken today was produced by a
binary that predates the current tree. A red from such a run may mean the fix has not reached the
product - which is a statement about the build, not about the code.

> A gate can be red because the thing it measures has not been replaced yet.

This is the twin of "green can be stably wrong". Both are answered the same way: state which artifact
was measured before interpreting the colour.

## 19. Empty stdout does not say where a crash happened

A claim was made and then measured, and the measurement refuted it. Recorded in that order because
the refuted version is the one a reader is likely to invent on their own.

**What was claimed.** Case `65_i32_division_at_min` on the cpp column reads:

```
exit = -1073741675    stdout = (empty)
```

`-1073741675 + 2^32 = 3221225621 = 0xC0000095` = `STATUS_INTEGER_OVERFLOW`. The program prints before
it divides, so the reasoning went: the print must have run, its line is missing, therefore buffered
output was lost in the crash, therefore the missing line names the position. **That reasoning is wrong,
and the last step is wrong in a way that would have been trusted.**

**What was measured.** A program written to test exactly this - print a marker, then perform
`INT_MIN / -1`, then print again:

```
fn main() {
    print("BEFORE");
    let min: i32 = -2147483647 - 1;
    let q: i32 = min / -1;
    print("AFTER=" + ...);
}
```

| how stdout was captured | exit | stdout |
|---|---|---|
| piped to the shell | -1073741675 | **empty** |
| redirected to a file | -1073741675 | **0 bytes** |

The `BEFORE` line was executed and is gone. So the buffering half of the claim is true: a fatal
exception ends the process without flushing, and every line written but not yet flushed is lost.

**And that is precisely why the localisation half cannot work.** Zero output is produced both by a
program that never printed and by a program that printed and lost it. The two cases are
indistinguishable from the outside, so empty stdout carries no information about position - only the
exit code survives, and it names the failure class without naming the statement.

> Losing buffered output makes a crash quiet. It does not make silence informative.

In `65` and `66` the crash happens **before** the first print - percent is deliberately the first
division in the program - so nothing had been written at all. The empty stdout there was never
evidence of a lost buffer, and reading it as such would have been reading a coincidence as a
measurement. It also means the earlier reasoning had two errors stacked: the wrong conclusion, and a
reason to believe it that came from a program order that did not exist.

### What the exit code is worth

It is worth what it names: the exception class, and through it the operation. `0xC0000095` says integer
overflow, which says division, which narrows to one statement in a program with one division. That is
localisation by elimination from the program text, not from stdout - and it works regardless of
buffering.

### The reusable rule

An empty stream is evidence of nothing until flushing is proven. A test that wants to observe output
before a fault must force a flush, or the observation is unavailable and should be reported as
unavailable rather than inferred from silence.
