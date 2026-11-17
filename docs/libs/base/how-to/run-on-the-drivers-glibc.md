# Run a GPU program on its drivers' glibc

An application on `sparkles:ui-app` has nothing to call: `run` (and `runApp`
over it) takes the step once it has chosen the window, before anything opens
Vulkan or OpenGL. What the application does is keep its start-up repeatable
and put its once-only effects in the `prepare` phase (`HST21`):

```d
struct MyApp
{
    // …view, handle…

    /// After the glibc decision, before the window opens: runs once.
    bool prepare(Backend arm)
    {
        startWorkers();
        return true;
    }
}

int main(string[] args)
{
    // Parsing and configuration may run twice; nothing here has effects.
    auto cfg = parseConfig(args);
    MyApp app;
    return runApp(app, cfg) == RunOutcome.ok ? 0 : 1;
}
```

A program that opens the drivers itself calls `reexecOntoDriverGlibc` before
it does, and finds its own files through `thisProgramPath`:

```d
import std.path : buildPath, dirName;

import sparkles.base.driver_libc : reexecOntoDriverGlibc, thisProgramPath;

int main(string[] args)
{
    reexecOntoDriverGlibc();
    const share = thisProgramPath.dirName.buildPath("../share/my-app");
    // …
}
```

A process has one C library, and the GPU drivers that the Vulkan loader and
libglvnd open share it. A Nix-built program carries its own glibc, while on
NixOS the drivers come from the system's nixpkgs. When the system is newer, a
driver that needs the newer glibc does not load. Mesa's RADV, lavapipe and
radeonsi link LLVM, which needs it, and the loader logs:

```text
libm.so.6: version `GLIBC_2.44' not found (required by …/libLLVM.so.21.1)
```

Linking the C library statically does not help: the drivers are shared objects,
and they bring `libc.so.6` with them.

## What the call does

1. It reads every Vulkan driver manifest (`vulkan/icd.d`) and EGL vendor
   manifest (`glvnd/egl_vendor.d`), where the loaders look: the files named by
   `VK_DRIVER_FILES` or `__EGL_VENDOR_LIBRARY_FILENAMES` when set, else the XDG
   directories, `/etc` and NixOS's `/run/opengl-driver/share`.
2. For each driver library it finds the glibc it loads: the first directory
   with `libc.so.6` and glibc's dynamic linker, from the library's run path
   (NixOS), its own directory, or the system's library directories.
3. When the newest of those glibc releases is newer than the one running, the
   program runs itself again through that glibc's dynamic linker, with that
   directory searched first. glibc runs programs built against older releases,
   so the whole process then shares the drivers' C library.

The program restarts from the beginning with the same arguments and
environment, so the call returns in the new process, with status
`reexecuted`. Two environment variables tell it that it was re-executed; it
clears them at once, so the programs it starts do not inherit them.

| Status        | Meaning                                                                        |
| ------------- | ------------------------------------------------------------------------------ |
| `unsupported` | not Linux with glibc: macOS, Windows, Android and musl have nothing to do      |
| `current`     | the running glibc is at least as new as every driver's                         |
| `reexecuted`  | this process is the re-executed one; `startedOn` is the glibc it started on    |
| `declined`    | a driver needs a newer glibc and the caller passed `allow: false`              |
| `failed`      | a driver needs a newer glibc and running on it failed; `error` holds the errno |

Only report, without re-executing, with `reexecOntoDriverGlibc(allow: false)`.
`forEachDriverLibc` is the scan on its own: it visits each manifest with the
driver library and glibc it leads to.

## What runs twice, and what crosses the restart

The new process starts from `main` again, so everything before the call runs
twice. The exec keeps the process, not the program's state: other threads are
gone, and no destructor, `scope (exit)` or `atexit` handler runs. Two things do
cross it:

- **Buffered output.** Text still in a `stdout` buffer is written again by the
  new process. Write nothing before the call, or flush it.
- **File descriptors opened without `O_CLOEXEC`.** They stay open in the new
  process, which does not know about them.

So what comes before the call is the repeatable part (parsing arguments,
reading configuration, probing the environment), and effects that must happen
once come after it: starting child processes, reading standard input, writing
files, connecting to a bus. In a `sparkles:ui-app` program, that means the
`prepare` phase.

## Openers check the decision

Nothing runs the step from a constructor, so a program that opens the drivers
without it would just fail to load them. The Vulkan loader
(`sparkles.vulkan.loader`) and the raylib window call `checkDriverGlibcDecided`
first: when no decision was made and a driver needs a newer glibc, it logs one
warning that names the opener. On a system whose drivers match, as in most
tests, it stays silent. `driverGlibcDecided` reports whether the decision was
made, and `logReexecOutcome` logs a decision the way `run` does: `info` after
a restart, `warning` for a failed one.

## Why `thisProgramPath`

A re-executed program runs as an argument of the dynamic linker, so its
`/proc/self/exe`, and Phobos' `thisExePath`, name the linker. `thisProgramPath`
is the program's own executable either way. Use it wherever a program finds
files next to itself or reads its own build information; `sparkles:core-cli`'s
`--version` does.
