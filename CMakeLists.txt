cmake_minimum_required(VERSION 3.20)
project(miko LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

option(MIKO_ENABLE_LLVM "Enable LLVM integration" OFF)

if(MSVC)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
endif()

if(MIKO_ENABLE_LLVM AND NOT LLVM_DIR)
    # A developer checkout that keeps LLVM unpacked in a known place can point at
    # it here, but only if it actually exists: a hard-coded path silently wins
    # over find_package() and then fails on every machine that is not this one
    # (which is what happened to CI on Linux and macOS).
    if(EXISTS "C:/Users/Administrator/env/llvm/lib/cmake/llvm")
        set(LLVM_DIR "C:/Users/Administrator/env/llvm/lib/cmake/llvm")
    endif()
endif()

if(WIN32 AND MIKO_ENABLE_LLVM AND NOT MSVC)
    message(FATAL_ERROR
        "MIKO_ENABLE_LLVM=ON on Windows requires an MSVC-compatible generator for the LLVM package at LLVM_DIR. "
        "Use: cmake -S . -B build-vs -G \"Visual Studio 18 2026\" -A x64 -DMIKO_ENABLE_LLVM=ON")
endif()

set(MIKO_SOURCES
    src/main.cpp
    src/ast/Ast.cpp
    src/codegen/NativeCompiler.cpp
    # Present since the F0 diagnostic contract landed (5dda91e) but left out of
    # this list while CMake was frozen, so the TU never took part in a build and
    # the symbols in it did not exist anywhere in the binary. The lexer still
    # included the header, which is what made the failure read like a design
    # limitation instead of a missing file: every call into DiagnosticBag was an
    # undefined reference at link time, so F1 (0d6fad6) had to hand
    # Lexer::diagnostics() a bare std::vector<Diagnostic> and could not report
    # through the bag at all. With the TU linked, that workaround is no longer
    # forced.
    src/diagnostic/Diagnostic.cpp
    src/lexer/Lexer.cpp
    src/lexer/Token.cpp
    src/parser/Parser.cpp
    src/runtime/Interpreter.cpp
    src/runtime/Value.cpp
    src/sema/Sema.cpp
    src/sema/Type.cpp
)

add_executable(miko ${MIKO_SOURCES})

if(MINGW)
    target_link_options(miko PRIVATE -static-libgcc -static-libstdc++)
endif()

target_include_directories(miko PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

# One definition, read by three consumers: the compile definition below, the BUILDINFO
# file written next to the binary, and the release workflow, which greps it out of this
# file to name a tarball. It was a literal inside a compile definition, so only the
# preprocessor could see it.
#
# Kept in step by hand with the version the self-hosted compiler prints in
# compiler/main_ll.miko. The two drifted once (0.1.0 here, 0.2.0 there), which made
# "which compiler built this binary" unanswerable.
set(MIKO_VERSION "0.5.1")

target_compile_definitions(miko PRIVATE
    MIKO_VERSION="${MIKO_VERSION}"
)

target_compile_options(miko PRIVATE
    $<$<CXX_COMPILER_ID:MSVC>:/utf-8>
)

if(MIKO_ENABLE_LLVM)
    # find_package(LLVM) only searches the standard CMake prefixes, and LLVM rarely
    # lands in one: a user's unpacked tarball, choco's tools directory, and
    # Homebrew's keg all sit somewhere else. Rather than make every caller pass
    # LLVM_DIR - which is what the CI workflows had to do, and what made the build
    # fail the first time it ran anywhere but the machine it was written on - look
    # in the places LLVM actually installs to before giving up.
    if(NOT LLVM_DIR)
        find_program(MIKO_LLVM_CONFIG NAMES llvm-config llvm-config.exe)
        if(MIKO_LLVM_CONFIG)
            execute_process(
                COMMAND ${MIKO_LLVM_CONFIG} --cmakedir
                OUTPUT_VARIABLE MIKO_LLVM_CMAKEDIR
                OUTPUT_STRIP_TRAILING_WHITESPACE
                ERROR_QUIET
            )
            if(MIKO_LLVM_CMAKEDIR AND EXISTS "${MIKO_LLVM_CMAKEDIR}/LLVMConfig.cmake")
                set(LLVM_DIR "${MIKO_LLVM_CMAKEDIR}")
            endif()
        endif()
    endif()

    if(NOT LLVM_DIR)
        foreach(_candidate
            "$ENV{LLVM_ROOT}/lib/cmake/llvm"
            "$ENV{LLVM_INSTALL_DIR}/lib/cmake/llvm"
            "C:/Program Files/LLVM/lib/cmake/llvm"
            "C:/ProgramData/chocolatey/lib/llvm/tools/LLVM/lib/cmake/llvm"
            "$ENV{ProgramFiles}/LLVM/lib/cmake/llvm"
            "/usr/lib/llvm-22/lib/cmake/llvm"
            "/usr/lib/llvm-21/lib/cmake/llvm"
            "/usr/lib/llvm-20/lib/cmake/llvm"
            "/usr/lib/llvm-19/lib/cmake/llvm"
            "/usr/lib/llvm-18/lib/cmake/llvm"
            "/usr/local/opt/llvm/lib/cmake/llvm"
            "/opt/homebrew/opt/llvm/lib/cmake/llvm"
        )
            if(EXISTS "${_candidate}/LLVMConfig.cmake")
                set(LLVM_DIR "${_candidate}")
                break()
            endif()
        endforeach()
    endif()

    # LLVM's exported targets name optional dependencies without defining them:
    # LLVMSupport lists ZLIB::ZLIB and zstd::libzstd_static, LLVMDebugInfoPDB lists
    # DIASDK::Diaguids. A distribution's LLVM usually defines these through its own
    # config. The official release archive does not, and LLVMExports.cmake then
    # refuses to load, one missing name at a time.
    #
    # An empty interface target gets configure through but is not enough to link:
    # LLVMSupport's Compression.cpp really does call crc32/compress2 and the zstd
    # entry points, and the linker pulls that object in. So when zlib and zstd can
    # be found, link them for real; when they cannot, the stubs still let configure
    # succeed and the link error names exactly what is missing.
    if(NOT TARGET ZLIB::ZLIB)
        find_package(ZLIB QUIET)
    endif()
    if(NOT TARGET ZLIB::ZLIB AND ZLIB_FOUND)
        add_library(ZLIB::ZLIB UNKNOWN IMPORTED)
        set_target_properties(ZLIB::ZLIB PROPERTIES
            IMPORTED_LOCATION "${ZLIB_LIBRARIES}"
            INTERFACE_INCLUDE_DIRECTORIES "${ZLIB_INCLUDE_DIRS}")
    endif()

    # zstd has no FindZstd module, so accept explicit locations and fall back to a
    # search of the usual prefixes.
    if(NOT MIKO_ZSTD_LIBRARY)
        find_library(MIKO_ZSTD_LIBRARY NAMES zstd_static zstd libzstd_static)
    endif()
    if(NOT MIKO_ZSTD_INCLUDE_DIR)
        find_path(MIKO_ZSTD_INCLUDE_DIR NAMES zstd.h)
    endif()
    if(MIKO_ZSTD_LIBRARY AND NOT TARGET zstd::libzstd_static)
        add_library(zstd::libzstd_static UNKNOWN IMPORTED)
        set_target_properties(zstd::libzstd_static PROPERTIES
            IMPORTED_LOCATION "${MIKO_ZSTD_LIBRARY}")
        if(MIKO_ZSTD_INCLUDE_DIR)
            set_target_properties(zstd::libzstd_static PROPERTIES
                INTERFACE_INCLUDE_DIRECTORIES "${MIKO_ZSTD_INCLUDE_DIR}")
        endif()
    endif()

    foreach(_stub
        ZLIB::ZLIB
        zstd::libzstd_static
        zstd::libzstd_shared
        DIASDK::Diaguids
        Terminfo::terminfo
        LibXml2::LibXml2
        CURL::libcurl
    )
        if(NOT TARGET ${_stub})
            add_library(${_stub} INTERFACE IMPORTED)
        endif()
    endforeach()

    find_package(LLVM REQUIRED CONFIG)

    # LLVM's Windows export file hardcodes the DIA SDK path of the machine the
    # archive was built on: LLVMDebugInfoPDB's INTERFACE_LINK_LIBRARIES contains
    # ".../Microsoft Visual Studio/2022/Enterprise/DIA SDK/lib/amd64/diaguids.lib".
    # Anywhere else that link dies with LNK1181 before producing a binary, which
    # reads like a miko bug and is not one. There is no DIASDK::Diaguids target to
    # redirect - the raw path is in the property - so rewrite the property: point it
    # at the DIA SDK of the Visual Studio that is here, or drop it, since miko never
    # touches the PDB readers.
    #
    # The glob is empty on every non-Windows machine, so the length has to be checked
    # before GET: list(GET ... 0 ...) on an empty list is a fatal configure error, and
    # that is how this broke Linux the first time it ran.
    if(WIN32)
        file(GLOB _dia_candidates
            "C:/Program Files/Microsoft Visual Studio/*/*/DIA SDK/lib/amd64/diaguids.lib"
            "C:/Program Files (x86)/Microsoft Visual Studio/*/*/DIA SDK/lib/amd64/diaguids.lib"
        )
        set(_dia_real "")
        list(LENGTH _dia_candidates _dia_count)
        if(_dia_count GREATER 0)
            list(GET _dia_candidates 0 _dia_real)
        endif()
        foreach(_llvm_target ${LLVM_AVAILABLE_LIBS})
            if(TARGET ${_llvm_target})
                get_target_property(_link_iface ${_llvm_target} INTERFACE_LINK_LIBRARIES)
                if(_link_iface)
                    set(_rebuilt "")
                    set(_changed FALSE)
                    foreach(_entry ${_link_iface})
                        if(_entry MATCHES "[Dd][Ii][Aa] ?[Ss][Dd][Kk]" OR _entry MATCHES "diaguids")
                            set(_changed TRUE)
                            if(_dia_real AND EXISTS "${_dia_real}")
                                list(APPEND _rebuilt "${_dia_real}")
                            endif()
                        else()
                            list(APPEND _rebuilt "${_entry}")
                        endif()
                    endforeach()
                    if(_changed)
                        set_target_properties(${_llvm_target} PROPERTIES
                            INTERFACE_LINK_LIBRARIES "${_rebuilt}")
                    endif()
                endif()
            endif()
        endforeach()
        if(_dia_real AND EXISTS "${_dia_real}")
            message(STATUS "DIA SDK: ${_dia_real}")
        else()
            message(STATUS "DIA SDK: absent, linking without it")
        endif()
    endif()

    message(STATUS "Found LLVM ${LLVM_PACKAGE_VERSION}")
    message(STATUS "LLVM_DIR: ${LLVM_DIR}")
    message(STATUS "LLVM include dirs: ${LLVM_INCLUDE_DIRS}")

    # Policy, not capability. A version number cannot predict whether this installation
    # links - that is what the probe below is for - but it can say whether this major is
    # one anybody has run the suite against. Refusing here means a future user on LLVM
    # 23 learns the reason from a message instead of from twelve linker errors that read
    # like a miko bug.
    include(${CMAKE_CURRENT_SOURCE_DIR}/cmake/MikoLlvmVersion.cmake)
    miko_llvm_supported_major(${LLVM_VERSION_MAJOR} _miko_llvm_verdict)
    if(NOT _miko_llvm_verdict STREQUAL "SUPPORTED")
        miko_llvm_policy_text(_miko_llvm_policy)
        if(MIKO_ALLOW_UNTESTED_LLVM)
            # The escape hatch exists so that trying an unsupported version does not
            # require editing this file. It is deliberately loud, and it is not
            # silent in the artefact either: the flag below travels into BUILDINFO and
            # into --version, so a binary built this way says so on its own. A build
            # log does not follow a binary to whoever runs it.
            set(MIKO_LLVM_UNSUPPORTED ON)
            message(WARNING
                "LLVM ${LLVM_PACKAGE_VERSION} is outside the supported range, and "
                "MIKO_ALLOW_UNTESTED_LLVM=ON was given, so the build continues.\n"
                "${_miko_llvm_policy}")
        else()
            message(FATAL_ERROR
                "LLVM ${LLVM_PACKAGE_VERSION} is outside the supported range "
                "(${_miko_llvm_verdict}).\n\n${_miko_llvm_policy}")
        endif()
    endif()

    # What the binary should say about itself. The UNSUPPORTED marker is the reason
    # this exists: an escape hatch that only warns in the build log is invisible once
    # the binary is copied elsewhere, and an untested combination is exactly the binary
    # whose provenance someone needs to know later.
    if(MIKO_LLVM_UNSUPPORTED)
        set(MIKO_LLVM_PROVENANCE "${LLVM_PACKAGE_VERSION} (UNSUPPORTED)")
    else()
        set(MIKO_LLVM_PROVENANCE "${LLVM_PACKAGE_VERSION}")
    endif()

    target_include_directories(miko PRIVATE ${LLVM_INCLUDE_DIRS})
    target_compile_definitions(miko PRIVATE ${LLVM_DEFINITIONS} MIKO_ENABLE_LLVM=1)

    # Static archives mean the linker sees a long list of .a files whose order decides
    # whether anything resolves, and a distribution's LLVMSupport calls into zstd and
    # terminfo, so those have to come after it. Every attempt to place them by hand
    # failed, and the reasons are worth keeping:
    #
    #   - plain target_link_libraries: CMake put libzstd.so ahead of libLLVMSupport.a
    #     and the message was "undefined reference to ZSTD_compressBound" while the
    #     library was on the line, twice.
    #   - repeating the entries: CMake gathered both copies into the same early block.
    #   - target_link_options: emitted before the libraries, not after.
    #   - -Wl,--start-group/--end-group around ${LLVM_LIBS}: only the nine components
    #     named here land inside the group. CMake appends the transitive archives
    #     (including a second libLLVMSupport.a) after --end-group, so the order
    #     problem was still there.
    #   - LLVM_LINK_LLVM_DYLIB: the mapping still returned archives on Ubuntu.
    #
    # CMAKE_CXX_STANDARD_LIBRARIES is the one place CMake guarantees the end of the
    # link line, after the target's own libraries and everything they pull in. That is
    # exactly where these belong. Windows needs none of it: its zlib and zstd come
    # from the CRT or are imported by name, and it links clean today.
    #
    # Each one is added only when the machine actually has it, because the answer
    # differs by distributor and a missing -l stops the link:
    #   - terminfo: Linux only. macOS keeps those symbols in libSystem and has no
    #     libtinfo, so asking for it there fails with "library 'tinfo' not found".
    #   - zstd: present in Homebrew's LLVM build and in Debian's, absent from the
    #     official macOS release archive, which needs nothing beyond the system.
    #   - z: in the macOS SDK and every Linux distribution.
    if(NOT WIN32)
        # find_library does not read LIBRARY_PATH, but a CI that installs a library into
        # a keg or a custom prefix has no other way to say where it is, so the paths are
        # passed through as hints.
        set(_lib_hints "")
        if(DEFINED ENV{LIBRARY_PATH})
            string(REPLACE ":" ";" _env_lib_dirs "$ENV{LIBRARY_PATH}")
            list(APPEND _lib_hints ${_env_lib_dirs})
        endif()
        set(_tail_libs "")
        find_library(MIKO_SYS_Z NAMES z libz HINTS ${_lib_hints})
        if(MIKO_SYS_Z)
            list(APPEND _tail_libs "-lz")
        endif()
        find_library(MIKO_SYS_ZSTD NAMES zstd libzstd HINTS ${_lib_hints})
        if(MIKO_SYS_ZSTD)
            list(APPEND _tail_libs "-lzstd")
        endif()
        if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
            find_library(MIKO_SYS_TINFO NAMES tinfo terminfo HINTS ${_lib_hints})
            if(MIKO_SYS_TINFO)
                list(APPEND _tail_libs "-ltinfo")
            endif()
        endif()
        if(_tail_libs)
            # The list is joined with spaces before it goes into the variable. Left as a
            # CMake list it interpolates as one string containing semicolons -
            # "-lz;-lzstd;-ltinfo" - which the shell hands to the compiler as a single
            # argument, and the whole point of these flags is lost.
            string(REPLACE ";" " " _tail_str "${_tail_libs}")
            set(CMAKE_CXX_STANDARD_LIBRARIES
                "${CMAKE_CXX_STANDARD_LIBRARIES} ${_tail_str}")
        endif()
    endif()

    llvm_map_components_to_libnames(LLVM_LIBS
        core
        support
        native
        target
        passes
    )

    target_link_libraries(miko PRIVATE ${LLVM_LIBS})
    message(STATUS "LLVM link libraries: ${LLVM_LIBS}")
    if(NOT WIN32)
        message(STATUS "appended to the end of the link line: ${_tail_libs}")
    endif()

    # Capability, not policy. The version gate above cannot see whether this
    # *installation* actually links, and that is the failure users hit: LLVM 23.1.6 on a
    # machine without zlib/zstd configures cleanly here, compiles every TU, and then the
    # link dies with twelve unresolved ZSTD_/uncompress symbols from
    # LLVMSupport.lib(Compression.cpp.obj). Nothing about the version number predicts
    # that, and the error names miko's output file, so it reads like a miko defect.
    #
    # This probe compiles and links a real translation unit that calls into LLVMSupport,
    # with the same libraries the target will use. If it cannot link, the build stops
    # here with the linker's own first lines attached, instead of thirty seconds and a
    # thousand lines of build output later.
    #
    # LLVMSupport is what gets exercised on purpose: it is the component whose
    # compression dependency differs between LLVM versions, and the one whose absence
    # produces the misleading message.
    include(CheckCXXSourceCompiles)
    set(CMAKE_REQUIRED_INCLUDES ${LLVM_INCLUDE_DIRS})
    set(CMAKE_REQUIRED_DEFINITIONS ${LLVM_DEFINITIONS})
    set(CMAKE_REQUIRED_LIBRARIES ${LLVM_LIBS})
    if(NOT WIN32 AND _tail_libs)
        # Same tail the real link uses; without it the probe would fail on a Linux
        # distribution whose LLVMSupport expects the system zstd, and report a broken
        # installation that builds fine.
        list(APPEND CMAKE_REQUIRED_LIBRARIES ${_tail_libs})
    endif()

    # The call matters. A first version of this probe only constructed an LLVMContext
    # and wrote to llvm::outs(); it linked against LLVM 23 on a machine where the real
    # build then died on twelve ZSTD_/compress2 symbols, because nothing in it pulled
    # Support's Compression object onto the link line. A probe that cannot fail is worse
    # than none: it reports "ok" in exactly the situation it exists to catch. Calling
    # compression::zstd::isAvailable, which is defined in Compression.cpp.obj, forces
    # that object in - measured: LLVM 22 links, LLVM 23 produces the same LNK2019 set
    # the real build does.
    #
    # Two attempts, and the first one is compile-only. That is how a compile failure and
    # a link failure are told apart without parsing logs, and the distinction is not
    # cosmetic: a probe that does not compile is a defect in this file and its repair is
    # to fix the probe, while a probe that compiles and does not link is a property of
    # the installation and its repair is to install libraries. Reported as one thing,
    # they send people to the wrong place.
    #
    # Measured range: the strong form was verified on LLVM 22.1.8 only. Behaviour on
    # 18-21 is unverified here; if compression::zstd::isAvailable has a different shape
    # there, the compile-only attempt says so and this degrades to the weak probe with a
    # warning rather than failing the lane for a reason that is nobody's installation.
    # The Linux lane, which runs 18, is where the strong form first gets tested for real.
    set(_miko_probe_strong "
        #include <llvm/IR/LLVMContext.h>
        #include <llvm/Support/Compression.h>
        #include <llvm/Support/raw_ostream.h>
        int main() {
            llvm::LLVMContext context;
            (void)context;
            llvm::outs() << 12345;
            llvm::outs().flush();
            return llvm::compression::zstd::isAvailable() ? 0 : 1;
        }
    ")
    set(_miko_probe_weak "
        #include <llvm/IR/LLVMContext.h>
        #include <llvm/Support/raw_ostream.h>
        int main() {
            llvm::LLVMContext context;
            (void)context;
            llvm::outs() << 12345;
            llvm::outs().flush();
            return 0;
        }
    ")

    # Results are cached, and LLVM_DIR can change between configures of the same build
    # directory. Left cached, a probe answered for one installation would be reported for
    # another - the same class of mistake this whole check exists to prevent.
    unset(MIKO_LLVM_PROBE_COMPILES CACHE)
    unset(MIKO_LLVM_PROBE_LINKS CACHE)
    unset(MIKO_LLVM_LINK_PROBE CACHE)

    set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
    check_cxx_source_compiles("${_miko_probe_strong}" MIKO_LLVM_PROBE_COMPILES)
    set(CMAKE_TRY_COMPILE_TARGET_TYPE EXECUTABLE)

    if(NOT MIKO_LLVM_PROBE_COMPILES)
        message(WARNING
            "The strong LLVM link probe does not compile against LLVM \
${LLVM_PACKAGE_VERSION}, so it cannot say anything about this installation.\n\
\n\
This is a defect in miko's build system, not in your LLVM: the probe calls \
llvm::compression::zstd::isAvailable, which is how it forces LLVMSupport's Compression \
object onto the link line, and that call does not compile here. Verified on 22.1.8; \
unverified on other versions, so this may simply be the first version where the \
spelling differs.\n\
\n\
Falling back to a plain link check. That check does NOT pull Compression.cpp.obj in, so \
it cannot detect the missing zstd/zlib in LLVM 23 - the very failure this probe was \
written for. Treat a pass below as weaker evidence than usual, and report the probe gap \
so the strong form can be taught this version.")
        check_cxx_source_compiles("${_miko_probe_weak}" MIKO_LLVM_PROBE_LINKS)
        set(_miko_probe_weak_result ON)
    else()
        check_cxx_source_compiles("${_miko_probe_strong}" MIKO_LLVM_PROBE_LINKS)
        set(_miko_probe_weak_result OFF)
    endif()

    if(NOT MIKO_LLVM_PROBE_LINKS)
        # The source is known to compile - either the strong form just did, or the weak
        # form is a subset of it - so a failure here is the linker's, which means the
        # installation is missing something rather than the probe being wrong.
        message(FATAL_ERROR
            "The LLVM installation at ${LLVM_DIR} (version ${LLVM_PACKAGE_VERSION}) \
compiled but does not link.\n\
\n\
This is a property of the installation, not of miko. An LLVM export file names the \
optional dependencies it was built against (ZLIB, zstd, DIA SDK, terminfo), and a given \
installation may not provide them. LLVM 23 references zstd from LLVMSupport where 22 \
does not, so an archive that works with 22 can fail with 23 on the same machine - \
measured, not assumed.\n\
\n\
What to do: install the optional dependencies (zlib, zstd) for this LLVM, use a release \
archive that bundles them, or point LLVM_DIR at another installation.\n\
\n\
The linker's own error is in one of:\n\
  ${CMAKE_BINARY_DIR}/CMakeFiles/CMakeError.log\n\
  ${CMAKE_BINARY_DIR}/CMakeFiles/CMakeConfigureLog.yaml\n\
The first undefined symbol there names the missing library.")
    endif()

    if(_miko_probe_weak_result)
        message(STATUS "LLVM link probe: weak (a plain LLVMSupport link succeeded; Compression.cpp.obj was not exercised)")
    else()
        message(STATUS "LLVM link probe: ok (a TU calling LLVMSupport and Compression links)")
    endif()
else()
    target_compile_definitions(miko PRIVATE MIKO_ENABLE_LLVM=0)
    set(MIKO_LLVM_PROVENANCE "none")
endif()

# ---------------------------------------------------------------- build provenance
#
# One set of values, two consumers: BUILDINFO on disk and the same strings compiled into
# --version. They are produced from the variables below rather than written twice, so a
# bump lands in both or in neither. A test asserts it (tools/buildinfo.ps1), because the
# two used to disagree: the C++ backend printed "miko 0.2.0 (LLVM enabled)" and the
# self-hosted one printed a different sentence, and neither named the target, the LLVM
# or the commit, so "which binary is this" could not be answered from the binary.
#
# The commit is best-effort: a source tarball has no .git, and a build that refuses to
# configure outside a repository would be wrong for a release archive. Absent git, the
# field says so instead of guessing.

set(MIKO_BUILD_TARGET "${CMAKE_SYSTEM_PROCESSOR}-${CMAKE_SYSTEM_NAME}")
if(NOT MIKO_BUILD_TARGET MATCHES "-")
    set(MIKO_BUILD_TARGET "unknown")
endif()
if(CMAKE_CXX_COMPILER_ID)
    set(MIKO_BUILD_CXX "${CMAKE_CXX_COMPILER_ID} ${CMAKE_CXX_COMPILER_VERSION}")
else()
    set(MIKO_BUILD_CXX "unknown")
endif()

set(MIKO_BUILD_COMMIT "no-git")
find_package(Git QUIET)
if(GIT_FOUND)
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" rev-parse --short=12 HEAD
        WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
        OUTPUT_VARIABLE _miko_commit
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET
        RESULT_VARIABLE _miko_commit_rc)
    if(_miko_commit_rc EQUAL 0 AND _miko_commit)
        # Dirty means "a tracked file differs from HEAD", and only that.
        #
        # This used to be `git status --porcelain` with the output tested for non-emptiness, which
        # counts untracked files too. This repository keeps deliberately-untracked documents
        # (docs/TASK_QUEUE.md and others), so that test was true on every build: `-dirty` was
        # always appended and carried no information. A flag that is always set cannot say
        # "actually not dirty" either - it becomes decoration.
        #
        # Refreshing the index first is not optional. diff-index reads the stat cache, and a file
        # whose content is identical but whose mtime changed - a `git checkout -- <file>`, or an
        # editor save that wrote the same bytes - is reported as modified until the cache is
        # refreshed. Without this step the flag would fire for the wrong reason, which is the same
        # defect in the opposite direction.
        execute_process(
            COMMAND "${GIT_EXECUTABLE}" update-index -q --refresh
            WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
            OUTPUT_QUIET ERROR_QUIET)

        # diff-index --quiet exits 0 when the tracked tree matches HEAD and 1 when it does not, so
        # the result variable is the answer. Do not test its output for emptiness: --quiet writes
        # none either way, and that test would be vacuously false.
        execute_process(
            COMMAND "${GIT_EXECUTABLE}" diff-index --quiet HEAD --
            WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
            RESULT_VARIABLE _miko_dirty_rc
            OUTPUT_QUIET ERROR_QUIET)
        set(_miko_dirty "")
        if(NOT _miko_dirty_rc EQUAL 0)
            set(_miko_dirty "dirty")
        endif()
        set(MIKO_BUILD_COMMIT "${_miko_commit}")
        if(_miko_dirty)
            # A dirty tree means the binary is not reproducible from any commit, which
            # is worth saying in the one place a user can read it.
            set(MIKO_BUILD_COMMIT "${_miko_commit}-dirty")
        endif()
    endif()
endif()

target_compile_definitions(miko PRIVATE
    MIKO_BUILD_TARGET="${MIKO_BUILD_TARGET}"
    MIKO_BUILD_LLVM="${MIKO_LLVM_PROVENANCE}"
    MIKO_BUILD_CXX="${MIKO_BUILD_CXX}"
    MIKO_BUILD_COMMIT="${MIKO_BUILD_COMMIT}"
)

# BUILDINFO carries the same values as `key: value` lines, one per line, so it can be
# read by eye and by awk. Build type is deliberately absent: this generator is
# multi-config, so the configuration is chosen at build time and unknown at configure
# time, and a field that is right for one configuration and wrong for the next is worse
# than no field.
set(MIKO_BUILDINFO
    "version: ${MIKO_VERSION}\ntarget: ${MIKO_BUILD_TARGET}\nllvm: ${MIKO_LLVM_PROVENANCE}\ncxx-compiler: ${MIKO_BUILD_CXX}\ncommit: ${MIKO_BUILD_COMMIT}\n")
file(WRITE "${CMAKE_BINARY_DIR}/BUILDINFO" "${MIKO_BUILDINFO}")
message(STATUS "BUILDINFO: ${CMAKE_BINARY_DIR}/BUILDINFO (commit ${MIKO_BUILD_COMMIT})")

enable_testing()

# Bootstrap e2e tests drive the C compiler with clang/GNU-style flags
# (see cmake/BootstrapStage1.cmake and cmake/BootstrapC.cmake). On Windows a
# Visual Studio generator would otherwise hand them cl.exe, which neither
# understands those flags nor works without a VS dev prompt environment.
# Prefer clang when it is available - the miko --compile path already
# requires it.
set(MIKO_TEST_C_COMPILER "${CMAKE_C_COMPILER}")
if(WIN32)
    find_program(MIKO_CLANG_C_COMPILER clang)
    if(MIKO_CLANG_C_COMPILER)
        set(MIKO_TEST_C_COMPILER "${MIKO_CLANG_C_COMPILER}")
    endif()
endif()

set(MIKO_BOOTSTRAP_OUT_DIR "${CMAKE_CURRENT_BINARY_DIR}/bootstrap")

# The version policy has its own test, and it does not need a compiler or an LLVM
# installation: the policy is a pure function over a major number, so `cmake -P` drives
# it. It lives in ctest because a gate nobody runs is a comment.
add_test(NAME miko_llvm_version_gate
    COMMAND ${CMAKE_COMMAND} -P
        ${CMAKE_CURRENT_SOURCE_DIR}/cmake/tests/MikoLlvmVersionTest.cmake
)

add_test(NAME miko_version
    COMMAND miko --version
)

# `miko --version` alone asserts only that the compiler can print something and exit 0.
# It passed while printing nothing useful, and it would pass on an empty string. This
# pair checks the content instead: the binary has to agree with the BUILDINFO written
# beside it about version, target, LLVM, compiler and commit.
add_test(NAME miko_buildinfo_agrees
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/buildinfo.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Binary $<TARGET_FILE:miko>
)

add_test(NAME miko_hello_tokens
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/hello.miko --debug-tokens
)

add_test(NAME miko_hello_ast
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/hello.miko --debug-ast
)

add_test(NAME miko_hello_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/hello.miko --debug-types
)

add_test(NAME miko_control_ast
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/control.miko --debug-ast
)

add_test(NAME miko_control_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/control.miko --debug-types
)

add_test(NAME miko_functions_ast
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/functions.miko --debug-ast
)

add_test(NAME miko_functions_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/functions.miko --debug-types
)

add_test(NAME miko_loops_unary_char_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/loops_unary_char.miko --debug-types
)

add_test(NAME miko_const_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/const.miko --debug-types
)

add_test(NAME miko_arrays_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/arrays.miko --debug-types
)

add_test(NAME miko_array_assign_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/array_assign.miko --debug-types
)

add_test(NAME miko_strings_runtime_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/strings_runtime.miko --debug-types
)

add_test(NAME miko_modules_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/modules.miko --debug-types
)
set_tests_properties(miko_modules_types PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)

add_test(NAME miko_package_import_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/package_import.miko --debug-types
)
set_tests_properties(miko_package_import_types PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)

add_test(NAME miko_module_struct_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/module_struct_types.miko --debug-types
)
set_tests_properties(miko_module_struct_types PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)

add_test(NAME miko_structs_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/structs.miko --debug-types
)

add_test(NAME miko_const_assign_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/const_assign_error.miko;--debug-types"
        "-DEXPECTED_ERROR=cannot assign to const variable 'answer'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_array_index_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/array_index_error.miko;--debug-types"
        "-DEXPECTED_ERROR=array index must be an integer"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_array_const_assign_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/array_const_assign_error.miko;--debug-types"
        "-DEXPECTED_ERROR=cannot assign to const array variable 'nums'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_array_length_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/array_length_error.miko;--debug-types"
        "-DEXPECTED_ERROR=cannot initialize variable 'nums' of type '[i32; 4]' with array of type '[i32; 3]'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_module_private_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/module_private_error.miko;--debug-types"
        "-DEXPECTED_ERROR=module alias 'math' does not export function 'pick_low'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)
set_tests_properties(miko_module_private_error PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)

add_test(NAME miko_module_alias_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/module_alias_error.miko;--debug-types"
        "-DEXPECTED_ERROR=duplicate import alias 'core'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)
set_tests_properties(miko_module_alias_error PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)

add_test(NAME miko_struct_field_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/struct_field_error.miko;--debug-types"
        "-DEXPECTED_ERROR=struct 'Point' has no field 'z'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_struct_missing_field_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/struct_missing_field_error.miko;--debug-types"
        "-DEXPECTED_ERROR=missing field 'y' for struct 'Point'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_hello_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/hello.miko --run
)
set_tests_properties(miko_hello_run PROPERTIES
    PASS_REGULAR_EXPRESSION "30"
)

add_test(NAME miko_control_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/control.miko --run
)
set_tests_properties(miko_control_run PROPERTIES
    PASS_REGULAR_EXPRESSION "0\n1\n2\nthree\n4"
)

add_test(NAME miko_functions_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/functions.miko --run
)
set_tests_properties(miko_functions_run PROPERTIES
    PASS_REGULAR_EXPRESSION "30"
)

add_test(NAME miko_loops_unary_char_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/loops_unary_char.miko --run
)
set_tests_properties(miko_loops_unary_char_run PROPERTIES
    PASS_REGULAR_EXPRESSION "8\ntrue\n-8\nA"
)

add_test(NAME miko_const_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/const.miko --run
)
set_tests_properties(miko_const_run PROPERTIES
    PASS_REGULAR_EXPRESSION "42"
)

add_test(NAME miko_arrays_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/arrays.miko --run
)
set_tests_properties(miko_arrays_run PROPERTIES
    PASS_REGULAR_EXPRESSION "10\n30\n60"
)

add_test(NAME miko_array_assign_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/array_assign.miko --run
)
set_tests_properties(miko_array_assign_run PROPERTIES
    PASS_REGULAR_EXPRESSION "10\n99\n40"
)

add_test(NAME miko_strings_runtime_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/strings_runtime.miko --run
)
set_tests_properties(miko_strings_runtime_run PROPERTIES
    PASS_REGULAR_EXPRESSION "hello world\n11\ntrue\ntrue\n4"
)

add_test(NAME miko_string_functions_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/string_functions.miko --run
)
set_tests_properties(miko_string_functions_run PROPERTIES
    PASS_REGULAR_EXPRESSION "hello miko"
)

add_test(NAME miko_args_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/args.miko --run -- left right
)
set_tests_properties(miko_args_run PROPERTIES
    PASS_REGULAR_EXPRESSION "2\nleft:right"
)

add_test(NAME miko_modules_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/modules.miko --run
)
set_tests_properties(miko_modules_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "10\n3\n7\n9\n4\nhello miko"
)

add_test(NAME miko_package_import_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/package_import.miko --run
)
set_tests_properties(miko_package_import_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "15"
)

add_test(NAME miko_module_struct_types_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/module_struct_types.miko --run
)
set_tests_properties(miko_module_struct_types_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "30"
)

add_test(NAME miko_structs_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/structs.miko --run
)
set_tests_properties(miko_structs_run PROPERTIES
    PASS_REGULAR_EXPRESSION "10\n20\n30"
)

add_test(NAME miko_enums_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/enums.miko --debug-types
)

add_test(NAME miko_module_enums_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/module_enums.miko --run
)
set_tests_properties(miko_module_enums_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "true\nbanana\napple"
)

add_test(NAME miko_enums_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/enums.miko --run
)
set_tests_properties(miko_enums_run PROPERTIES
    PASS_REGULAR_EXPRESSION "true\nfalse\ngreen\nblue\ntrue\nblue"
)

add_test(NAME miko_vec_basics_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/vec_basics.miko --debug-types
)

add_test(NAME miko_vec_basics_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/vec_basics.miko --run
)
set_tests_properties(miko_vec_basics_run PROPERTIES
    PASS_REGULAR_EXPRESSION "0\n3\n60\n99\n139\n2\n99\n0\n1\nroute\n5"
)

add_test(NAME miko_strings_builtins_types
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/strings_builtins.miko --debug-types
)

add_test(NAME miko_strings_builtins_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/strings_builtins.miko --run
)
set_tests_properties(miko_strings_builtins_run PROPERTIES
    PASS_REGULAR_EXPRESSION "1234\n-42\n2.5\ntrue\nfalse\nHi\n8193\n7\n4\n-1\ntrue\nfalse\n4"
)

add_test(NAME miko_std_string_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/std_string.miko --run
)
set_tests_properties(miko_std_string_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "hello miko\nhello\nhello\nMIKO\nmiko\n3\nb\na-b-c\nmiKO miKO\ntrue\ntrue\ntrue\n4\nababab\nokim\n007\n7..\ntrue\nfalse\nx!y"
)

add_test(NAME miko_std_math_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/std_math.miko --run
)
set_tests_properties(miko_std_math_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "10\n7\n9\n10\n6\n12\n1024\ntrue\n2.5\n2.5\n1.5\n4\n2\n3\n3\n7"
)

add_test(NAME miko_std_collections_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/std_collections.miko --run
)
set_tests_properties(miko_std_collections_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "0\n2\n100\ntrue\nfalse\n95\ntrue\nfalse\n1\nmissing\n4\n-1\n2\n2\nhits"
)

add_test(NAME miko_sys_io_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/sys_io.miko --run
)
set_tests_properties(miko_sys_io_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "file-ok\ntrue\nfalse\nthis goes to stderr\ndone"
)

add_test(NAME miko_clock_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/examples/clock.miko --run
)
set_tests_properties(miko_clock_run PROPERTIES
    PASS_REGULAR_EXPRESSION "true\n6765\ntrue\ncompile-like workload took [0-9]+ ms"
)

add_test(NAME miko_enum_unknown_member_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/enum_unknown_member_error.miko;--debug-types"
        "-DEXPECTED_ERROR=enum 'Color' has no member 'Purple'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_vec_type_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/vec_type_error.miko;--debug-types"
        "-DEXPECTED_ERROR=cannot push 'string' into vec of type 'vec<i32>'"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_vec_index_error
    COMMAND ${CMAKE_COMMAND}
        -DCOMMAND_PATH=$<TARGET_FILE:miko>
        "-DCOMMAND_ARGS=${CMAKE_CURRENT_SOURCE_DIR}/examples/vec_index_error.miko;--run"
        "-DEXPECTED_ERROR=vec index out of bounds"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/ExpectFailure.cmake
)

add_test(NAME miko_bootstrap_lexer_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/compiler/main.miko --run
)
set_tests_properties(miko_bootstrap_lexer_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "KwFn\\|2\\|fn"
)

add_test(NAME miko_bootstrap_parser_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/compiler/main.miko --run
)
set_tests_properties(miko_bootstrap_parser_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "Program\n  Function main"
)

add_test(NAME miko_bootstrap_sema_run
    COMMAND miko ${CMAKE_CURRENT_SOURCE_DIR}/compiler/main.miko --run
)
set_tests_properties(miko_bootstrap_sema_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    PASS_REGULAR_EXPRESSION "Resolved binding a: i64"
)

add_test(NAME miko_bootstrap_codegen_c_run
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DSOURCE=examples/hello.miko
        -DOUT_PREFIX=${MIKO_BOOTSTRAP_OUT_DIR}/assert_codegen_c
        "-DEXPECTED_REGEX=#include <stdio.h>"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/AssertCFile.cmake
)
set_tests_properties(miko_bootstrap_codegen_c_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)

add_test(NAME miko_bootstrap_functions_codegen_c_run
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DSOURCE=examples/functions.miko
        -DOUT_PREFIX=${MIKO_BOOTSTRAP_OUT_DIR}/assert_functions
        "-DEXPECTED_REGEX=long long add.*long long a, long long b"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/AssertCFile.cmake
)
set_tests_properties(miko_bootstrap_functions_codegen_c_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)


add_test(NAME miko_bootstrap_functions_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)

add_test(NAME miko_bootstrap_control_codegen_c_run
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DSOURCE=examples/control.miko
        -DOUT_PREFIX=${MIKO_BOOTSTRAP_OUT_DIR}/assert_control
        "-DEXPECTED_REGEX=while .*i < 5"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/AssertCFile.cmake
)
set_tests_properties(miko_bootstrap_control_codegen_c_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)

add_test(NAME miko_bootstrap_control_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_NAME=control
        -DEXPECTED_OUTPUT=three
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)


add_test(NAME miko_bootstrap_structs_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_NAME=structs
        -DEXPECTED_OUTPUT=30
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)


add_test(NAME miko_bootstrap_arrays_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_NAME=arrays
        -DEXPECTED_OUTPUT=60
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)

add_test(NAME miko_bootstrap_array_assign_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_NAME=array_assign
        -DEXPECTED_OUTPUT=99
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)


add_test(NAME miko_bootstrap_strings_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_NAME=strings_runtime
        -DEXPECTED_OUTPUT=hello.world
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)

add_test(NAME miko_bootstrap_string_functions_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_NAME=string_functions
        -DEXPECTED_OUTPUT=hello.miko
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)

add_test(NAME miko_bootstrap_args_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_NAME=args
        "-DPROGRAM_ARGS=left;right"
        -DEXPECTED_OUTPUT=left:right
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)

# enum compiled through the self-hosted miko->C pipeline (stage1).
add_test(NAME miko_bootstrap_enum_stage1_c_e2e
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_NAME=enum_stage1
        -DEXPECTED_OUTPUT=true.green.blue.true.a :: b
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapC.cmake
)



add_test(NAME miko_bootstrap_compiler_main_c_syntax
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_SOURCE=compiler/main.miko
        -DBOOTSTRAP_PREFIX=stage1_main
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapSyntax.cmake
)

add_test(NAME miko_bootstrap_lexer_c_syntax
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_SOURCE=compiler/lexer.miko
        -DBOOTSTRAP_PREFIX=stage1_lexer
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapSyntax.cmake
)

add_test(NAME miko_bootstrap_parser_c_syntax
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_SOURCE=compiler/parser.miko
        -DBOOTSTRAP_PREFIX=stage1_parser
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapSyntax.cmake
)

add_test(NAME miko_bootstrap_sema_c_syntax
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_SOURCE=compiler/sema.miko
        -DBOOTSTRAP_PREFIX=stage1_sema
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapSyntax.cmake
)

add_test(NAME miko_bootstrap_type_c_syntax
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_SOURCE=compiler/type.miko
        -DBOOTSTRAP_PREFIX=stage1_type
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapSyntax.cmake
)

add_test(NAME miko_bootstrap_codegen_c_c_syntax
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}
        -DBOOTSTRAP_SOURCE=compiler/codegen_c.miko
        -DBOOTSTRAP_PREFIX=stage1_codegen_c
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapSyntax.cmake
)

add_test(NAME miko_bootstrap_stage0_stage1_stage2_smoke
    COMMAND ${CMAKE_COMMAND}
        -DMIKO_EXE=$<TARGET_FILE:miko>
        -DC_COMPILER=${MIKO_TEST_C_COMPILER}
        -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
        -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}/stage-chain
        "-DSTAGE1_SMOKE_SOURCE:STRING=examples/functions.miko"
        "-DSTAGE1_SMOKE_EXPECTED:STRING=30"
        "-DSTAGE1_SELF_SOURCE:STRING=compiler/main.miko"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapStage1.cmake
)
# This smoke test now also enforces the strongest bootstrap criterion: the
# generated C of stage1 and stage2 must be byte-identical across every
# compiler module (a true byte-fixed-point / self-hosting invariant).

set_tests_properties(
    miko_bootstrap_lexer_c_syntax
    miko_bootstrap_parser_c_syntax
    miko_bootstrap_sema_c_syntax
    miko_bootstrap_type_c_syntax
    PROPERTIES TIMEOUT 90
)

set_tests_properties(miko_bootstrap_codegen_c_c_syntax PROPERTIES TIMEOUT 240)
set_tests_properties(miko_bootstrap_stage0_stage1_stage2_smoke PROPERTIES TIMEOUT 420)

# LLVM self-hosting chain. The compiler is written in miko twice: codegen_c
# emits C, codegen_ll emits textual LLVM IR. The LLVM chain is verified
# separately because it compiles the whole program as a single IR module (so
# cross-module calls resolve by signature) rather than one C file per module.
#
# The assertion that makes this self-hosting rather than "it runs": the IR
# emitted by the LLVM-built compiler (stage2) is byte-identical to the IR it
# emits one generation later (stage3).
if(MIKO_ENABLE_LLVM)
    add_test(NAME miko_bootstrap_llvm_self_hosting
        COMMAND ${CMAKE_COMMAND}
            -DMIKO_EXE=$<TARGET_FILE:miko>
            -DCLANG_EXE=${MIKO_TEST_C_COMPILER}
            -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
            -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}/llvm-chain
            "-DLLVM_SAMPLE_SOURCE:STRING=examples/structs.miko"
            "-DLLVM_SAMPLE_EXPECTED:STRING=10"
            -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BootstrapLLVM.cmake
    )
    set_tests_properties(miko_bootstrap_llvm_self_hosting PROPERTIES TIMEOUT 900)

    # A miko program written the way a user would write one - not a special
    # build hook - compiles the whole compiler, and the result is used to
    # compile another program and checked against the interpreter.
    add_test(NAME miko_llvm_driver_builds_compiler
        COMMAND ${CMAKE_COMMAND}
            -DMIKO_EXE=$<TARGET_FILE:miko>
            -DCLANG_EXE=${MIKO_TEST_C_COMPILER}
            -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
            -DBOOTSTRAP_OUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}/driver-build
            "-DDRIVER_PROBE_SOURCE:STRING=examples/arrays_ir.miko"
            "-DDRIVER_PROBE_EXPECTED:STRING=60"
            -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/DriverBuildsCompiler.cmake
    )
    set_tests_properties(miko_llvm_driver_builds_compiler PROPERTIES TIMEOUT 900)

    # Builds a miko.exe that is itself written in miko, and proves it is a fixed
    # point: the IR it emits recompiles to byte-identical IR. Only the very first
    # .ll comes from the C++ stage0; everything after that uses the binary this
    # test produced, so the C++ compiler is not needed to compile miko.
    add_test(NAME miko_llvm_selfhosted_miko_exe
        COMMAND ${CMAKE_COMMAND}
            -DMIKO_EXE=$<TARGET_FILE:miko>
            -DCLANG_EXE=${MIKO_TEST_C_COMPILER}
            -DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
            -DOUTPUT_DIR=${MIKO_BOOTSTRAP_OUT_DIR}/miko-exe
            "-DSMOKE_SOURCE:STRING=examples/arrays_ir.miko"
            "-DSMOKE_EXPECTED:STRING=60"
            -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/BuildMikoExe.cmake
    )
    set_tests_properties(miko_llvm_selfhosted_miko_exe PROPERTIES TIMEOUT 900)

    # Differential test suite: every case in tests/diff/ is run by the
    # interpreter, the C++ backend and the self-hosted compiler, and each one
    # must match the case's hand-written .expected file. Unlike the golden-file
    # tests above this catches two implementations that disagree with each
    # other, which is how the `for`-loop, short-circuit, i64-literal and escape
    # defects were found.
    #
    # dist/miko is spelled with a generator expression rather than a literal
    # `.exe`: the artifact has no suffix on Unix, and a hardcoded `dist/miko.exe`
    # made every one of these tests fail on Linux with "compiler not found".
    # No SKIP_RETURN_CODE. The harness exits 78 (ENV_UNREADY) when a prerequisite such as
    # clang or the self-hosted compiler is missing, and that distinction is worth keeping -
    # but ctest renders 78 as "Skipped" and returns 0, so the distinction was bought with a
    # green run over zero measurements. tools/ctest-run.ps1 keeps both: the harness still
    # returns 78, ctest sees exit 1, and the output still says ENV_UNREADY plus the command
    # that would fix it. A reader can tell the two apart; ctest cannot call it a pass.
    #
    # This replaced SKIP_RETURN_CODE 78, which stayed in place here for months while the
    # safety net was a "Skipped" grep in gate.yml - a net made of whoever remembered to add
    # it, at whichever call site they were editing.
    add_test(NAME miko_difftest
        COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
            -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/difftest.ps1
            -Next "build the self-hosted compiler: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot ."
            -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
            -CppCompiler $<TARGET_FILE:miko>
            -SelfCompiler ${CMAKE_CURRENT_SOURCE_DIR}/dist/$<IF:$<PLATFORM_ID:Windows>,miko.exe,miko>
            -WorkDir ${MIKO_BOOTSTRAP_OUT_DIR}/difftest
            -TimeoutMs 60000
    )
    set_tests_properties(miko_difftest PROPERTIES TIMEOUT 1800)

    # Behavioural bootstrap check. `miko_llvm_selfhosted_miko_exe` above only
    # compares IR text between two generations, which stays green even when the
    # compiler that IR produces crashes on every input. This one compiles the
    # compiler with itself and then requires each generation to compile the
    # whole tests/diff suite correctly.
    #
    # -Generations 3, not 2: convergence is asserted between adjacent generations,
    # and one pair cannot distinguish a diverging compiler from a stale starting
    # artifact - both show up as a single disagreeing pair. bootstrap.ps1 rejects
    # fewer than three generations for that reason.
    # Same wrapper, same reason as miko_difftest above: bootstrap exits 78 when the start
    # compiler is missing, and that has to read as a failure with a nameable cause rather
    # than as a skip that returns 0.
    add_test(NAME miko_bootstrap_behaviour
        COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
            -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/bootstrap.ps1
            -Next "build the self-hosted compiler: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot ."
            -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
            -StartCompiler ${CMAKE_CURRENT_SOURCE_DIR}/dist/$<IF:$<PLATFORM_ID:Windows>,miko.exe,miko>
            -Generations 3
            -WorkDir ${MIKO_BOOTSTRAP_OUT_DIR}/bootstrap-behaviour
    )
    set_tests_properties(miko_bootstrap_behaviour PROPERTIES TIMEOUT 3600)
endif()

# P0 stdlib gate, registered outside the LLVM block on purpose. It sits on its own
# label so `ctest -L p0-stdlib` runs exactly this and `ctest -L` never mixes it into
# the bootstrap chain, and so a build configured with MIKO_ENABLE_LLVM=OFF still has
# the gate wired: which defects are open is a property of the frontend, not of which
# backend this machine's build happens to include.
#
# tools/stdlib-diff.ps1 runs every tests/stdlib/*.miko through three paths (the
# interpreter, the C++ compiler's IR, and the self-hosted compiler's IR) and compares
# each against its .expected. It exits 0 when all cases pass, the number of failing
# cases otherwise, and 78 when a compiler it was told to use is missing. That third
# code is why both compilers are named explicitly here rather than auto-discovered:
# "the harness could not run" and "the language is wrong" have to stay distinguishable
# in CI, and an explicit path turns a missing dist/miko.exe into 78 instead of a
# silent fallback to whatever build/miko.exe happens to be lying around.
#
# This test expects exit 0 and nothing else. It used to be documented here as EXPECTED
# TO FAIL with three defects listed against the ledger, and both halves of that were
# wrong: the failures were not three defects, they were one capability boundary plus
# three harness artifacts. The harness passed `self.ll` - a file name - as the self
# compiler's output *prefix*, and compiler/main_ll.miko appends `.ll`, so the IR landed
# in `self.ll.ll` while the assertion looked for `self.ll`. That column could not report
# anything but FAIL, so the "defects" it counted were a property of the instrument.
#
# Two rules follow from that, and they are why this comment no longer lists anything:
#
#   1. No expected-failure constant here. An `exit code == 3` assertion would have
#      codified the broken measurement and then had to be updated by whoever fixed it,
#      which is exactly the way a fixed-point literal rots.
#   2. A capability boundary is not a defect. `vec<T>` has no self-hosted lowering by
#      decision (P0-STD-003, route c: wait for generics, ROADMAP #12). It is declared in
#      the case metadata (`backends=interp,cpp-llvm` in tests/stdlib/vec.expected) and in
#      docs/STDLIB_API.md, and the harness reports UNEXPECTED-PASS if an engine the case
#      declared out of scope starts passing. A ledger entry could never do that: ledger
#      entries must be deletable, capability boundaries never are.
#
# tools/known-defects.psd1 remains the single source of truth for actual defects and is
# not restated here, because two lists of open defects drift and then disagree about how
# many there are.
#
# The harness keeps its scratch output under out/stdlib-diff (git-ignored) by default.
# WORKING_DIRECTORY is the repo root because the script resolves tests/stdlib, dist/ and
# the example imports relative to it. Each run rebuilds a shadow stdlib root (a copy of
# stdlib/ plus tests/stdlib/fixtures/) and refuses to report a verdict if the copy does
# not match its source, so an adversarial fixture is importable without writing into
# stdlib/ itself.
#
# An exit code of n>0 is the number of disagreeing cases (real defects plus unexpected
# passes). dist/miko is spelled with a generator expression because the artifact has no
# suffix on Unix, which is also why the harness no longer hardcodes `.exe`.
#
# Through tools/ctest-run.ps1, so exit 78 - "a compiler it was told to use is missing" -
# arrives at ctest as a failure carrying the reason and the fix, instead of as a skip that
# returns 0. That third code is why the two compilers are named explicitly rather than
# auto-discovered, and the distinction survives the wrapper: the harness still says 78.
# Through run-in-vs-env.ps1 because the self column now validates its IR, which means this harness
# invokes clang, which means it needs a C toolchain that can find its headers. Without the wrapper
# every case reports environment-unready - and environment-unready is counted separately from a
# pass precisely so that "this column did not run today" cannot be read as "this column is fine
# today". Both of those print something reassuring, which is why they must not be confused.
add_test(NAME miko_stdlib_diff
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/run-in-vs-env.ps1
        -Next "build the self-hosted compiler and provide a C toolchain: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot . (and install the VS C++ tools or set MIKO_CC)"
        -Target ${CMAKE_CURRENT_SOURCE_DIR}/tools/stdlib-diff.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -CppCompiler $<TARGET_FILE:miko>
        -SelfCompiler ${CMAKE_CURRENT_SOURCE_DIR}/dist/$<IF:$<PLATFORM_ID:Windows>,miko.exe,miko>
)
set_tests_properties(miko_stdlib_diff PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS p0-stdlib
)

# ---------------------------------------------------------------- harness self-tests
#
# Three tests about the instruments, not about the language: the packaging checker, the
# linker-name parser, and the bootstrap case classifier. They are registered here so that
# "exists and is run" are the same statement; a test that is only ever run by hand from a
# shell is a test that is absent while looking present, which is the failure this project
# keeps rediscovering.
#
# No SKIP_RETURN_CODE in this block, deliberately and as a rule. ctest renders exit 78 as
# "Skipped" and returns 0, so a missing prerequisite becomes a green run over zero
# measurements. Every script here exits 1 when its prerequisite is absent and prints the
# command that supplies it. Excluding a test is a decision made on the command line
# (ctest -LE packaging, ctest -LE harness-selftest), which a log shows, rather than a
# return code, which is invisible.
#
# Two labels rather than one because they fail for unrelated reasons and are worth
# disabling separately: `packaging` needs only a build tree, `harness-selftest` needs the
# self-hosted compiler for one of its two members.
add_test(NAME miko_doctor_linker_parse
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/doctor-linker-parse-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Doctor $<TARGET_FILE:miko>
)
set_tests_properties(miko_doctor_linker_parse PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 180
    LABELS harness-selftest
)

add_test(NAME miko_bootstrap_classification
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/bootstrap-classification-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -StartCompiler ${CMAKE_CURRENT_SOURCE_DIR}/dist/$<IF:$<PLATFORM_ID:Windows>,miko.exe,miko>
)
set_tests_properties(miko_bootstrap_classification PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 420
    LABELS harness-selftest
)

# The install step is run by the wrapper, not by a prerequisite the caller has to arrange.
# A packaging check whose input is "a populated prefix" is a check that runs when someone
# remembers; this one builds the prefix from the build tree it is given.
add_test(NAME miko_package_install
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/package-install-check.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -BuildDir ${CMAKE_BINARY_DIR}
        -Config $<CONFIG>
)
set_tests_properties(miko_package_install PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS packaging
)

# The other half of the packaging question, and the reason the label has two members. The
# test above asks "does a correct prefix pass"; this one asks "does an incorrect prefix
# fail". Only together do they say the checker discriminates: a checker whose every
# assertion was inverted would pass the first and be silent about it.
add_test(NAME miko_package_check_goes_red
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/package-check-red-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -BuildDir ${CMAKE_BINARY_DIR}
        -Config $<CONFIG>
)
set_tests_properties(miko_package_check_goes_red PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS packaging
)

# docs/UNINSTALL.md tells a reader how to uninstall by hand, because there is no uninstall
# rule. That advice is worth printing only if it is true, so it is asserted: every manifest
# entry exists, every installed file is in the manifest, deleting what it lists leaves no
# files behind, and a second install to a different prefix replaces the record rather than
# merging it. The last one matters most - a manifest that accumulated two prefixes would make
# "delete what it lists" destroy an install the reader was not touching, and the doc says so.
add_test(NAME miko_install_manifest
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/install-manifest-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -BuildDir ${CMAKE_BINARY_DIR}
        -Config $<CONFIG>
)
set_tests_properties(miko_install_manifest PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS packaging
)

# The release job publishes SHA256SUMS beside the archives and calls it a provenance record.
# A record nobody checks is decoration, so the property is asserted instead of trusted: a
# one-byte change to one archive is detected and named, the untouched archive in the same set
# still verifies, and a listed-but-absent file fails rather than being skipped.
#
# Deliberately platform-neutral. The release job uses sha256sum on ubuntu-latest, which prints
# "<hash>  <name>"; Get-FileHash prints a table with a Hash column. Comparing either tool's
# output would test the tools and break on the other platform, so this parses the file into
# (hash, name) pairs and recomputes with the framework's SHA256 - same algorithm, same digest,
# no format dependency.
#
# On `packaging` because both lanes run that label. A new label nothing runs would reproduce
# the exact defect this round was about: present in the list, absent from the evidence.
add_test(NAME miko_checksums_detect_tampering
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/checksums-tamper-test.ps1
)
set_tests_properties(miko_checksums_detect_tampering PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 120
    LABELS packaging
)

# ---- package self-bootstrap (T91) ------------------------------------------------
#
# "From a release package, Miko can compile Miko" is the project's headline claim, and until
# this test nothing in the repository checked it: tools/bootstrap.ps1 runs its ladder inside a
# full checkout, with src/ and a C++ compiler present. A change that made the shipped compiler
# depend on either would pass every existing gate and break the one thing the project exists
# for. The harness assembles a release-shaped package outside any checkout and runs three
# generations inside it.
#
# On its OWN label, not `harness-selftest`, because that label's semantic is "needs no
# compiler" - the two tests there run against a build tree alone. This one needs
# dist/miko.exe and a C toolchain that can find its headers, so putting it in
# `harness-selftest` would make a label that means one thing mean two, and the next reader
# would filter for the cheap label and accidentally get the expensive test.
#
# 900 s, measured: 412 s on a current-artifact package, 420 s with TMP redirected into the
# checkout. The floor is a little over 2x the measurement, so a slower runner does not turn
# into a flake while a hang still ends the run.
#
# No SKIP_RETURN_CODE, following the rule stated above this block. The harness exits 78 when
# the isolation check cannot be satisfied or no clang exists; through ctest-run.ps1 that
# arrives as a failure carrying ENV_UNREADY and the fix, not as a silent skip that returns 0.
add_test(NAME miko_package_selfbootstrap
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/release-self-bootstrap.ps1
        -Next "build the self-hosted compiler and provide a C toolchain: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot ."
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -SourceRepo ${CMAKE_CURRENT_SOURCE_DIR}
        -Generations 3
)
set_tests_properties(miko_package_selfbootstrap PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS package-selfbootstrap
)

# The negative controls, on the same label. Cheap tier only by default (the isolation refusals,
# milliseconds each): -Full adds NC-1, NC-3 and NC-4, which need a --self each and put the whole
# suite over ten minutes. The cheap tier is not a weaker test - it is the tier whose cases are
# all semantically-related refusals - but NC-4 is the isolation proof, so the file itself says
# to run -Full before shipping a change to the gate.
add_test(NAME miko_package_selfbootstrap_red
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/release-self-bootstrap-red-test.ps1
        -Next "build the self-hosted compiler: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot ."
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_package_selfbootstrap_red PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 1200
    LABELS package-selfbootstrap
)

# The containment test: the gate must not assemble anything release.yml does not ship.
# Registered on `harness-selftest` rather than with the gate above, because it needs nothing -
# it parses release.yml and compares sets, in well under a second. A test whose cost is one
# file read belongs with the other instrument tests.
add_test(NAME miko_package_assembly_contains
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/package-assembly-contains-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_package_assembly_contains PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 120
    LABELS harness-selftest
)

# T102: the shipped compiler must be able to report what it is, and package-check must notice
# when it cannot.
#
# Separate from miko_package_check_goes_red above because that test's subject is a
# `cmake --install` prefix, whose binary is the C++ driver - and the C++ driver answers
# --version from a compile-time constant without opening any file. So it cannot exercise the
# release package's provenance behaviour at all; a suite built on it would report the release
# path as covered while testing the other binary.
#
# This one assembles a package around the SELF-HOSTED compiler, in the layout release.yml
# produces, and asserts three directions: the release shape reports its version and is accepted;
# a root-BUILDINFO-only package (what every archive shipped before T102) is refused with a
# message naming the binary's "unknown"; and two provenance files that disagree are refused with
# the disagreeing version named.
#
# On `packaging` because it needs no compiler but dist/miko, and because that label already
# carries "is the packaged tree complete and self-consistent" - which is exactly this question.
# No SKIP_RETURN_CODE, following the rule stated above this block.
add_test(NAME miko_release_provenance
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/release-provenance-test.ps1
        -Next "build the self-hosted compiler: pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot ."
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_release_provenance PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 180
    LABELS packaging
)

# T91b: an incomplete Windows SDK must be named, not reported as "no C compiler".
#
# The defect: clang's MSVC driver takes the newest directory under Include\ by NAME without
# checking that it is complete, so on a multi-version layout whose newest directory lacks
# ucrt\ it searches that directory and reports 'stdio.h' file not found - which reads as
# "this machine has no C compiler" when the truth is "an incomplete SDK version was
# selected". WindowsSdkDir and WindowsSDKVersion do not override the choice (measured).
#
# The test injects stub compilers rather than fixture SDK trees, and that is a measured
# decision rather than a shortcut: clang reads KitsRoot10 from the registry and ignores every
# environment variable that might redirect it, so a fixture SDK cannot influence what clang
# does. What CAN be injected is the compiler - and the link script learns about the SDK only
# from the messages clang prints. A stub emitting the exact diagnostics therefore exercises
# the real logic on any machine, broken or not. See the test's header.
#
# On `harness-selftest` because it needs no compiler and no build tree: the stubs are written
# by the test. Cheap (~1 s). No SKIP_RETURN_CODE, per the rule stated above this block.
add_test(NAME miko_link_sdk_diagnosis
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/link-sdk-diagnosis-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_link_sdk_diagnosis PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 180
    LABELS harness-selftest
)

# The registration itself is asserted, because "registered" is the property that keeps the
# other three from silently disappearing. Reading it back through ctest -N is the point:
# the question is what ctest sees, not what this file intends. A test removed from a list
# and a test that no longer runs are the same thing to everyone downstream.
add_test(NAME miko_harness_tests_are_registered
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/harness-tests-registered.ps1
        -BuildDir ${CMAKE_BINARY_DIR}
        -Config $<CONFIG>
)
set_tests_properties(miko_harness_tests_are_registered PROPERTIES
    WORKING_DIRECTORY ${CMAKE_BINARY_DIR}
    TIMEOUT 120
    LABELS harness-selftest
)

# The proof that the wrapper's mapping works, and the reason the removal of the three
# SKIP_RETURN_CODE 78 properties is a verified change rather than a claim. It builds its own
# throwaway CMake project around a script that exits 78 and requires ctest to report Failed
# with ENV_UNREADY and next: still in the output.
#
# Its two groups of assertions guard different things, which is worth being precise about:
#   "Skipped" absent      guards the property. If SKIP_RETURN_CODE 78 is ever put back on
#                         any test, this is what notices - a skip is the only way ctest
#                         renders 78 as anything other than a failure.
#   ENV_UNREADY / next:   guards the wrapper. Someone rewriting the mapping, or dropping the
#                         reason to tidy the output, removes the reader's ability to tell
#                         "environment incomplete" from "language wrong" without turning any
#                         test red - except this one.
add_test(NAME miko_env_unready_is_not_a_skip
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-no-silent-skip-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_env_unready_is_not_a_skip PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS harness-selftest
)

# The lane's own red proof: a real defect - a fixture whose function body is never closed,
# plus a case that imports it - has to arrive at ctest as Failed with the module named in the
# compiler's diagnostic. Two layers, and the second is why it exists: the harness reporting a
# defect has been covered for months, while "a failing column becomes a non-zero exit rather
# than a Skipped one" is what this round found untested.
#
# Both compilers point at the target's binary. The question is what the lane does with a
# failure, not whether the self-hosted compiler is current, so this must not wait on a stage0
# rebuild - the assertion would then be about the wrong thing and would go red whenever the
# self-hosted artefact is merely stale.
add_test(NAME miko_stdlib_diff_lane_goes_red
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/stdlib-diff-lane-red-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -CppCompiler $<TARGET_FILE:miko>
        -SelfCompiler $<TARGET_FILE:miko>
)
set_tests_properties(miko_stdlib_diff_lane_goes_red PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 600
    LABELS harness-selftest
)

# Every example in the repository is executed, or says in writing why it only compiles.
#
# Until this existed, difftest collected tests/diff plus examples/*_error.miko - the negatives -
# and the positive examples were in no list at all. So the code a reader is pointed at as
# documentation had the status of prose: present, plausible, unverified. The stdlib seat found
# four documentation claims this round whose only problem was that nobody had run them.
#
# Turning it on found one immediately: examples/enum_stage1.miko took i64 parameters and compared
# them against an enum, and had not compiled for as long as it sat in no list. Fixed, and its
# .expected is now the proof it runs.
#
# Runs against the target's binary rather than dist/, because the question is whether the
# examples work, not whether the self-hosted compiler is current. Waiting on stage0 would make
# this red whenever that artefact is merely stale, which is a different claim.
add_test(NAME miko_examples_run
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/examples-gate.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Compiler $<TARGET_FILE:miko>
)
set_tests_properties(miko_examples_run PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS harness-selftest
)

# And the proof it can report a failure at all. A green that cannot be red is not a measurement,
# so this drives the real gate against scratch repositories one defect at a time: no marker, a
# wrong expectation, empty output against an empty expectation, a shape that does not match, an
# empty glob, a compile-only marker with no reason, and one that does not compile. Each must exit
# non-zero and name the case, because failing for some other reason is a different red.
#
# Its first case is a healthy repository that must pass - which is what caught the gate's own
# scratch-directory defect, since the compiler cannot write LLVM IR under %TEMP% and the scratch
# repositories live there.
add_test(NAME miko_examples_gate_goes_red
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/examples-gate-red-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Compiler $<TARGET_FILE:miko>
)
set_tests_properties(miko_examples_gate_goes_red PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS harness-selftest
)

# The self column used to accept "exit 0 and a .ll on disk" as its whole verdict, and the self
# backend writes IR for symbols it never defines while reporting success - measured, clang then
# refuses that IR with "use of undefined value". So that column could say PASS about IR that does
# not compile, which is what a fail-open looks like from the outside.
#
# The column now validates through Test-MikoIr, the same implementation ircheck.ps1 and
# difftest.ps1 use. This test is what makes that call more than decoration: it drives the real
# harness with a stub compiler that exits 0 and writes IR clang rejects, and requires the run to go
# red with its own ir-invalid count. A wrong flag, a path that never matches, or a status the
# summary forgets to count all still print "9/9 pass", which is why this exists.
#
# Its control half requires the same case to pass when it declares ir=unvalidated, because
# prune_failopen genuinely tests this behaviour: a declared skip is allowed, a silent one is not.
add_test(NAME miko_stdlib_diff_reports_failopen
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/stdlib-diff-ir-invalid-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -CppCompiler $<TARGET_FILE:miko>
)
set_tests_properties(miko_stdlib_diff_reports_failopen PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS harness-selftest
)

# A gate that can only be observed passing has not been shown to be able to fail. The environment
# check is the hard case, because a machine with Visual Studio installed is always ready - so
# Get-MikoEnv has -Mode off, which strips the SDK/CRT variables and makes "no environment"
# reproducible on purpose.
#
# This asserts three things, and the third is the one worth the test: the mode produces an Unready
# state, every problem carries a fix, and the wrapper refuses to run the target at all. A wrapper
# that printed the right words and then ran anyway would pass everything else.
#
# It caught a real defect on its first run: run-in-vs-env.ps1 was calling Get-MikoEnv with
# -SkipControl, skipping the only probe that can tell "the environment was prepared" from "the
# environment was reported as prepared", so it could not notice a stripped environment.
add_test(NAME miko_env_off_mode_goes_unready
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/env-off-mode-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_env_off_mode_goes_unready PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS harness-selftest
)

# The wrapper declares -RepoRoot, so PowerShell binds it there and the target would never see it.
# The target then falls back to its own default, which is usually the same directory - so nothing
# looks wrong, and only naming a *different* root shows the difference. That is the shape of a
# dropped argument: a confident answer about a tree the caller did not name.
#
# Every argument is asserted, not just -RepoRoot, including one the wrapper knows nothing about: the
# next argument to be eaten will be whichever parameter the wrapper grows. Verified to go red by
# pointing a copy of the wrapper at the wrong root - the other three assertions still passed, so the
# failure is specific rather than a blanket red.
add_test(NAME miko_env_forwards_arguments
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/passthrough-args-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_env_forwards_arguments PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS harness-selftest
)

# A contract between a committed C++ caller and a committed shell script. src/main.cpp:1330 calls
# `miko-link --print-cc`; the implementation of that flag was committed three days later than the
# caller, and in between HEAD was broken while every reading taken in the dirty working tree looked
# fine - the working tree contains both halves.
#
#   committed script --print-cc  ->  clang: error: unknown argument: (exit 1)
#   working tree, same command   ->  the compiler path                   (exit 0)
#
# The existing doctor test asserts the linker parser, which --print-cc does not go through. Verified
# red against the pre-fix script.
add_test(NAME miko_link_script_answers_print_cc
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/link-script-print-cc-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_link_script_answers_print_cc PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS harness-selftest
)

# miko doctor's `link:` line comes from running the link script with --print-cc. The caller in
# src/main.cpp:1330 was committed while that flag stayed uncommitted for three days, and doctor
# printed "no compiler found" while a compiler was present and working. Nothing went red: the parse
# test that exists asserts the `linker:` line, which --print-cc does not go through, and doctor's own
# exit status stayed 0 in the dirty working tree because both halves were present there.
#
# Two states, deliberately not merged. "no compiler found" has two causes and collapsing them makes
# the failure unreportable: ENV_UNREADY (this machine has no compiler - an environment fact, exit 78)
# versus LINK_PROBE_UNSUPPORTED (a compiler is present and the script does not answer the flag - a
# defect here, exit 1). The discriminator is asked of the environment, not inferred from doctor's own
# output: asking the broken thing to describe its own brokenness is how the two got confused.
#
# All three branches verified: named compiler -> 0; half-feature with clang -> 1; half-feature with
# clang removed from PATH -> 78.
add_test(NAME miko_doctor_names_link_compiler
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/doctor-link-line-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Doctor $<TARGET_FILE:miko>
)
set_tests_properties(miko_doctor_names_link_compiler PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS harness-selftest
)

# ---------------------------------------------------------------- performance invariants
#
# bench.ps1 documents three tiers and says of T1, in its own header, "These gate CI". They
# did not: nothing registered the harness, so the assertion that high performance is real
# rather than claimed ran only when somebody remembered to run it by hand. A gate that is
# not wired is a claim with a test's name on it.
#
# What is registered is T1 only - deterministic invariants: the collector's byte identity
# (alloc - free == live) and the shape of peak RSS as the workload grows. Both are ratios and
# identities, not durations, so a slow or loaded machine cannot make them fail. T2 and T3 are
# reported and never gated, for the reason BUILD.md gives: a gate that flakes gets bypassed,
# and a bypassed gate is worse than none because it still looks like coverage.
#
# -SkipRatio and -SkipTiming keep this to T1. The compiler is passed explicitly so the
# measurement names the binary that produced it instead of finding whichever build happened
# to be lying around.
#
# Through ctest-run.ps1 because bench.ps1 exits 78 when its environment is not ready, and
# that has to arrive as a failure that keeps its reason.
#
# Through run-in-vs-env.ps1 because the native build needs a C toolchain that can find its
# headers, and ctest does not provide one. Measured before this wrapper existed: the test failed
# with "fatal error: 'stdio.h' file not found", because CMake does not call vcvars64 and the LLVM
# official installer relies on the Windows SDK being on the environment. The wrapper is tracked
# rather than local so that the environment a reading was taken in travels with the reading; on
# POSIX it degenerates to simply running the target, since the C library headers are already in
# the compiler's search path.
#
# It also fails loudly (ENV_UNREADY, exit 78) when the environment cannot be prepared, instead of
# running bench without it: a measurement taken under an environment nobody set is worse than no
# measurement, because it looks like one.
add_test(NAME miko_bench_t1
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/run-in-vs-env.ps1
        -Next "install the Visual Studio C++ build tools, or point MIKO_CC at an llvm-mingw clang, so that the C toolchain can find stdio.h"
        -Target ${CMAKE_CURRENT_SOURCE_DIR}/tools/bench.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Compiler $<TARGET_FILE:miko>
        -SkipRatio
        -SkipTiming
)
set_tests_properties(miko_bench_t1 PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 1800
    LABELS perf
)

# The runtime's own resource tests: allocation accounting, mutex and thread teardown, and the
# collector's behaviour when marking cannot be trusted (it must leak rather than free, because
# a block missing from a lookup set looks exactly like garbage). Each source is compiled and
# run under the environment it needs, so the knob that proves a mode works and the run that
# proves the default is sane come from identical code.
#
# Registered here rather than only runnable by hand for the same reason as bench: a test that
# nobody wires is absent while looking present.
#
# Through ctest-run.ps1 + run-in-vs-env.ps1 since T83. It used to run bare, and in a bare shell
# on Windows `clang` cannot find stdio.h - the official LLVM installer relies on the Windows SDK
# being on the environment and CMake does not call vcvars64. Measured: this test failed with
# "fatal error: 'stdio.h' file not found" and had been red in the perf label for as long as
# anyone could remember, which is worse than not having it: a permanently red test in a label of
# five hides the other four going red.
#
# The same fix as miko_bench_t1 and miko_bench_xlang, deliberately, rather than a private one.
add_test(NAME miko_runtime_resource
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/run-in-vs-env.ps1
        -Next "install the Visual Studio C++ build tools, or point MIKO_CC at an llvm-mingw clang, so that the C toolchain can find stdio.h"
        -Target ${CMAKE_CURRENT_SOURCE_DIR}/tools/runtime-resource-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_runtime_resource PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 1800
    LABELS perf
)

# ---------------------------------------------------------------- cross-language benchmarks
#
# A separate test from miko_bench_t1 on purpose. That test's contract is deterministic
# memory invariants, and its -SkipRatio -SkipTiming exist so it never measures time.
# Adding timing to it would make one green cover two different things, which is F6.
# This one's name says what it does: build the benchmarks, then compare them.
#
# Split into two because the full sweep is not a small test. Measured on this host:
# nine benchmarks x five columns x seven rounds takes 6-8 minutes, and one test that
# long is a test people start skipping. The _miko half keeps the Miko column plus the
# assertions that only need it; the _compare half runs the four comparators at the CI
# round count.
#
# The CI tier runs 3 rounds, not 9, and bench-xlang.ps1 tightens or widens its ledger
# tolerance to match: a 3-round spread is measurably wider than a 9-round one, so
# reusing one tolerance for both would be a threshold nobody calibrated.
# tools/xlang-dispersion.ps1 produces the numbers behind that table.
#
# Build first, then measure: the assertions include "every artifact exists and runs"
# (H0), which is the check that would have caught this project's own measurement of a
# binary that had never been built.
add_test(NAME miko_bench_xlang_miko
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/run-in-vs-env.ps1
        -Next "install the Visual Studio C++ build tools, or point MIKO_CC at an llvm-mingw clang, so that the C toolchain can find stdio.h"
        -Target ${CMAKE_CURRENT_SOURCE_DIR}/tools/build-xlang.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Compiler $<TARGET_FILE:miko>
        -SkipGo -SkipRust -SkipC
)
set_tests_properties(miko_bench_xlang_miko PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS perf
)

# The comparators. Builds the full matrix itself rather than depending on what
# miko_bench_xlang_miko left behind: that test builds with -SkipGo -SkipRust -SkipC,
# which stamps those columns as 'skipped' in out/xlang/build.json, and H4 then reads
# that stamp and fails every comparator for not being at its declared level. Two tests
# sharing one manifest means the second one asserts against the first one's flags.
#
# Building both sides costs about 90 s once; running them out of order, or alone, must
# give the same answer, and this is what makes that true.
add_test(NAME miko_bench_xlang_compare
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/run-in-vs-env.ps1
        -Next "install Go (go), Rust (rustc) and a C compiler (gcc and/or clang), or run only miko_bench_xlang_miko"
        -Target ${CMAKE_CURRENT_SOURCE_DIR}/tools/build-xlang.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Compiler $<TARGET_FILE:miko>
)
set_tests_properties(miko_bench_xlang_compare PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS perf
)

# The comparison itself, after the build. Separate tests because ctest runs one
# COMMAND per test and the assertions need the whole matrix present; chaining them in
# one command string would make the exit code ambiguous.
add_test(NAME miko_bench_xlang_compare_assert
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ctest-run.ps1
        -Script ${CMAKE_CURRENT_SOURCE_DIR}/tools/run-in-vs-env.ps1
        -Next "run tools/build-xlang.ps1 first"
        -Target ${CMAKE_CURRENT_SOURCE_DIR}/tools/bench-xlang.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
        -Rounds 3
        -CiTier
)
set_tests_properties(miko_bench_xlang_compare_assert PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS perf
    DEPENDS miko_bench_xlang_compare
)

# The assertions about the assertions. Registers the negative controls and the
# resolver self-test next to the tests they guard, so "the guard was never seen to
# fail" stays a fact about the past rather than a permanent condition.
add_test(NAME miko_xlang_negative_controls
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/xlang-negative-controls.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_xlang_negative_controls PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS harness-selftest
)

add_test(NAME miko_compiler_find
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/compiler-find-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_compiler_find PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS harness-selftest
)

# ---------------------------------------------------------------- installation
#
# What a release package contains, defined once.
#
# The release workflow assembles the same layout by hand today (release.yml, "Assemble
# the package"), and a hand-written list in a workflow drifts from the build system the
# moment either changes. MIKO_INSTALL_FILES below is the list; install() consumes it,
# tools/package-check.ps1 asserts against it, and CPack archives whatever install()
# placed, so no third copy exists to fall out of step.
#
# The layout is flat on purpose, and it is not cosmetic: the compiler resolves
# runtime/miko_runtime.c when linking and stdlib/core/*.miko for imports, both relative
# to itself. Those paths have to hold in the installed tree or the binary is inert.
set(MIKO_INSTALL_FILES
    "miko-link.sh"
    "runtime/miko_runtime.c"
    "runtime/miko_runtime.h"
    "miko.toolchain"
)
if(WIN32)
    # The Windows link script is a .bat; the Unix one is not shipped there, and vice
    # versa. Listing both unconditionally would install a file whose extension the shell
    # on that platform cannot use, and a package that contains a broken entry point is
    # worse than one that omits it.
    list(REMOVE_ITEM MIKO_INSTALL_FILES "miko-link.sh")
    list(APPEND MIKO_INSTALL_FILES "miko-link.bat")
endif()

# Root, not bin/, and that is not a style choice. The compiler resolves
# runtime/miko_runtime.c when linking and stdlib/core/*.miko for imports relative to
# itself, so a binary in bin/ with runtime/ at the root finds neither: the package would
# install cleanly and then fail on the first program. The installed tree has to have the
# shape the compiler expects, and tools/package-check.ps1 fails when the two disagree.
install(TARGETS miko RUNTIME DESTINATION ".")

# The link script and toolchain descriptor. In a checkout the descriptor lives in dist/
# and names dist/miko-link.bat, because the compiler resolves the name it reads relative to
# the working directory. In a package the script sits beside the binary, so the descriptor
# has to name the bare file name instead. The two contents differ, so the installed one is
# generated here rather than copied from the checkout.
#
# This was a release blocker until it was generated. dist/miko.toolchain is not tracked by
# git and nothing produced it, so install(FILES dist/miko.toolchain ...) failed on any
# clean clone - "file INSTALL cannot find ... dist/miko.toolchain" - and the only reason it
# ever worked here is that a hand-made copy was sitting in the working tree. Found by
# tools/package-install-check.ps1 installing into a scratch prefix from a clean worktree,
# which is the shape of a fresh clone.
if(WIN32)
    set(MIKO_TOOLCHAIN_SCRIPT "miko-link.bat")
    install(PROGRAMS dist/miko-link.bat DESTINATION ".")
else()
    set(MIKO_TOOLCHAIN_SCRIPT "miko-link.sh")
    install(PROGRAMS dist/miko-link.sh DESTINATION ".")
endif()
file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/miko.toolchain" "${MIKO_TOOLCHAIN_SCRIPT}\n")
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/miko.toolchain" DESTINATION ".")

# The checkout needs its own copy, with different content, and the difference is the point:
# the compiler runs the name it reads relative to the working directory, so from a checkout
# (where the scripts live in dist/ and commands are run from the repo root) the name has to
# be "dist/miko-link.bat", while in a package the script sits beside the binary and the name
# is bare. .gitignore has said "dist/ holds ... the generated toolchain pointer" all along;
# what was missing was the thing that generates it. Without this, a clean clone configures
# and builds and then cannot link anything: dist/miko.exe reports NO_LINKER, and the only
# reason it worked here is that a hand-made copy was sitting in the tree untracked.
#
# Written unconditionally rather than when absent, so it cannot go stale against the
# platform or drift from what it is supposed to name.
if(WIN32)
    file(WRITE "${CMAKE_CURRENT_SOURCE_DIR}/dist/miko.toolchain" "dist/miko-link.bat\n")
else()
    file(WRITE "${CMAKE_CURRENT_SOURCE_DIR}/dist/miko.toolchain" "dist/miko-link.sh\n")
endif()
install(FILES runtime/miko_runtime.c runtime/miko_runtime.h DESTINATION runtime)
install(DIRECTORY stdlib/core DESTINATION stdlib)

# The compiler's own sources, which --self reads, and the documents a package should
# carry. Optional on purpose: a source tarball built where a doc is missing should not
# fail to configure, but whatever is present must land.
install(DIRECTORY compiler/ DESTINATION compiler FILES_MATCHING PATTERN "*.miko")
foreach(_doc README.md BUILD.md TUTORIAL.md BOOTSTRAP.md ROADMAP.md LICENSE)
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/${_doc}")
        install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/${_doc}" DESTINATION ".")
    endif()
endforeach()
install(DIRECTORY tests DESTINATION "." OPTIONAL)

# BUILDINFO describes the build that produced the binary, so it belongs with the binary
# rather than in a doc directory nobody reads.
#
# TWO names for the same content, because two different readers look for different names and
# neither can be taught the other's from here:
#
#   BUILDINFO       what tools/buildinfo.ps1 and tools/difftest.ps1 read, and what the build
#                   tree carries. Correct name for the *development* binary.
#   miko.buildinfo  what the self-hosted compiler itself reads. compiler/main_ll.miko's
#                   build_info_field searches "miko.buildinfo", "dist/miko.buildinfo",
#                   "build/miko.buildinfo", "dist/BUILDINFO", "build/BUILDINFO" - and NOT a
#                   bare root "BUILDINFO". Measured 2026-12-14: a package containing only
#                   BUILDINFO reports `miko unknown / commit: unknown`, while the identical
#                   bytes under miko.buildinfo report the version and commit correctly.
#
# Before this, install() shipped only the name the compiler does not read, so an installed
# tree carried version information it could not report. That is worse than carrying none: a
# package with no provenance says "nothing is recorded", which is a true statement about it,
# while this one said nothing was recorded while holding the record.
#
# Both files are written from the same MIKO_BUILDINFO string, so they cannot disagree. That is
# the same one-source-of-truth property this file already relies on for the compile definition,
# the file on disk and CPACK_PACKAGE_VERSION. A second literal here would be a second thing to
# forget to bump.
install(FILES "${CMAKE_BINARY_DIR}/BUILDINFO" DESTINATION ".")
file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/miko.buildinfo" "${MIKO_BUILDINFO}")
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/miko.buildinfo" DESTINATION ".")

# The install manifest is what a user has instead of an uninstaller. CPack has no
# uninstall target and inventing one from a generated script is the kind of half-finished
# convenience that breaks on the first upgrade; the honest answer is to say so and point
# at the manifest. cmake_install.cmake records every file, so removal is mechanical.
install(FILES
    "${CMAKE_CURRENT_SOURCE_DIR}/docs/UNINSTALL.md"
    DESTINATION "."
    OPTIONAL)

# ---------------------------------------------------------------------- CPack
#
# Version comes from MIKO_VERSION, the same variable --version and BUILDINFO read, so a
# bump cannot reach one and miss the others. tools/package-check.ps1 asserts the package
# name and the binary agree, because "the same variable" is a claim worth testing rather
# than trusting.
set(CPACK_PACKAGE_NAME "miko")
set(CPACK_PACKAGE_VERSION "${MIKO_VERSION}")
set(CPACK_PACKAGE_DESCRIPTION_SUMMARY "miko, a self-hosted statically typed language")
set(CPACK_PACKAGE_VENDOR "miko")
set(CPACK_GENERATOR "TGZ;ZIP")
set(CPACK_PACKAGE_FILE_NAME
    "miko-${MIKO_VERSION}-${CMAKE_SYSTEM_NAME}-${CMAKE_SYSTEM_PROCESSOR}")
# The install tree is the package: no component split, because a package that can be
# installed in pieces can be installed incompletely, and this binary needs its runtime
# next to it to do anything at all.
set(CPACK_MONOLITHIC_INSTALL ON)
include(CPack)

# --- the C bootstrap lane, labelled so it can be run as a lane ------------------------------
#
# Why a label and not a rule. The C backend and the serialised tree format were out of sync for
# two days (docs/T32_C_BOOTSTRAP_DESYNC.md). The defect was visible in every _c_* test the whole
# time, and nobody saw it because the lane was never run as a lane: individual tests were run, and
# the two LLVM self-hosting tests were run often, but nothing executed this set together. A rule
# saying "run the suite" is what already existed and is what failed.
#
# Measured cost of running it as a lane on this tree: 23 tests. The full -LE perf suite is 2183 s,
# of which 1580 s is the two LLVM self-hosting tests, and those have no part in detecting this
# defect class. `ctest -L bootstrap-c` is the cheap instrument.
#
# The names are listed explicitly rather than matched by pattern, because ctest labels are assigned
# per test and there is no pattern form. The list is defended by a floor in
# tools/harness-tests-registered.ps1: if a test is added to this lane and not named here, the count
# changes and that assertion fails. A list that can silently lose a member is the same defect as a
# test that can silently stop running.
# One list. These 18 are the tests that actually compile C, check its syntax, or assert on the
# generated .c file. Two things were removed from this neighbourhood and the reason is recorded in
# docs/ENVIRONMENT.md §16 so that a future reader who remembers a test named "structs_codegen_c_run"
# finds out what happened to it instead of concluding they misremembered:
#
#   - five *_codegen_c_run tests were deleted: each asserted a single fragment of the generated C,
#     which always goes red when that fragment is removed, so the assertion could not distinguish a
#     defective product from a correct one. Verified covered by e2e tests that are green on the fixed
#     tree and red on the pinned defective one (84a93dc).
#   - the separate `bootstrap-c-text` label was removed with them. Three *_codegen_c_run tests remain
#     and are labelled bootstrap-c like the rest: they now read the .c file (T38-A), and two of the
#     three were measured to fail under a fixture-relevant injection whose removal is not the
#     assertion itself (T38-B, non-tautological). The third is a plain existence sentinel.
set(MIKO_BOOTSTRAP_C_LANE
    miko_bootstrap_functions_c_e2e
    miko_bootstrap_control_c_e2e
    miko_bootstrap_structs_c_e2e
    miko_bootstrap_arrays_c_e2e
    miko_bootstrap_array_assign_c_e2e
    miko_bootstrap_strings_c_e2e
    miko_bootstrap_string_functions_c_e2e
    miko_bootstrap_args_c_e2e
    miko_bootstrap_enum_stage1_c_e2e
    miko_bootstrap_compiler_main_c_syntax
    miko_bootstrap_lexer_c_syntax
    miko_bootstrap_parser_c_syntax
    miko_bootstrap_sema_c_syntax
    miko_bootstrap_type_c_syntax
    miko_bootstrap_codegen_c_c_syntax
    miko_bootstrap_codegen_c_run
    miko_bootstrap_functions_codegen_c_run
    miko_bootstrap_control_codegen_c_run
)
foreach(_miko_c_test IN LISTS MIKO_BOOTSTRAP_C_LANE)
    set_tests_properties(${_miko_c_test} PROPERTIES LABELS "bootstrap-c;fast")
endforeach()
add_test(NAME miko_lane_labels_do_not_swallow_each_other
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/lane-labels-disjoint-test.ps1
        -BuildDir ${CMAKE_BINARY_DIR}
        -Config $<CONFIG>
)
set_tests_properties(miko_lane_labels_do_not_swallow_each_other PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 300
    LABELS harness-selftest
)

# A gate must not dirty the tree by re-recording what it already recorded. The ledger writer already
# skips when the evidence is unchanged; this keeps that property from decaying silently, because the
# failure mode is invisible - the tree is dirty, and the reason looks like a code change.
# The identity line tells a reader which binary a difftest verdict came from. It is only useful if it
# survives its own failure: the first version took the whole run down with it, and a run that printed
# no summary is indistinguishable from one that crashed. The injected-failure case is the main
# assertion for that reason - on a working machine the failure path has no natural trigger.
# A stale ledger entry and a failing program are different findings, and one counter for both makes
# "delete a record" look like "the code broke". This asserts the split, and asserts it with a non-zero
# count - a field only ever checked at zero is passed by a field that is never incremented.
# The rules for expect-failure registrations must be enforced by something a test can trigger. A case
# marked as expected to fail, without a reason that must appear in its output, is satisfied by a case
# that does not compile - it stays green while the thing it guards stops existing. A constraint with no
# test is a comment.
add_test(NAME miko_runtime_resource_registry_rules
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/runtime-resource-registry-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_runtime_resource_registry_rules PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    LABELS "harness-selftest"
)
add_test(NAME miko_ledger_stale_is_not_a_failure
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ledger-stale-multibackend-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_ledger_stale_is_not_a_failure PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    LABELS "harness-selftest"
)
add_test(NAME miko_difftest_identity_line
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/difftest-identity-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_difftest_identity_line PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    LABELS "harness-selftest"
)
add_test(NAME miko_ledger_write_is_idempotent
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/ledger-idempotence-test.ps1
        -RepoRoot ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(miko_ledger_write_is_idempotent PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    LABELS "harness-selftest"
)
add_test(NAME miko_codegen_assertions_can_fail
    COMMAND pwsh -NoProfile -File ${CMAKE_CURRENT_SOURCE_DIR}/tools/assert-sensitivity-test.ps1
        -BuildDir ${CMAKE_BINARY_DIR}
        -Config $<CONFIG>
)
set_tests_properties(miko_codegen_assertions_can_fail PROPERTIES
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    TIMEOUT 900
    LABELS harness-selftest
)
