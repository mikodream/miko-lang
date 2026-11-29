# MikoLlvmVersionTest.cmake - proves the version policy gate can say no.
#
# Run through `cmake -P` with no LLVM installed, no compiler, no project. The policy is
# a pure function over a major number, so the gate can be exercised for real rather
# than inspected. Every guard in this repository needs a case that makes it fail; this
# is the one for the version gate.
#
#   cmake -P cmake/tests/MikoLlvmVersionTest.cmake
#
# Exit codes: 0 every case behaved, 1 at least one did not.

get_filename_component(_miko_cmake_dir "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
include("${_miko_cmake_dir}/MikoLlvmVersion.cmake")

set(_failures 0)
set(_checks 0)

# check(<major> <expected>)
# A wrong verdict here is silent at build time for every version except the one that
# matters, which is why each boundary is named rather than looped over.
function(check major expected)
    miko_llvm_supported_major(${major} _got)
    math(EXPR _n "${_checks} + 1")
    set(_checks ${_n} PARENT_SCOPE)
    if(NOT _got STREQUAL expected)
        math(EXPR _f "${_failures} + 1")
        set(_failures ${_f} PARENT_SCOPE)
        message("  FAIL major ${major}: expected ${expected}, got ${_got}")
    else()
        message("  ok   major ${major} -> ${_got}")
    endif()
endfunction()

message("version policy gate: ${MIKO_LLVM_SUPPORT_MIN}..${MIKO_LLVM_SUPPORT_MAX}")

# Below the floor. 17 was never built here; the point is that the gate refuses it
# rather than trying and failing later with an API error nobody can read.
check(17 TOO_OLD)
check(0  TOO_OLD)

# The floor itself must pass. An off-by-one on the lower bound would turn the Linux CI
# lane red, and the obvious repair would be to widen the range rather than fix the
# comparison.
check(18 SUPPORTED)

# Inside the range but never exercised. Accepted on purpose: refusing a version nobody
# has tested would refuse most versions, and the measured-status table is what tells the
# reader which ones have evidence behind them.
check(19 SUPPORTED)
check(20 SUPPORTED)
check(21 SUPPORTED)

# The ceiling itself must pass.
check(22 SUPPORTED)

# Above the range. These are the cases that matter: a config that silently accepts 23
# is how a user ends up reading twelve LNK2019 symbols and concluding miko is broken.
check(23 TOO_NEW)
check(24 TOO_NEW)

# A malformed version must not be read as "supported". Parsing is not the job here, but
# a non-numeric major reaching this function means something upstream is wrong, and the
# safe verdict is refusal. The empty string is deliberately not tested: CMake drops an
# empty quoted argument, so the call would arrive with the wrong arity and fail as a
# call error rather than as a verdict - a test that fails for its own reason proves
# nothing about the function.
check(" "       TOO_OLD)
check("twenty"  TOO_OLD)

message("")
if(_failures GREATER 0)
    message("version policy gate: ${_failures} of ${_checks} cases wrong")
    message(FATAL_ERROR "the version gate does not behave as documented")
endif()

# The policy text is part of the gate: a refusal that does not say what is supported
# leaves the reader to guess. Assert the pieces that carry the answer.
miko_llvm_policy_text(_text)
foreach(_needle "18 through 22" "Measured status" "23:" "MIKO_ALLOW_UNTESTED_LLVM")
    string(FIND "${_text}" "${_needle}" _at)
    if(_at EQUAL -1)
        message(FATAL_ERROR "policy text is missing '${_needle}'")
    endif()
endforeach()

message("version policy gate: ${_checks} cases correct, policy text complete")
