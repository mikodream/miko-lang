#!/bin/sh
# Link a miko .ll into a native executable.
#
# Usage: miko-link.sh <input.ll> <output>
#
# The counterpart to miko-link.bat. Everything platform specific lives here, so
# the compiler itself only has to name a script: miko.toolchain holds one line
# and the compiler runs it with the IR path and the output path.
#
# Why the flags:
#   -Wno-override-module  the emitted IR declares its own target triple, and
#                         clang warns when that disagrees with the default.
#   -O2                   the compiler hands over IR that is already lowered;
#                         without optimisation every alloca and temporary
#                         survives into the binary (measured 3.5x slower on a
#                         50M-iteration loop).
#   -lm                   sqrt/floor/ceil/round come from the C math library,
#                         which clang does not link by default on glibc systems.
#   -g                    keeps debug information. The IR carries DWARF metadata on
#                         its own and some clang builds turn that into .debug_*
#                         sections regardless, but Apple's clang does not, which is
#                         why the macOS release jobs produced executables with no
#                         debug info while Linux did not. Costs about 10% binary
#                         size (261632 to 289280 bytes on a small sample program).
set -e

# --print-cc lets `miko doctor` report the compiler this script would use without
# reimplementing the resolution. One place decides, anything that needs to know asks.
# MIKO_CC is the Windows script's variable; CC is the one this script uses, so both are
# honoured here and the answer matches what the link below would run.
if [ "$1" = "--print-cc" ]; then
    echo "${CC:-clang}"
    exit 0
fi

if [ "$#" -lt 2 ]; then
    echo "usage: miko-link.sh <input.ll> <output>" >&2
    exit 2
fi

ir=$1
out=$2

: "${MIKO_OPT:=-O2}"

# runtime/miko_runtime.c holds the miko_* entry points the IR calls. Resolve it
# next to the repository root first, then beside this script, so the compiler
# works from the repo root and from an installed layout.
runtime="runtime/miko_runtime.c"
if [ ! -f "$runtime" ]; then
    here=$(dirname "$0")
    for candidate in "$here/../runtime/miko_runtime.c" "$here/runtime/miko_runtime.c"; do
        if [ -f "$candidate" ]; then
            runtime=$candidate
            break
        fi
    done
fi

: "${CC:=clang}"

# ---- LTO, off by default: MIKO_LTO=1 ---------------------------------------------
#
# The generated .ll calls the C runtime across a translation unit boundary, so a hot
# runtime function cannot be inlined. Measured on a 20-million-call char_at loop that
# does inline the call: 36.6 ms before, 30.8 ms after (1.19x). The bounds check inside
# miko_char_at survives byte for byte, verified because exit() is noreturn and an
# optimiser may delete the path that reaches it.
#
# Off by default because -flto without a linker that understands it does not degrade,
# it fails; on Windows clang says "LTO requires -fuse-ld=lld". lld ships with LLVM and
# with llvm-mingw, but not with every clang a user might point CC at, and a compiler
# that stops working depending on which linker happens to be installed is the same
# dependency this script was written to avoid. Set MIKO_LTO=1 to opt in; unset it (or
# set it to 0) to get the unchanged link line.
MIKO_LTO_FLAGS=""
if [ -n "${MIKO_LTO:-}" ] && [ "${MIKO_LTO}" != "0" ]; then
    MIKO_LTO_FLAGS="-flto -fuse-ld=lld"
fi

# ---- run the link, and say something useful about one POSIX failure ----------------
#
# The Windows script (miko-link.bat) gained a diagnosis for T91b: a multi-version Windows
# SDK where clang selects the newest Include\<version> directory by name without checking
# that it is complete, so it searches a directory with no ucrt\ and reports
#
#     fatal error: 'stdio.h' file not found
#
# which reads as "no C compiler" when the truth is "an incomplete SDK version was selected".
#
# THE SAME QUESTION DOES NOT ARISE HERE, and saying why is more useful than copying the
# code across:
#
#   Linux        glibc headers live in /usr/include and are in clang's default search.
#                There is no version-directory selection rule to get wrong.
#   macOS        headers come from the Xcode SDK, chosen by xcrun / SDKROOT. That is a
#                single selection, not a "newest directory wins" scan, so there is no
#                incomplete-newest-version state to detect. When the SDK is genuinely
#                absent the fix is `xcode-select --install` or setting SDKROOT, and the
#                message clang prints already names it.
#
# So there is nothing to name as "selected but incomplete" on POSIX. What IS worth doing
# is naming the missing development headers when they are missing, because the same
# message ("stdio.h file not found") has a very different fix per platform and a user in
# a container without libc-dev will otherwise read it as a broken compiler.
#
# T101 DOES NOT APPLY HERE, and that is a statement about the mechanism rather than a
# decision to skip work: T101 adds a GNU-ABI retry as a second target when the first one's
# SDK is unusable. On POSIX the ABI is not a choice - the platform has one C runtime and one
# set of headers, and there is no alternative target whose toolchain might be satisfiable
# when the first is not. A retry would have nothing to retry with. The equivalent question
# ("can this machine compile a C file at all") is already answered by the diagnosis below.
#
# The link itself is unchanged, byte for byte. This only adds text AFTER a failure.
#
# The `|| miko_link_rc=$?` matters: this script runs under `set -e` (line 25), so a bare
# failing command would exit the shell immediately and every line below would be dead
# code. Measured 2026-12-14 - the first version of this block was unreachable for exactly
# that reason and printed nothing, which is the failure mode where a diagnostic looks
# present in the source and never executes.
miko_link_rc=0
"$CC" "$MIKO_OPT" $MIKO_LTO_FLAGS -g -w -Wno-override-module "$ir" "$runtime" -o "$out" -lm || miko_link_rc=$?
if [ "$miko_link_rc" -ne 0 ]; then
    # Re-run only the compile of the runtime, capturing diagnostics, to ask whether the
    # failure was a missing standard header. Cheap (one .c file) and only on failure.
    miko_incdiag=$("$CC" -c "$runtime" -o /dev/null 2>&1 || true)
    case "$miko_incdiag" in
        *"file not found"*)
            missing=$(printf '%s\n' "$miko_incdiag" | sed -n "s/.*fatal error: '\([^']*\)' file not found.*/\1/p" | head -n1)
            if [ -n "$missing" ]; then
                echo "miko: the link failed because the C development headers are missing." >&2
                echo "miko:" >&2
                echo "miko:   missing: $missing" >&2
                echo "miko:   compiler: $CC" >&2
                echo "miko:" >&2
                echo "miko: This is not a broken compiler: $CC was found and ran, and could not" >&2
                echo "miko: find $missing. Unlike Windows - where this can mean an incomplete" >&2
                echo "miko: SDK version was selected - on this platform it usually means the" >&2
                echo "miko: development headers are not installed." >&2
                echo "miko:" >&2
                case "$(uname -s 2>/dev/null)" in
                    Darwin)
                        echo "miko: fix: xcode-select --install, or set SDKROOT to an SDK that" >&2
                        echo "miko:      contains usr/include." >&2
                        ;;
                    *)
                        echo "miko: fix: install the C library development package for this system," >&2
                        echo "miko:      e.g. apt-get install libc6-dev (Debian/Ubuntu)," >&2
                        echo "miko:      dnf install glibc-devel (Fedora), or apk add musl-dev (Alpine)." >&2
                        ;;
                esac
                echo "miko:" >&2
            fi
            ;;
    esac
fi
exit $miko_link_rc
