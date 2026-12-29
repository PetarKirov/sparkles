#!/usr/bin/env dub
/+ dub.sdl:
    name "check_counter_bound"
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
P8's oracle: the counter bound's litmus test, optimized, in the shape of
`libs/base/tools/check-sync-litmus.d` (`base.sync`'s oracle 9).

Builds `base.sync`'s primitives at `-O3` without `-unittest`, then
`src/counter_bound/*.d` at `-O3` with `-unittest` and `CounterBoundLitmus`,
so only P8's tests run, and runs them within a time limit. On arm64 the
weakened bound must show a false loss; everywhere, the fenced bound must show
none. Pass `--asm` to print the instructions of each policy's reader and
writer instead.

    dub run --single --temp-build docs/research/rhi/experiments/p8-counter-bound/tools/check-counter-bound.d

It needs only `ldc2` on `PATH`, and finds the sources from its own path, so
it runs from any directory.
*/
module check_counter_bound;

import std.algorithm : canFind, filter, map;
import std.array : array;
import std.file : dirEntries, mkdirRecurse, readText, SpanMode, tempDir;
import std.path : buildNormalizedPath, buildPath, dirName;
import std.process : execute, kill, spawnProcess, tryWait, wait;
import std.stdio : stderr, writeln;

import core.thread : Thread;
import core.time : minutes, MonoTime, msecs;

/// The whole run's budget: about 85 s on the reference machines, and at most
/// 90 s for the weakened bound on arm64.
enum timeLimit = 5.minutes;

int main(string[] args)
{
    const p8 = buildNormalizedPath(__FILE_FULL_PATH__.dirName, "..");
    const root = buildNormalizedPath(p8, "../../../../..");
    const baseSrc = buildPath(root, "libs/base/src");
    const sync = buildPath(baseSrc, "sparkles/base/sync");
    const dir = buildPath(tempDir, "sparkles-counter-bound-litmus");
    mkdirRecurse(dir);
    const flags = ["-O3", "-preview=in", "-preview=dip1000", "-I" ~ baseSrc,
        "-I" ~ buildPath(p8, "src")];
    const ours = dirEntries(buildPath(p8, "src/counter_bound"), "*.d", SpanMode.shallow)
        .map!(e => e.name)
        .array;

    if (args.canFind("--asm"))
    {
        const s = buildPath(dir, "litmus.s");
        const r = execute(["ldc2", "-unittest", "-output-s", "-c", "-of=" ~ s,
            "-d-version=CounterBoundLitmus"] ~ flags ~ ours);
        if (r.status != 0)
        {
            writeln(r.output);
            return r.status;
        }
        printAccesses(readText(s));
        return 0;
    }

    const sources = dirEntries(sync, "*.d", SpanMode.shallow)
        .map!(e => e.name)
        .filter!(n => !n.canFind("_test.d") && !n.canFind("model.d") && !n.canFind("package.d"))
        .array;
    const objects = buildPath(dir, "primitives.o");
    const lib = execute(["ldc2", "-c", "-singleobj", "-of=" ~ objects] ~ flags ~ sources);
    if (lib.status != 0)
    {
        writeln(lib.output);
        return 1;
    }
    const bin = buildPath(dir, "litmus");
    const b = execute(["ldc2", "-unittest", "-main", "-d-version=CounterBoundLitmus",
        "-of=" ~ bin] ~ flags ~ ours ~ [objects]);
    if (b.status != 0)
    {
        writeln(b.output);
        return 1;
    }
    auto pid = spawnProcess([bin]);
    const deadline = MonoTime.currTime + timeLimit;
    for (;;)
    {
        const w = tryWait(pid);
        if (w.terminated)
            return w.status;
        if (MonoTime.currTime > deadline)
        {
            kill(pid);
            wait(pid);
            stderr.writeln("check-counter-bound: no result within ", timeLimit);
            return 1;
        }
        Thread.sleep(100.msecs);
    }
}

/// The policy a `round!P` symbol (or its reader, a nested lambda) is for.
string policyOf(string symbol)
{
    if (symbol.canFind("WeakPlatform"))
        return "weakened";
    if (symbol.canFind("Orderi1Z"))
        return "no reader fence";
    if (symbol.canFind("Orderi4Z"))
        return "no writer fence";
    if (symbol.canFind("noFence"))
        return "no fences";
    return "native";
}

/// Prints, for each policy's writer (`round!P`) and reader (its lambda), the
/// memory accesses and fences in program order: what the machine runs.
void printAccesses(string asmText)
{
    import std.algorithm : endsWith, startsWith;
    import std.string : lineSplitter, strip;
    import std.array : join, split;

    string current;
    string[] seq;
    void flush()
    {
        if (current.length)
            writeln(current, ":", seq.map!(s => " " ~ s).join);
        current = null;
        seq = null;
    }

    foreach (line; asmText.lineSplitter)
    {
        if (line.startsWith("_") && line.endsWith(":"))
        {
            flush();
            if (line.canFind("11litmus_test__T5roundT"))
                current = policyOf(line) ~ (line.canFind("__lambda") ? ", reader" : ", writer");
            continue;
        }
        if (!current.length)
            continue;
        const parts = line.strip.split;
        if (!parts.length)
            continue;
        const op = parts[0];
        // arm64: loads, stores, barriers; x86-64: fences, locked and
        // memory-operand moves.
        const memory = line.canFind("[") || line.canFind("(%");
        if (op == "dmb" || op == "mfence" || op == "lock" || op.startsWith("xchg")
            || (memory && (op.startsWith("ld") || op.startsWith("st") || op.startsWith("mov"))))
            seq ~= op == "dmb" ? "dmb " ~ parts[1] : op;
    }
    flush();
}
