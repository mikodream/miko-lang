@echo off
rem miko link step: clang over the generated .ll plus the C runtime.
rem
rem Optimization level defaults to -O2; set MIKO_OPT to override it (e.g. -O0 when
rem debugging codegen). With no level clang stays at -O0, which measured ~3.9x
rem slower than -O2 on a 50M-iteration integer loop.
rem
rem Usage: miko-link.bat <input.ll> <output.exe>
rem
rem This deliberately does not involve Visual Studio. An earlier version found
rem vswhere, called vcvars64.bat and let clang drive the MSVC toolchain, which tied
rem the released compiler to an install nobody else necessarily has and made the
rem Windows build impossible to reproduce away from Visual Studio. clang carries its
rem own linker and, with llvm-mingw, its own C runtime and headers, so the whole
rem Windows toolchain can be one directory that does not care what else is installed.
rem
rem What is needed: any clang that can link a Windows executable. LLVM's own
rem installer works when the Windows SDK is present; llvm-mingw works on its own.
rem
rem Nothing here sets an architecture. The compiler emits IR with no target triple,
rem and this script links it for the machine it runs on, so the same script and the
rem same IR serve x64 and arm64.
setlocal EnableDelayedExpansion

if "%MIKO_OPT%"=="" set "MIKO_OPT=-O2"

rem MIKO_CC set by the user wins, then a clang on PATH, then the usual places
rem either toolchain installs itself. MIKO_CC being explicit matters: a user with
rem two clangs needs a way to say which one without editing PATH.
if defined MIKO_CC if exist "%MIKO_CC%" goto :have_cc

where clang.exe >nul 2>nul
if not errorlevel 1 (
    for /f "usebackq delims=" %%i in (`where clang.exe`) do (
        if not defined MIKO_CC set "MIKO_CC=%%i"
    )
)
if defined MIKO_CC goto :have_cc

for %%d in (
    "%ProgramFiles%\LLVM\bin\clang.exe"
    "%ProgramFiles%\llvm-mingw\bin\clang.exe"
    "C:\llvm-mingw\bin\clang.exe"
    "%USERPROFILE%\llvm-mingw\bin\clang.exe"
) do (
    if not defined MIKO_CC if exist %%d set "MIKO_CC=%%~d"
)
if not defined MIKO_CC (
    echo miko: no clang found. >&2
    echo miko: install llvm-mingw or LLVM, put clang on PATH, or set MIKO_CC to it. >&2
    exit /b 1
)

:have_cc

rem --print-cc exists so that `miko doctor` can report the compiler this script would
rem actually use, instead of reimplementing the search order above and drifting from it.
rem One order, one place: anything that needs to know asks here.
if "%~1"=="--print-cc" (
    echo %MIKO_CC%
    exit /b 0
)

rem The runtime source sits beside this script in a release package and at the
rem repository root in a checkout. Resolve it relative to the script first, then
rem the working directory, so both layouts link.
set "MIKO_RUNTIME="
if exist "%~dp0runtime\miko_runtime.c" set "MIKO_RUNTIME=%~dp0runtime\miko_runtime.c"
if not defined MIKO_RUNTIME if exist "runtime\miko_runtime.c" set "MIKO_RUNTIME=runtime\miko_runtime.c"
if not defined MIKO_RUNTIME (
    echo miko: cannot find runtime\miko_runtime.c beside the link script or in the working directory >&2
    exit /b 1
)

rem -g is what asks clang to keep debug information. The IR carries DWARF metadata
rem on its own, and some clang builds turn that into .debug_* sections regardless,
rem but Apple's clang does not, which is why the macOS release jobs produced
rem executables with no debug info while Linux and Windows did not. Passing it
rem everywhere makes the three platforms agree, at about 10% binary size (261632 to
rem 289280 bytes on the sample program).
rem
rem ---- LTO, off by default: MIKO_LTO=1 ---------------------------------------------
rem
rem Why it exists. The generated .ll calls the C runtime across a translation unit
rem boundary, so a hot runtime function cannot be inlined - miko_char_at in a tight
rem loop is a real call per character. Measured on a 20-million-call loop that
rem inlines the call: 36.0 ms before, 31.2 ms after (1.15x). The bounds check inside
rem miko_char_at survives byte for byte, which was checked because exit() is noreturn
rem and an optimiser is entitled to delete the path that reaches it.
rem
rem Why it is OFF. `-flto` without `-fuse-ld=lld` does not degrade, it FAILS:
rem
rem     clang: error: LTO requires -fuse-ld=lld
rem
rem Measured on this host with LLVM 22. Either flag alone is not enough, and lld is
rem not guaranteed: LLVM's installer carries it, llvm-mingw carries it, but a user
rem who points MIKO_CC at a clang from another source may not have it. Turning LTO
rem on by default would turn "miko compiles on your machine" into "miko compiles if
rem your clang happens to ship a linker", which is the same class of dependency this
rem script was written to remove from Visual Studio (see the header comment).
rem
rem So the default link line is unchanged, byte for byte. This is a release-behaviour
rem change only for people who ask for it, and the way to un-ask is to unset MIKO_LTO
rem - the same shape as MIKO_OPT above.
set "MIKO_LTO_FLAGS="
if defined MIKO_LTO if not "%MIKO_LTO%"=="0" set "MIKO_LTO_FLAGS=-flto -fuse-ld=lld"

rem ---- run the link, and diagnose one specific failure -------------------------------
rem
rem The link is attempted exactly as before. Only if it fails AND the failure is a
rem missing standard header do we add anything, and what we add is a sentence - never a
rem different command line.
rem
rem The defect this addresses (T91b, measured 2026-12-14 on this host):
rem
rem   Include\10.0.28000.0   has km\ shared\ um\  but NO ucrt\      <- newest by name
rem   Include\10.0.26100.0   complete
rem
rem   clang's MSVC driver takes the newest DIRECTORY NAME and does not check whether it
rem   is complete. Neither WindowsSdkDir nor WindowsSDKVersion overrides that - measured.
rem   So clang searches 28000, finds no ucrt\, and reports
rem
rem       fatal error: 'stdio.h' file not found
rem
rem   which reads as "this machine has no C compiler". It has one. It selected an
rem   incomplete SDK directory. A wrong diagnosis is the defect; the missing header is
rem   the symptom.
rem
rem Why this DIAGNOSES rather than FALLS BACK to the complete 26100, which is
rem implementable (measured: setting INCLUDE and LIB to the 26100 paths makes the link
rem succeed). Falling back would require pointing INCLUDE at MSVC's include directory,
rem because ucrt\corecrt.h needs vcruntime.h and that ships with Visual Studio, not with
rem the SDK - measured: SDK-only INCLUDE fails with "'vcruntime.h' file not found".
rem That is precisely the Visual Studio dependency this script's header says was
rem deliberately removed. Quietly reintroducing it, on a code path nobody asked for,
rem to work around a diagnosis problem, would be the same class of mistake as the
rem vcvars call that header describes.
rem
rem The preference order below is T101, and it is a decision rather than a fallback chain
rem that happens to work. Stated as an order with a reason, because a silent switch would make
rem a build reproducible on one machine and not on another:
rem
rem   1. The target clang chooses by default - the MSVC ABI on an LLVM-installer clang, the GNU
rem      ABI on an llvm-mingw clang. Always tried first. Whatever a bare `clang` on this machine
rem      would produce is what this script produces, which is the whole point of a link script
rem      that refuses to invent a toolchain (see the header).
rem   2. GNU (x86_64-w64-windows-gnu), ONLY when step 1 failed for a missing-SDK reason AND a
rem      56 ms probe shows the GNU sysroot is actually usable. The user is told, always.
rem
rem Why GNU is not preferred outright, even though it needs no Windows SDK: it needs a
rem mingw-w64 sysroot instead, and the LLVM installer does not carry one. Measured 2026-12-14:
rem the GNU triple resolves headers out of C:\mingw64 on this host purely because that
rem directory exists, and forcing --sysroot at a nonexistent path reproduces the same
rem 'stdio.h' file not found. So "GNU is self-sufficient" is true only of a machine that
rem already has a mingw sysroot - preferring it would relocate the dependency rather than
rem remove it, and would do so for every user including the ones whose MSVC path works.
rem
rem Why a probe rather than assuming: the fallback must promise only what it can deliver. If
rem the probe fails, the user gets the T91b diagnosis, which is correct for their situation.
rem A fallback that switched and then failed with a second, different error would be worse
rem than no fallback: two failures, neither naming the real cause.
rem
rem What this does NOT do: replace the diagnosis. When the MSVC path fails, the reason is
rem printed whether or not the fallback rescued the build. A user whose link silently used a
rem different ABI than every other machine in their team would otherwise never learn why.
rem
rem The two ABIs are not interchangeable for a shipped artefact, which is why step 1 stays
rem first: measured, the same compiler IR linked MSVC-ABI is 669696 bytes and GNU-ABI is
rem 212480, and both are self-contained (each runs with PATH stripped). Different binaries that
rem agree on IR - so the fallback is safe for development and should not become the default.
rem
rem `call` before the compiler, because MIKO_CC is user-settable and may name a batch file.
rem
rem A .bat invoked without `call` transfers control instead of returning: its `exit /b`
rem leaves the CALLER, so this script would stop at the compiler's exit code and never reach
rem the diagnosis below. Measured 2026-12-14 - a .bat MIKO_CC made the whole diagnostic
rem unreachable, which looked like "the diagnosis does not work" rather than "the invocation
rem form is wrong for this kind of MIKO_CC".
rem
rem `call` on a real .exe is a no-op (measured: clang.exe via call returns control normally
rem and the output is captured), so this is free for the overwhelmingly common case and
rem correct for the other one. The alternative - documenting "MIKO_CC must not be a .bat" -
rem would be a constraint with no observable reason, of exactly the kind that gets violated
rem and then blamed on the script.
call "%MIKO_CC%" %MIKO_OPT% %MIKO_LTO_FLAGS% -g -w "%~1" "%MIKO_RUNTIME%" -o "%~2"
set "MIKO_LINK_RC=%ERRORLEVEL%"
if "%MIKO_LINK_RC%"=="0" exit /b 0

rem Only a missing standard header is diagnosed. Every other failure is passed through
rem untouched, because a diagnostic that fires on unrelated failures is noise, and noise
rem teaches readers to skip this script's output.
set "MIKO_INCLOG=%TEMP%\miko-link-inc-%RANDOM%%RANDOM%.txt"
set "MIKO_UCRTLOG=%TEMP%\miko-link-ucrt-%RANDOM%%RANDOM%.txt"
rem Same `call` reasoning as the link line above: MIKO_CC may be a .bat.
call "%MIKO_CC%" -c "%MIKO_RUNTIME%" -o nul -v > "%MIKO_INCLOG%" 2>&1

rem Two-stage findstr over FILES rather than echo-ing each line into a pipe.
rem
rem The obvious form - `for /f ... do ( echo %%L | findstr ... && set ... )` - is wrong here
rem twice over, and both ways were measured on 2026-12-14:
rem
rem   1. A path containing a closing parenthesis terminates the parenthesised block. The
rem      real SDK lives under "C:\Program Files (x86)\..." - so the loop body ended at
rem      "(x86)" and the assignment never ran.
rem   2. echo-ing a line that itself contains double quotes and backslashes re-quotes it
rem      through the pipe, so the pattern stops matching.
rem
rem Filtering the FILE sidesteps both: no per-line echo, and no block for a ")" to close.
findstr /i /c:"ignoring nonexistent directory" "%MIKO_INCLOG%" > "%MIKO_UCRTLOG%" 2>nul
if errorlevel 1 goto :miko_no_sdk_diagnosis
findstr /i /c:"ucrt" "%MIKO_UCRTLOG%" > "%MIKO_UCRTLOG%.2" 2>nul
if errorlevel 1 goto :miko_cleanup_no_diagnosis
set "MIKO_UCRTLINE="
for /f "usebackq delims=" %%L in ("%MIKO_UCRTLOG%.2") do if not defined MIKO_UCRTLINE set "MIKO_UCRTLINE=%%L"
del "%MIKO_INCLOG%" "%MIKO_UCRTLOG%" "%MIKO_UCRTLOG%.2" >nul 2>&1
goto :miko_have_sdk_diagnosis

:miko_no_sdk_diagnosis
del "%MIKO_INCLOG%" "%MIKO_UCRTLOG%" >nul 2>&1
exit /b %MIKO_LINK_RC%

:miko_cleanup_no_diagnosis
del "%MIKO_INCLOG%" "%MIKO_UCRTLOG%" "%MIKO_UCRTLOG%.2" >nul 2>&1
exit /b %MIKO_LINK_RC%

:miko_have_sdk_diagnosis
if not defined MIKO_UCRTLINE exit /b %MIKO_LINK_RC%

rem Recover the directory clang CHOSE from clang's own output, rather than scanning the
rem disk and guessing. Scanning would be a second opinion about which version is newest,
rem and a second opinion that disagrees with clang is worse than none: the message would
rem name a directory that is not the one that caused the failure.
rem
rem MIKO_UCRTLINE looks like (the quotes are part of the line):
rem   ignoring nonexistent directory "C:\...\Windows Kits\10\Include\10.0.28000.0\ucrt"
set "MIKO_SDKINC=!MIKO_UCRTLINE:*directory =!"
set "MIKO_SDKINC=!MIKO_SDKINC:~1,-1!"
set "MIKO_VERDIR=!MIKO_SDKINC:\ucrt=!"
for %%A in ("!MIKO_VERDIR!") do set "MIKO_SDKVER=%%~nxA"
rem The Include\ directory three levels up: <root>\Include\<version> -> <root>\Include
for %%A in ("!MIKO_VERDIR!\..") do set "MIKO_INCDIR=%%~fA"

>&2 echo miko: the link failed because the Windows SDK headers are incomplete.
>&2 echo miko:
>&2 echo miko:   clang selected:  !MIKO_VERDIR!
>&2 echo miko:   which has no:   ucrt\
>&2 echo miko:
>&2 echo miko: This is not a missing C compiler. A clang was found at "!MIKO_CC!" and it
>&2 echo miko: ran; it picked the newest directory under Include\ and that directory is
>&2 echo miko: incomplete. clang does not check for completeness and does not let
>&2 echo miko: WindowsSDKVersion override the choice - so it searched a directory that has
>&2 echo miko: no C runtime headers and reported 'stdio.h' file not found.
>&2 echo miko:
>&2 echo miko: To fix it, do one of these:
>&2 echo miko:
>&2 echo miko:   1. Repair or remove the incomplete SDK version. Everything under
>&2 echo miko:      !MIKO_INCDIR!\!MIKO_SDKVER!\ belongs to one SDK
>&2 echo miko:      install; a complete one has ucrt\, um\, shared\ and winrt\.
>&2 echo miko:
>&2 echo miko:   2. Run from a Visual Studio developer prompt (vcvars64.bat). It sets
>&2 echo miko:      INCLUDE and LIB explicitly, which takes precedence over clang's own
>&2 echo miko:      search and masks this selection.
>&2 echo miko:
>&2 echo miko:   3. Use llvm-mingw instead, which carries its own C runtime and headers
>&2 echo miko:      and does not read the Windows SDK at all. Set MIKO_CC to its clang.
>&2 echo miko:

rem ---- T101: retry with the GNU ABI, but only if it can actually work -----------------
rem
rem Reached only when the MSVC path failed because the SDK headers were incomplete. The order
rem and the why are stated at the link line above; this is the second step of it.
rem
rem The probe comes BEFORE the promise. A fallback that switches and then fails produces two
rem errors, neither naming the real cause - strictly worse than the one good diagnosis above.
rem So: compile one trivial translation unit with the GNU triple. 56 ms measured. If it fails,
rem the GNU sysroot is not usable on this machine and the diagnosis above stands alone.
set "MIKO_GNU_FLAGS=--target=x86_64-w64-windows-gnu"
set "MIKO_GNU_PROBE=%TEMP%\miko-gnu-probe-%RANDOM%%RANDOM%.c"
set "MIKO_GNU_PROBEOBJ=%TEMP%\miko-gnu-probe-%RANDOM%%RANDOM%.o"
> "%MIKO_GNU_PROBE%" echo #include ^<stdio.h^>
>>"%MIKO_GNU_PROBE%" echo int main(void){return 0;}
call "%MIKO_CC%" %MIKO_GNU_FLAGS% -c "%MIKO_GNU_PROBE%" -o "%MIKO_GNU_PROBEOBJ%" >nul 2>&1
set "MIKO_GNU_RC=%ERRORLEVEL%"
del "%MIKO_GNU_PROBE%" "%MIKO_GNU_PROBEOBJ%" >nul 2>&1
if not "%MIKO_GNU_RC%"=="0" (
    >&2 echo miko:
    >&2 echo miko: The GNU alternative was also checked and is not usable here either, so
    >&2 echo miko: there is nothing to fall back to. The incomplete SDK above is the cause.
    >&2 echo miko: A GNU target needs a mingw-w64 sysroot, which the LLVM installer does not
    >&2 echo miko: carry; installing llvm-mingw would supply one, as would fixing the SDK.
    >&2 echo miko:
    exit /b %MIKO_LINK_RC%
)

>&2 echo miko: Retrying with the GNU ABI, which does not read the Windows SDK.
>&2 echo miko: The resulting binary is NOT interchangeable with an MSVC-ABI build: measured,
>&2 echo miko: the same IR links to a different size under each ABI. It runs, and its
>&2 echo miko: self-compilation output is byte-identical, but if other machines in your team
>&2 echo miko: build MSVC-ABI then fixing the SDK above will make your builds match theirs.
rem MIKO_OPT is reused so MIKO_LTO and any user optimisation level still apply; only the
rem target is added. Appending rather than replacing keeps one place where flags are decided.
call "%MIKO_CC%" %MIKO_OPT% %MIKO_LTO_FLAGS% %MIKO_GNU_FLAGS% -g -w "%~1" "%MIKO_RUNTIME%" -o "%~2"
set "MIKO_GNU_LINK_RC=%ERRORLEVEL%"
if "%MIKO_GNU_LINK_RC%"=="0" (
    >&2 echo miko: Linked with the GNU ABI.
    >&2 echo miko:
    exit /b 0
)
>&2 echo miko: The GNU retry failed too (exit %MIKO_GNU_LINK_RC%). Both ABIs are unavailable.
>&2 echo miko:
exit /b %MIKO_LINK_RC%
