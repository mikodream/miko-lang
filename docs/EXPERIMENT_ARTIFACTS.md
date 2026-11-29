# Experimental build artefacts in `dist/`

`dist/` holds the compiler that the harnesses run. Two of the files in it are not that:
they are products of a one-off experiment comparing LLVM versions, kept because they
are the only evidence of what LLVM 23 does to this codebase.

They must not be mistaken for release binaries. Nothing produces them, nothing refreshes
them, and no gate would notice if they vanished.

| file | size | embedded LLVM | built | SHA256 |
|---|---|---|---|---|
| `dist/miko22.exe` | 36 278 272 | 22.1.8 | 2026-11-26 23:56 | `FD82EC3AE2039244FCC2CDF94986681A07884307E9B82894555442B0B1699BF3` |
| `dist/miko23.exe` | 39 069 184 | 23.1.6 | 2026-11-26 23:53 | `232746B649F2AC7850DF412BDDF158237EB75A37C71A41B49B190DF45D6325E4` |

For contrast, the C++ compiler the harnesses use:

| file | size | embedded LLVM | built | SHA256 |
|---|---|---|---|---|
| `dist/miko.exe` | 990 720 | none (self-hosted, emits IR) | 2026-11-30 01:14 | `31BF5D62D2C13EB1E2E11F26713C9757576C8B2168FC30880BC8FD5B8084559A` |

The embedded version is a plain string in the image, `LLVM version X.Y.Z`, put there by
LLVM itself; that is how each binary's provenance was established rather than inferred
from its name.

## What the experiment showed

`miko22.exe` compiles and links a program. `miko23.exe` does not: every program tried,
with or without string literals, fails with

```
error: LLVM module verification failed:
Basic Block in function 'main' does not have terminator!
label %entry
```

That is one of the two recorded reasons LLVM 23 is outside the supported range; the
other is a link-time zstd/zlib dependency. Both are written up in
`.github/workflows/release.yml` at the `LLVM_MINGW_TAG` pin and encoded in
`cmake/MikoLlvmVersion.cmake`.

## The limit on that finding

`miko23.exe` was built before the current sources. The terminator failure has **not**
been reproduced from current sources, because building current sources against 23 on
this machine does not link at all - the zstd problem blocks it first. Current sources
under LLVM 22 emit IR that `llvm-as` accepts.

So the failure is an observation on this binary, not a statement about the code today.
Recorded that way deliberately: read as a current defect, it sends the next person into
`src/codegen` looking for a missing terminator that may not exist.

## If these files are deleted

Nothing breaks. `cmake/MikoLlvmVersion.cmake` carries the conclusions and the reason
they were reached, so the evidence survives the artefacts. This page exists so that
whoever finds two 36 MB executables in `dist/` knows what they are and does not ship
them.
