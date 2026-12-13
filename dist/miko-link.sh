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

"$CC" "$MIKO_OPT" $MIKO_LTO_FLAGS -g -w -Wno-override-module "$ir" "$runtime" -o "$out" -lm
