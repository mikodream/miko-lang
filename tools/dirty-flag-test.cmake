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
#      this is the "it can speak at all" direction. A flag that never fires is not a check.
#   3  a tracked file with unchanged content but a new mtime must NOT be dirty
#      `git diff-index` reads the stat cache; without `git update-index --refresh` beforehand, a
#      `git checkout -- <file>` or an editor save that wrote identical bytes is reported as
#      modified. That would be the original defect in the opposite direction.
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

# 1 - untracked only
file(WRITE "${_scratch}/untracked.txt" "not tracked\n")
is_dirty(_s)
if(_s STREQUAL "")
    message(STATUS "1 untracked only                      -> clean   (correct)")
else()
    message(STATUS "1 untracked only                      -> DIRTY   (WRONG: untracked files must not count)")
    math(EXPR _failures "${_failures}+1")
endif()
file(REMOVE "${_scratch}/untracked.txt")

# 2 - tracked file really changed
file(WRITE "${_scratch}/tracked.txt" "changed content\n")
is_dirty(_s)
if(_s STREQUAL "dirty")
    message(STATUS "2 tracked content changed             -> DIRTY   (correct)")
else()
    message(STATUS "2 tracked content changed             -> clean   (WRONG: the flag cannot speak)")
    math(EXPR _failures "${_failures}+1")
endif()
git_run(checkout -- tracked.txt)

# 3 - tracked file rewritten with identical bytes, so only the mtime moved
file(WRITE "${_scratch}/tracked.txt" "original content\n")
is_dirty(_s)
if(_s STREQUAL "")
    message(STATUS "3 tracked touched, content identical  -> clean   (correct)")
else()
    message(STATUS "3 tracked touched, content identical  -> DIRTY   (WRONG: stat cache not refreshed)")
    math(EXPR _failures "${_failures}+1")
endif()

# 4 - and the refresh is load-bearing: the same case without it must be dirty
file(WRITE "${_scratch}/tracked.txt" "original content\n")
execute_process(COMMAND git diff-index --quiet HEAD -- WORKING_DIRECTORY "${_scratch}"
    RESULT_VARIABLE _rc_no_refresh OUTPUT_QUIET ERROR_QUIET)
if(NOT ${_rc_no_refresh} EQUAL 0)
    message(STATUS "4 same case without update-index       -> DIRTY   (expected; this is why the refresh is required)")
else()
    message(STATUS "4 same case without update-index       -> clean   (refresh may be unnecessary on this git; kept anyway)")
endif()

execute_process(COMMAND "${CMAKE_COMMAND}" -E rm -rf "${_scratch}")

if(_failures GREATER 0)
    message(FATAL_ERROR "dirty-flag-test: ${_failures} case(s) wrong")
endif()
message(STATUS "dirty-flag-test: the flag fires for real changes and stays quiet for untracked or touched-but-identical files")
