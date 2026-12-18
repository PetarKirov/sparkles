/**
P3's driver: runs the hazard corpus or one of the measurements.

    p3-sync corpus [--iterations N] [--only id,id] [--small|--large] [--quiet]
    p3-sync measure <placement|overhead|layouts> [--rounds N]

`corpus` prints one row per scenario and variant: iterations run, iterations
whose result was wrong, and the validation messages counted meanwhile (only
in a `-b corpus` build, with the layer enabled by the environment).
*/
module app;

import core.stdc.stdlib : exit;
import core.time : MonoTime;
import std.algorithm : canFind, splitter;
import std.array : array;
import std.conv : to;
import std.stdio : stdout, writefln, writeln;
import std.string : fromStringz;

import nga;
import harness;
import scenarios;
import measure : runMeasure;

int main(string[] args)
{
    if (args.length < 2)
    {
        writeln("usage: p3-sync corpus [--iterations N] [--only id,id] [--small|--large] [--quiet]\n"
            ~ "       p3-sync measure <placement|overhead|layouts> [--rounds N] [--small|--large]");
        return 2;
    }
    uint iterations = 50, rounds = 30;
    int sizeChoice = -1;
    string[] only;
    bool quiet;
    for (size_t i = 2; i < args.length; ++i)
    {
        switch (args[i])
        {
        case "--iterations": iterations = args[++i].to!uint; break;
        case "--rounds": rounds = args[++i].to!uint; break;
        case "--only": only = args[++i].splitter(',').array; break;
        case "--small": sizeChoice = 1; break;
        case "--large": sizeChoice = 0; break;
        case "--quiet": quiet = true; break;
        default: break;
        }
    }
    setValidationQuiet(quiet);
    Ctx c;
    if (!setUp(c, sizeChoice))
    {
        writeln("SKIP: no Vulkan device with VK_EXT_descriptor_heap and VK_KHR_device_address_commands");
        return 0;
    }
    scope (exit) tearDown(c);
    writefln("# device %s, %s mode, queues %s general + %s compute, elements %s, work %s, texture %s², fragment work %s",
        c.caps.deviceName.fromStringz, c.twin ? "twin (classic buffer commands)" : "address-command",
        c.caps.generalQueueCount, c.caps.computeQueueCount, c.sizes.elements, c.sizes.work,
        c.sizes.textureWidth, c.sizes.fragmentWork);
    switch (args[1])
    {
    case "corpus": return runCorpus(c, iterations, only);
    case "measure": return runMeasure(c, args.length > 2 ? args[2] : "", rounds);
    default:
        writeln("unknown command ", args[1]);
        return 2;
    }
}

int runCorpus(ref Ctx c, uint iterations, string[] only)
{
    writefln("%-18s %-14s %6s %6s %6s %6s %6s %9s", "scenario", "variant", "iters", "wrong", "sync", "other", "rhi",
        "ms");
    stdout.flush();
    int failures = 0;
    foreach (ref s; corpus)
    {
        if (only.length && !only.canFind(s.id))
            continue;
        if (s.needsComputeQueue && c.computePool is null)
        {
            writefln("%-18s %-14s %s", s.id, "-", "n/a: no compute-only queue");
            continue;
        }
        foreach (variant; s.variants)
        {
            c.track.reset();
            const trackedBefore = c.track.hazards;
            const before = validationMessageCount();
            const start = MonoTime.currTime;
            uint wrong = 0;
            foreach (uint iteration; 0 .. iterations)
            {
                ++scenarios.epoch;
                if (!s.run(c, variant, iteration))
                    ++wrong;
            }
            const after = validationMessageCount();
            writefln("%-18s %-14s %6s %6s %6s %6s %6s %9.1f", s.id, variant, iterations, wrong,
                after.sync - before.sync, after.other - before.other, c.track.hazards - trackedBefore, msSince(start));
            stdout.flush();
            if (variant == "correct" && wrong)
                ++failures; // the oracle itself is wrong, or the contract is
        }
    }
    return failures ? 1 : 0;
}
