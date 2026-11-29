/**
 * The executable entry point, and nothing else.
 *
 * `app.d` holds the tool's logic — and, being the package's `mainSourceFile`,
 * was excluded from every test build: `dub test :ci` announced
 * `Warning Excluding main source file src/app.d from test`, so none of its
 * `@("ci.*")` unittests had ever run. dub excludes that file because it defines
 * `main`, so the fix is to define `main` somewhere else: this file is the
 * `mainSourceFile` now, `app.d` is an ordinary module, and its tests run.
 */
module ci_main;

import cli : ciMain;

int main(string[] args)
{
    import std.process : environment;

    keepLargeBlocks();
    // The development shell's `dub` forwards build, test and run to `ci`
    // (CIC30); every `dub` that `ci`, a test or a tool it starts runs is the
    // pinned one.
    environment["SPARKLES_DUB_PASSTHROUGH"] = "1";
    return ciMain(args);
}

/*
Every fileset resolution (planning's listings, a kept plan's checks) takes
its working storage, several MiB, from `malloc` and gives it back. glibc
maps a block that large afresh each time, and faults its pages in again,
until a freed one raises its thresholds. Fixed above those blocks, the
thresholds keep them in the heap, whose pages the last one faulted in; the
heap keeps at most 64 MiB free at its top.
*/
private void keepLargeBlocks() @safe nothrow @nogc
{
    version (CRuntime_Glibc)
    {
        cast(void) (() @trusted => mallopt(M_MMAP_THRESHOLD, 32 << 20))();
        cast(void) (() @trusted => mallopt(M_TRIM_THRESHOLD, 64 << 20))();
    }
}

version (CRuntime_Glibc)
{
    // glibc's `<malloc.h>`, which druntime does not declare.
    private extern (C) int mallopt(int param, int value) nothrow @nogc;
    private enum M_TRIM_THRESHOLD = -1;
    private enum M_MMAP_THRESHOLD = -3;
}
