/**
The targets of `libs/http/test/fuzz_targets.d` under libFuzzer, with LDC on Linux.

    dub build :http -c fuzz -b checked
    HTTP_FUZZ_TARGET=request libs/http/build/http-fuzz corpus/request -max_total_time=60

The targets are `request`, `response`, `upgrade` and `url`. An empty corpus folder
is filled with the vectors first. An input that fails is written to the current
folder; add it to the vectors.
*/
module http_fuzz;

import fuzz_targets : seedsOf, Target, targetNames, targets;

private __gshared Target target;
private __gshared uint runs;

/// The runtime of D is not taken down, so its last two blocks would be reported.
/// The tests count the library's own.
extern (C) const(char)* __asan_default_options() => "detect_leaks=0";

extern (C) int LLVMFuzzerInitialize(int* argc, char*** argv)
{
    import core.runtime : Runtime;
    import std.algorithm.searching : countUntil, startsWith;
    import std.conv : text;
    import std.file : dirEntries, exists, mkdirRecurse, SpanMode, write;
    import std.path : buildPath;
    import std.process : environment;
    import std.string : fromStringz;

    Runtime.initialize(); // the main function is libFuzzer's
    const i = targetNames.countUntil(environment.get("HTTP_FUZZ_TARGET", ""));
    assert(i >= 0, text("HTTP_FUZZ_TARGET is none of ", targetNames));
    target = targets[i];
    foreach (argument; (*argv)[1 .. *argc])
    {
        const folder = argument.fromStringz.idup;
        if (folder.startsWith("-"))
            continue;
        mkdirRecurse(folder);
        if (dirEntries(folder, SpanMode.shallow).empty)
            foreach (n, seed; seedsOf(i))
                write(buildPath(folder, text("vector-", n)), seed);
        break;
    }
    return 0;
}

extern (C) int LLVMFuzzerTestOneInput(const(ubyte)* data, size_t length)
{
    import core.memory : GC;

    target(data[0 .. length]);
    if (++runs % 8192 == 0) // libFuzzer watches the size of the process
        GC.collect();
    return 0;
}
