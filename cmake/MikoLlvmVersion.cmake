# MikoLlvmVersion.cmake - which LLVM majors miko supports, and why.
#
# Two separate questions live here, and conflating them is what went wrong before:
#
#   1. Is this major inside the support policy?      -> version gate (this file)
#   2. Can this particular installation link?        -> link probe (CMakeLists.txt)
#
# The version number cannot answer the second one. Measured on the machine this was
# written on: LLVM 23.1.6 configures without complaint, compiles miko's C++ sources
# cleanly, and then fails at link time with twelve LNK2019 symbols from
# LLVMSupport.lib(Compression.cpp.obj) - because 23's Support library references zstd
# and zlib, while 22's does not. A version gate would have been satisfied by neither
# symptom nor cause; only a link attempt finds it.
#
# Conversely a link probe cannot answer the first: an installation can link perfectly
# and still be a version nobody has ever run the test suite against.
#
# So both checks run, and a passing build means "inside policy AND actually links".
# Neither one substitutes for the other.
#
# Where any of this has actually been verified, precisely:
#
#   version gate   pure functions over a major number. All eleven cases run anywhere,
#                  with no LLVM installed, through cmake/tests/MikoLlvmVersionTest.cmake.
#                  This is the part with real coverage, and it is provably able to fail.
#
#   link probe    the strong form - the one that calls compression::zstd::isAvailable and
#                  therefore pulls Compression.cpp.obj onto the link line - was verified
#                  on LLVM 22.1.8 (links) and 23.1.6 (does not). On 18-21 it is
#                  UNVERIFIED. If that call does not compile there, the probe reports a
#                  build-system gap and degrades to a plain link check with a warning
#                  instead of failing the lane; that fallback was exercised by breaking
#                  the call deliberately. The Linux lane, which runs LLVM 18, is where the
#                  strong form is first tested for real.
#
# That is the same rule as the per-version measured-status table below: state what was
# run, and say plainly what was not.

# ------------------------------------------------------------------ policy

set(MIKO_LLVM_SUPPORT_MIN 18)
set(MIKO_LLVM_SUPPORT_MAX 22)

# Every major in the range carries where it was actually exercised. A range written as
# a bare "18-22" reads as five supported versions; it is really two measured ones and
# one range we are prepared to accept. The difference matters when a user reports a
# failure on 19 and the first question is whether anyone ever ran it.
set(MIKO_LLVM_MEASURED_18
    "Linux CI lane (apt llvm-18): configure, build, and every harness green")
set(MIKO_LLVM_MEASURED_19 "not exercised by any lane")
set(MIKO_LLVM_MEASURED_20 "not exercised by any lane")
set(MIKO_LLVM_MEASURED_21 "not exercised by any lane")
set(MIKO_LLVM_MEASURED_22
    "22.1.6 local development (Windows, MSVC); 22.1.8 Windows CI and macOS release")

# Above the range. Kept as evidence rather than as a rule, because the next person to
# try 23 will want to know what already broke and will otherwise re-derive it.
set(MIKO_LLVM_MEASURED_23
    "A compiler built against 23.1.6 failed on every program tried, with \"Basic Block in function 'main' does not have terminator!\" from the module verifier - the IR this backend emits is rejected. Independently, building miko itself against 23.1.6 on a machine without zlib/zstd fails at link with twelve unresolved ZSTD_/uncompress symbols. Two different obstacles on the same version; both were measured.")

# miko_llvm_supported_major(<major> <out-var>)
#
# Sets <out-var> to SUPPORTED, TOO_OLD or TOO_NEW. Pure: no targets, no project state,
# so tools/llvm-version-gate-test.ps1 can drive it through `cmake -P` with no LLVM
# installed and prove the gate fires.
function(miko_llvm_supported_major major out_var)
    if(NOT major MATCHES "^[0-9]+$")
        set(${out_var} "TOO_OLD" PARENT_SCOPE)
        return()
    endif()
    if(major LESS MIKO_LLVM_SUPPORT_MIN)
        set(${out_var} "TOO_OLD" PARENT_SCOPE)
    elseif(major GREATER MIKO_LLVM_SUPPORT_MAX)
        set(${out_var} "TOO_NEW" PARENT_SCOPE)
    else()
        set(${out_var} "SUPPORTED" PARENT_SCOPE)
    endif()
endfunction()

# miko_llvm_policy_text(<out-var>) - the message printed when the gate refuses, and the
# same text used by the warning when MIKO_ALLOW_UNTESTED_LLVM is set.
#
# It carries the measured status of every version instead of a bare range, because the
# useful part of a refusal is not "not supported" but "here is what was tested and here
# is what happened to the version you have".
function(miko_llvm_policy_text out_var)
    set(text "")
    string(APPEND text "miko supports LLVM major ${MIKO_LLVM_SUPPORT_MIN} through ${MIKO_LLVM_SUPPORT_MAX}.\n")
    string(APPEND text "\n")
    string(APPEND text "Measured status of each major in range:\n")
    math(EXPR _last "${MIKO_LLVM_SUPPORT_MAX}")
    foreach(_major RANGE ${MIKO_LLVM_SUPPORT_MIN} ${_last})
        string(APPEND text "  ${_major}: ${MIKO_LLVM_MEASURED_${_major}}\n")
    endforeach()
    string(APPEND text "\n")
    string(APPEND text "Above the range:\n")
    string(APPEND text "  23: ${MIKO_LLVM_MEASURED_23}\n")
    string(APPEND text "\n")
    string(APPEND text "How to proceed:\n")
    string(APPEND text "  - Install an LLVM in the supported range (22.1.8 is what CI uses), or\n")
    string(APPEND text "  - point LLVM_DIR at one, or\n")
    string(APPEND text "  - configure with -DMIKO_ALLOW_UNTESTED_LLVM=ON to build anyway. That records\n")
    string(APPEND text "    the version as UNSUPPORTED in BUILDINFO and in --version output, so the\n")
    string(APPEND text "    binary states for itself that it came from an untested combination.\n")
    string(APPEND text "\n")
    string(APPEND text "Do not \"fix\" a compiler that fails here by changing IR generation: check the\n")
    string(APPEND text "version first. The failure above is about the LLVM in use, not about miko's IR.\n")
    set(${out_var} "${text}" PARENT_SCOPE)
endfunction()
