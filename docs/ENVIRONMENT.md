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
