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

    // The development shell's `dub` forwards build, test and run to `ci`
    // (CIC30); every `dub` that `ci`, a test or a tool it starts runs is the
    // pinned one.
    environment["SPARKLES_DUB_PASSTHROUGH"] = "1";
    return ciMain(args);
}
