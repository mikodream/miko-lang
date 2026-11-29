# dirty-flag-test.cmake - prove the -dirty flag fires for real changes and stays quiet otherwise.
#
#   cmake -P tools/dirty-flag-test.cmake
#
# The flag has three ways to be wrong, and only one of them is "it does not fire":
#
#   1  a tree with only untracked files must NOT be dirty
#      previously it was: the check was `git status --porcelain` tested for non-emptiness, and this
#      repository keeps deliberately-untracked documents, so the flag was set on every build and
#      carried no information.
#   2  a tracked file whose content changed MUST be dirty
#      the "it can speak at all" direction. A flag that never fires is not a check.
#   3  a tracked file with unchanged content but a new mtime must NOT be dirty, and the index refresh
#      is what makes that true.
#
# Case 3 is subtle and was got wrong once. Rewriting the file through an operation git performs
# itself - `git checkout -- <file>` - refreshes the index's stat cache, so the condition being tested
# never arises: the index is already current and the result says nothing about the refresh. A stale
# cache needs the mtime moved without git touching the index, which is what `touch` does. 4b and 4c
# below are the load-bearing pair: the same unchanged-content file reads dirty without the refresh
# and clean with it.
#
# The work happens in a scratch repository under out/, so the shared tree - which at any moment may
# hold another seat's work in progress - is never touched and never has to be clean for this to run.

set(_root "${CMAKE_CURRENT_LIST_DIR}/..")
get_filename_component(_root "${_root}" ABSOLUTE)
set(_scratch "${_root}/out/dirty-flag-test")

execute_process(COMMAND "${CMAKE_COMMAND}" -E rm -rf "${_scratch}")
file(MAKE_DIRECTORY "${_scratch}")

macro(git_run)
    execute_process(COMMAND git ${ARGN} WORKING_DIRECTORY "${_scratch}"
        RESULT_VARIABLE _rc OUTPUT_QUIET ERROR_QUIET)
endmacro()

git_run(init -q)
git_run(config user.email "test@example.invalid")
git_run(config user.name "dirty flag test")
file(WRITE "${_scratch}/tracked.txt" "original content\n")
git_run(add tracked.txt)
git_run(commit -q -m "initial")

# The exact pair of commands the build uses. Kept identical on purpose: a test of a re-implementation
# proves something about the re-implementation.
function(is_dirty _out)
    execute_process(COMMAND git update-index -q --refresh WORKING_DIRECTORY "${_scratch}"
        OUTPUT_QUIET ERROR_QUIET)
    execute_process(COMMAND git diff-index --quiet HEAD -- WORKING_DIRECTORY "${_scratch}"
        RESULT_VARIABLE _rc OUTPUT_QUIET ERROR_QUIET)
    if(_rc EQUAL 0)
        set(${_out} "" PARENT_SCOPE)
    else()
        set(${_out} "dirty" PARENT_SCOPE)
    endif()
endfunction()

set(_failures 0)

# --- 1: untracked only
file(WRITE "${_scratch}/untracked.txt" "not tracked\n")
is_dirty(_s)
if(_s STREQUAL "")
    message(STATUS "1  untracked only                     -> clean   correct")
else()
    message(STATUS "1  untracked only                     -> DIRTY   WRONG: untracked files must not count")
    math(EXPR _failures "${_failures}+1")
endif()
file(REMOVE "${_scratch}/untracked.txt")

# --- 2: tracked content really changed
file(WRITE "${_scratch}/tracked.txt" "changed content\n")
is_dirty(_s)
if(_s STREQUAL "dirty")
    message(STATUS "2  tracked content changed            -> DIRTY   correct")
else()
    message(STATUS "2  tracked content changed            -> clean   WRONG: the flag cannot speak")
    math(EXPR _failures "${_failures}+1")
endif()
git_run(checkout -- tracked.txt)

# --- 3: tracked file rewritten with identical bytes through a git-aware operation
file(WRITE "${_scratch}/tracked.txt" "original content\n")
is_dirty(_s)
if(_s STREQUAL "")
    message(STATUS "3  rewritten, identical bytes         -> clean   correct")
else()
    message(STATUS "3  rewritten, identical bytes         -> DIRTY   WRONG")
    math(EXPR _failures "${_failures}+1")
endif()

# --- 4: the refresh is load-bearing. Move the mtime only; do not let git touch the index.
execute_process(COMMAND "${CMAKE_COMMAND}" -E sleep 2)   # guarantee the mtime differs by more than 1s
execute_process(COMMAND "${CMAKE_COMMAND}" -E touch "${_scratch}/tracked.txt")

# 4b: without the refresh the touched file reads dirty - the false positive the refresh removes
execute_process(COMMAND git diff-index --quiet HEAD -- WORKING_DIRECTORY "${_scratch}"
    RESULT_VARIABLE _rc_no_refresh OUTPUT_QUIET ERROR_QUIET)
if(NOT ${_rc_no_refresh} EQUAL 0)
    message(STATUS "4b touch, no refresh                 -> DIRTY   correct: false positive present")
else()
    message(STATUS "4b touch, no refresh                 -> clean   NOT PROVEN: refresh not load-bearing here")
    math(EXPR _failures "${_failures}+1")
endif()

# 4c: with the refresh the same touched file reads clean
execute_process(COMMAND git update-index -q --refresh WORKING_DIRECTORY "${_scratch}"
    OUTPUT_QUIET ERROR_QUIET)
execute_process(COMMAND git diff-index --quiet HEAD -- WORKING_DIRECTORY "${_scratch}"
    RESULT_VARIABLE _rc_refreshed OUTPUT_QUIET ERROR_QUIET)
if(${_rc_refreshed} EQUAL 0)
    message(STATUS "4c same touch, after refresh         -> clean   correct: refresh is load-bearing")
else()
    message(STATUS "4c same touch, after refresh         -> DIRTY   WRONG: refresh did not clear it")
    math(EXPR _failures "${_failures}+1")
endif()

execute_process(COMMAND git --version OUTPUT_VARIABLE _gitver OUTPUT_STRIP_TRAILING_WHITESPACE)
message(STATUS "   git ${_gitver}")

execute_process(COMMAND "${CMAKE_COMMAND}" -E rm -rf "${_scratch}")

if(_failures GREATER 0)
    message(FATAL_ERROR "dirty-flag-test: ${_failures} case(s) wrong")
endif()
message(STATUS "dirty-flag-test: fires for real changes, quiet for untracked and touched-but-identical files")
