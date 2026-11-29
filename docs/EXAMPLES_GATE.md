# The examples gate

What it is, why it exists, and the constraints that are not obvious from the code.

Owner: toolchain seat. This file exists because the gate carries several decisions that look
arbitrary until you know the measurement behind them, and a constraint written only in a code
comment gets re-discovered — usually by violating it.

---

## 1. Why this gate exists

Before T21, `examples/*.miko` were in no list at all. `difftest` collected `tests/diff` plus
`examples/*_error.miko` — the negatives — and the positive examples were simply not collected by
anything.

So the code a reader is pointed at as documentation had the same status as prose: present,
plausible, unverified.

That is not a hypothetical. The standard library seat found four documentation claims this round
whose only problem was that nobody had ever run them — `eprint`'s newline, `vec_new`'s type
argument, M2's "do not use", M3's "no bounds check". Three of the four would have been caught by
executing the code once.

---

## 2. Three markers, and the default

Every example is in exactly one state, and each state is machine-checkable:

| Marker | Meaning |
|---|---|
| `<name>.expected` | run it, compare stdout byte-for-byte |
| `<name>.pattern` | run it, assert the output matches this regular expression |
| `<name>.compileonly` | do **not** run it; the first line must be `reason: <why>`; assert it compiles |

Optional, any state that runs: `<name>.stdin` — scripted input fed to the program.

**No marker is a failure.** This is the most important decision in the gate. Those 32 examples
were all in the "no marker" state, and the gate's default is that such an example is not
verified — not that it is fine.

> A check whose default is "pass" is a check whose default is "absent".

---

## 3. `.compileonly` is only for what structurally cannot run

Legal uses, all three of them library modules with no `main`:

- `examples/module_enums_lib.miko`
- `examples/module_struct_types_lib.miko`
- `packages/acme/src/math.miko`

An interactive program is **not** a legal use. `guess.miko` reads stdin, so it gets
`examples/guess.stdin` (`50\n42\n` — one wrong guess, then the answer) and runs like any other
case.

The rule matters because exceptions grow. Once "it was awkward to feed" is accepted, "every
example runs" starts carrying footnotes, and the number stops meaning anything.

---

## 4. `.pattern` exists for exactly one example

`clock.miko` prints three deterministic lines and then its own elapsed time:

```
true
6765
true
compile-like workload took 174 ms
```

Measured: two runs of the same binary differ in that final number. So a byte-exact `.expected` is
impossible — and an expectation that can never match will not be fixed, it will be deleted or
skipped. Instead the first three lines are asserted exactly and the fourth as
`compile-like workload took \d+ ms`.

The alternative — marking it `.compileonly` — was rejected. It would leave the clock builtin
never executed while the gate still reported full coverage. That is trading coverage for green.

---

## 5. The scratch directory must be inside the workspace

The gate writes LLVM IR into a scratch directory. It cannot use `%TEMP%`:

| Output path | `miko --compile --emit-ir` |
|---|---|
| `<repo>/out/` | exit 0, file written |
| `%TEMP%` | exit 1, `permission denied` |
| `%USERPROFILE%` | exit 1, `permission denied` |
| `%USERPROFILE%\Documents` | exit 1, `permission denied` |
| `C:\Windows\Temp` | exit 1, `permission denied` |

Measured in one session under full access, same binary, same source; PowerShell itself writes to
those same directories without complaint, so the write window is the workspace and the **spawned
program** is what gets confined.

This is an environment constraint, not a compiler defect. The distinction matters: the natural
reading — "the compiler cannot write temporary files" — would have become a defect filed against
the compiler, and the actual remedy is one line in the gate.

Consequence for anyone extending this: **scratch goes under the repository.** A gate whose scratch
directory the compiler cannot write to reports every compile-only example as broken.

---

## 6. Nine red proofs, and why the first one must be green

`tools/examples-gate-red-test.ps1` drives the real gate against scratch repositories, one defect at
a time. Each case must fail **and name the case** — failing for some other reason is a different
red, which is a failure mode this project kept meeting.

```
healthy repository passes          <- the baseline, and it must be green
no marker                          -> red, names the example
wrong .expected                    -> red, so the comparison is real
empty output + empty .expected     -> red, two absences are not a match
unmatched .pattern                 -> red
empty glob                         -> red, "matched nothing"
scripted stdin delivered           -> green, so .stdin is not silently ignored
.compileonly without a reason      -> red
.compileonly that does not compile -> red
```

### Why the baseline is first and must be green

Every other case expects red. When the environment is broken, they all turn red **as desired**, and
a suite of simultaneous, same-direction failures looks exactly like a suite of confirming
evidence.

The baseline is the only assertion that can tell "the environment is broken" from "the defect
exists". It has already paid for itself: it went red on the gate's own scratch-directory problem
(section 5), which meant all eight red proofs were about to pass while measuring the environment.

> A set of evidence pointing the same way looks most like a conclusion and can distinguish the
> least.

---

## 7. What the gate found on its first run

`examples/enum_stage1.miko` had never compiled:

```
error: comparison '==' cannot be applied to 'i64' and 'Color'
 --> examples/enum_stage1.miko:9:10
```

Two functions declared `i64` parameters and compared them against an enum. Fixed by typing the
parameters `Color`; its `.expected` is now the proof it runs.

> An error that is in no list is the hardest kind to find, because it is nobody's job.

This is the same shape as the four documentation defects: the code was written, reviewed as
prose, and published without ever being executed.

---

## 8. Outstanding

**`TUTORIAL.md` code blocks are not yet tied to `examples/`.** The stdlib seat did this by hand —
run first, then write — and hand-work is not a mechanism. The intended form is a marker in the
tutorial, e.g. `<!-- example: examples/strings_builtins.miko -->`, plus a check asserting that
every marked block names a file that exists **and** has an `.expected`.

Until that exists, the tutorial's code is in the same position the 32 examples were in: present,
plausible, and executed only by whoever thought to try it.

This is recorded in `BUILD.md` as a task, because an intention that lives only in a conversation
disappears.
