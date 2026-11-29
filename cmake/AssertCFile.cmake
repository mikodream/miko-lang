# AssertCFile.cmake - assert on the generated .c file, not on the interpreter's stdout.
#
#   cmake -DMIKO_EXE=... -DSOURCE_DIR=... -DSOURCE=<fixture.miko> -DOUT_PREFIX=<path>
#         -DEXPECTED_REGEX=<regex> [-DMIN_LINES=n] -P cmake/AssertCFile.cmake
#
# Why this exists (T38-A).
#
# The eight tests named "..._codegen_c_run" used to run
#
#   miko compiler/main.miko --run
#
# which is the *no-argument* form of the driver, and asserted with PASS_REGULAR_EXPRESSION against
# the interpreter's entire stdout. That stdout is a mixture: the AST dump (where a `@<line>` marker
# is a legitimate part of the tree), the semantic pass, and generated C. Measured on the compiler at
# 84a93dc: 1149 lines, 138 of them containing a position marker, 107 containing `static`.
#
# So a test in that family was not reading the C it claimed to check. It was reading one of three
# things sharing a stream, and a fragment that happened to appear in the AST dump would satisfy it
# just as well as a fragment in the C. Five of the eight were green on output that clang rejects.
#
# This script reads the artifact instead:
#
#   1. it invokes the driver's argument form, `--run -- <source> <out-prefix>`, which makes the
#      driver write the generated C to `<out-prefix>.c`;
#   2. it asserts the file exists and is non-empty - the no-argument form never wrote one, so a test
#      that reaches this line is provably reading a product the old form did not produce;
#   3. it asserts the expected fragment is present in that file.
#
# What this script deliberately does NOT do is judge whether the fragment is strong enough to
# distinguish correct output from corrupted output. That is T38-B, and it is a separate defect with
# a separate criterion: each assertion must be red for the defective product and for a
# hand-contaminated product, and green only for the fixed one. Reading the right product while
# asserting a weak property is arguably worse than reading the wrong one, because "it reads the .c
# now" invites belief. Hence the lane keeps these eight labelled bootstrap-c-text until T38-B lands.
#
# Exit: 0 asserted and satisfied, 1 assertion failed, 78 EX_CONFIG (bad invocation or a missing
# input the script cannot stand in for).

if(DEFINED PREGENERATED)
    # Injection mode: the product already exists, so neither the driver nor an output prefix is used.
    set(_required EXPECTED_REGEX)
else()
    set(_required MIKO_EXE SOURCE_DIR SOURCE OUT_PREFIX EXPECTED_REGEX)
endif()
foreach(_r IN LISTS _required)
    if(NOT DEFINED ${_r})
        message(FATAL_ERROR "AssertCFile: EX_CONFIG: -D${_r} was not given")
    endif()
endforeach()

if(NOT DEFINED PREGENERATED AND NOT EXISTS "${MIKO_EXE}")
    message(FATAL_ERROR "AssertCFile: EX_CONFIG: no miko executable at ${MIKO_EXE}")
endif()

# DRIVER lets a caller point at a pinned copy of the compiler instead of the one in the working
# tree. That is what makes the T38-B criterion replayable: the defective product exists only until
# the fix lands, so it has to be taken from a commit (tools/head-compiler-snapshot.ps1) rather than
# from whatever is on disk today.
if(DEFINED DRIVER)
    set(_driver "${DRIVER}")
else()
    set(_driver "${SOURCE_DIR}/compiler/main.miko")
endif()
if(NOT EXISTS "${_driver}")
    message(FATAL_ERROR "AssertCFile: EX_CONFIG: no driver at ${_driver}")
endif()
if(DEFINED DRIVER)
    message(STATUS "AssertCFile: driver is ${_driver} (not the working tree)")
endif()

set(_fixture "${SOURCE}")
if(NOT IS_ABSOLUTE "${_fixture}")
    set(_fixture "${SOURCE_DIR}/${SOURCE}")
endif()
if(NOT EXISTS "${_fixture}")
    message(FATAL_ERROR "AssertCFile: EX_CONFIG: no fixture at ${_fixture}")
endif()

get_filename_component(_out_dir "${OUT_PREFIX}" DIRECTORY)
if(_out_dir AND NOT EXISTS "${_out_dir}")
    file(MAKE_DIRECTORY "${_out_dir}")
endif()

set(_c_file "${OUT_PREFIX}.c")

# PREGENERATED points the assertion at a file that already exists instead of generating one. The
# sensitivity harness (tools/assert-sensitivity-test.ps1) uses it to feed a deliberately corrupted
# copy of the product through *this same assertion*, rather than re-implementing the match in
# PowerShell. An injection test that checks a re-implementation proves something about the
# re-implementation.
if(DEFINED PREGENERATED)
    set(_c_file "${PREGENERATED}")
    if(NOT EXISTS "${_c_file}")
        message(FATAL_ERROR "AssertCFile: EX_CONFIG: PREGENERATED file does not exist: ${_c_file}")
    endif()
    message(STATUS "AssertCFile: asserting on pre-generated ${_c_file} (injection mode)")
    set(_skip_generation TRUE)
endif()

if(NOT _skip_generation)
    if(EXISTS "${_c_file}")
        file(REMOVE "${_c_file}")
    endif()

    message(STATUS "AssertCFile: ${SOURCE} -> ${_c_file}")

    execute_process(
    COMMAND "${MIKO_EXE}" "${_driver}" --run -- "${_fixture}" "${OUT_PREFIX}"
    WORKING_DIRECTORY "${SOURCE_DIR}"
    RESULT_VARIABLE _rc
    OUTPUT_VARIABLE _stdout
    ERROR_VARIABLE _stderr
    TIMEOUT 300)

    if(NOT _rc EQUAL 0)
        string(SUBSTRING "${_stderr}" 0 800 _err_head)
        string(SUBSTRING "${_stdout}" 0 400 _out_head)
        message(FATAL_ERROR
            "AssertCFile: the driver failed for ${SOURCE} (exit ${_rc}).\n"
            "  stderr: ${_err_head}\n"
            "  stdout: ${_out_head}")
    endif()
endif()

# The artifact must exist. This is the assertion that makes the test immune to the old defect: the
# no-argument invocation produced no .c file at all, so a passing run here cannot be an accident of
# output that merely looked like C.
if(NOT EXISTS "${_c_file}")
    message(FATAL_ERROR
        "AssertCFile: the driver exited 0 but wrote no ${_c_file}.\n"
        "  Asserting on stdout instead is the defect this test exists to prevent (T38-A).\n"
        "  stdout began: ${_stdout}")
endif()

file(READ "${_c_file}" _c_source)
string(LENGTH "${_c_source}" _c_len)
if(_c_len EQUAL 0)
    message(FATAL_ERROR "AssertCFile: ${_c_file} is empty")
endif()

string(REGEX MATCHALL "\n" _newlines "${_c_source}")
list(LENGTH _newlines _line_count)
if(DEFINED MIN_LINES)
    if(_line_count LESS ${MIN_LINES})
        message(FATAL_ERROR
            "AssertCFile: ${_c_file} has ${_line_count} line(s), expected at least ${MIN_LINES}")
    endif()
endif()

if(NOT "${_c_source}" MATCHES "${EXPECTED_REGEX}")
    string(SUBSTRING "${_c_source}" 0 600 _head)
    message(FATAL_ERROR
        "AssertCFile: ${_c_file} does not contain /${EXPECTED_REGEX}/\n"
        "  fixture: ${SOURCE}\n"
        "  file:    ${_c_file} (${_c_len} bytes, ${_line_count} lines)\n"
        "  begins:  ${_head}")
endif()

message(STATUS "AssertCFile: ${SOURCE} -> ${_c_file} (${_c_len} bytes, ${_line_count} lines) contains /${EXPECTED_REGEX}/")
