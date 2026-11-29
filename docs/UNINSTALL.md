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
line:

```
<prefix>/install_manifest.txt
```

Delete what it lists, then remove the empty directories:

```sh
# review first - this is the whole record of what was installed
cat <prefix>/install_manifest.txt

# then remove them
xargs -a <prefix>/install_manifest.txt rm -f
```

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
