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

## 5. Consequence for `miko_bench_t1`

Before this existed, `miko_bench_t1` was **registered and red**: ctest does not call `vcvars64`, so
the native build failed with `stdio.h` not found. It now goes through `run-in-vs-env.ps1` and
passes.

The way that stayed invisible is recorded as `F6` in `docs/PERF_FINDINGS.md`:

> Registered is not run. A test that has never been run by itself is unknown, not green.

Registering leaves a trace in `CMakeLists.txt`; running leaves none. Whoever inspects the trace
believes they inspected the behaviour.
