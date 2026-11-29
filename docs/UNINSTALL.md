# Uninstalling miko

## Where the binary lives, before anything else

`miko` (`miko.exe` on Windows) sits at the **root of the install**, beside `runtime/` and
`stdlib/` — not in `bin/`.

```
<prefix>/
  miko.exe
  miko-link.bat
  miko.toolchain
  BUILDINFO
  runtime/miko_runtime.c
  stdlib/core/
  compiler/
```

This matters twice over. The compiler resolves `runtime/miko_runtime.c` and
`stdlib/core/*.miko` relative to itself, so a binary in `bin/` cannot find either and the
install would be inert. And it means **putting `<prefix>/bin` on `PATH` does not find
miko** — put `<prefix>` itself on `PATH`.

One of those files is generated rather than shipped in the repository, which is worth knowing
before you go looking for it in git. `miko.toolchain` is written by CMake at configure time
and is not tracked; it holds one line naming the link script the compiler should drive. **In a
package that line is the bare file name** (`miko-link.bat`), because the script sits beside
the binary. **In a checkout it is `dist/miko-link.bat`**, because the scripts live in `dist/`
and commands are run from the repository root. The compiler runs the name it reads relative to
the working directory, so the two contents are not interchangeable.

Why it matters: without this file the compiler cannot find the link step at all. `--doctor`
prints

```
link:     miko.toolchain not found beside this binary
```

and linking then fails with `NO_LINKER`. A tree missing this file is not one that merely skips
a check — it cannot build a program. If a fresh checkout cannot link anything, look for
`miko.toolchain` before looking anywhere else.

There is no uninstaller. That is a limitation of the packaging tool rather than a
decision, and it is written here instead of being worked around badly.

CPack produces the archives, and CPack has no uninstall rule: it generates an install
script, not a script that can run backwards. The usual workaround is a generated
`uninstall.cmake` built from `install_manifest.txt`, which works for a first install and
then goes wrong in the ways that matter — it cannot know about files a new version
added, it removes directories that a second install may share, and it silently does
nothing if the manifest was overwritten. A half-working uninstaller is worse than an
honest absence, because people trust it and then find leftovers.

## What to do instead

The install writes a manifest listing every file it created, with absolute paths, one per
line. **It is written into the build tree, not into the install prefix** — a detail worth
being exact about, because looking for it under `<prefix>` and not finding it is how this
paragraph was wrong the first time it was written:

```
<build>/install_manifest.txt        e.g. build-vs-llvm/install_manifest.txt
```

Measured on a real install: 235 entries, every one absolute, every one present.

Delete what it lists, then remove the empty directories:

```sh
# review first - this is the whole record of what was installed
cat <build>/install_manifest.txt

# then remove them
xargs -a <build>/install_manifest.txt rm -f
```

One warning about that manifest, which the recipe above inherits: it describes **the most
recent install into that build tree**, not the current contents of a prefix. Install to a
prefix, then install again to a different one, and the file now lists only the second. If
you are uninstalling an older prefix, check the paths before deleting anything — every
entry is absolute, so a stale manifest points at the *other* prefix and `xargs` will happily
remove files there.

A package extracted from an archive (the TGZ or ZIP in a release) needs no manifest at
all: it is a self-contained directory, so delete the directory and nothing else was
touched. This is the common case, and it is why the archives are the recommended way to
install miko.

## What is not removed

Nothing outside the prefix is written, so nothing outside it needs removing. The
compiler keeps no cache, no registry entry, no per-user configuration and no state
directory; it reads its runtime, standard library and sources from the directory it
lives in, by relative path.

If you set `MIKO_CC`, `MIKO_OPT`, `MIKO_TOOLCHAIN` or `MIKO_DWARFDUMP`, those are your
environment variables and remain until you remove them yourself.
