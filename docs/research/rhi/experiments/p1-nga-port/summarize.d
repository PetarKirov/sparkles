#!/usr/bin/env dub
/+ dub.sdl:
    name "p1_summarize"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Summarizes `results/<driver>-{d,cpp}.txt`: each file holds several rounds
(separate processes) of one or more benchmark variants (`## label` lines),
each printing one row per N with the median of 15 runs. For every variant
and N this prints the median across rounds of the per-round medians, and the
spread (min..max) of those medians.

    dub run --single summarize.d -- results/radv-cpp.txt results/radv-d.txt
*/
module summarize;

import std.algorithm : map, sort;
import std.array : array, split;
import std.conv : to;
import std.stdio : File, writefln, writeln;
import std.string : startsWith, strip;

struct Key { string label; uint draws; }

void main(string[] files)
{
    double[][Key] nsPerDraw, submitUs, gpuUs;
    string[] order;
    foreach (path; files[1 .. $])
    {
        string label;
        foreach (line; File(path).byLineCopy)
        {
            if (line.startsWith("## "))
            {
                label = line[3 .. $].strip;
                bool seen;
                foreach (l; order) seen |= l == label;
                if (!seen) order ~= label;
                continue;
            }
            if (line.startsWith("#") || line.strip.length == 0)
                continue;
            auto f = line.split;
            if (f.length != 7) continue;
            const key = Key(label, f[0].to!uint);
            nsPerDraw[key] ~= f[1].to!double;
            submitUs[key] ~= f[4].to!double;
            gpuUs[key] ~= f[5].to!double;
        }
    }
    static double med(double[] v) { auto s = v.dup.sort.array; return s[$ / 2]; }
    writeln("| variant | N | record ns/draw (median of rounds) | spread of round medians | submit µs | GPU µs | rounds |");
    writeln("| --- | --: | --: | --: | --: | --: | --: |");
    foreach (label; order)
        foreach (draws; [1000u, 10_000u, 100_000u])
        {
            const key = Key(label, draws);
            if (key !in nsPerDraw) continue;
            auto v = nsPerDraw[key].dup.sort.array;
            writefln("| %s | %s | %.1f | %.1f–%.1f | %.1f | %.1f | %s |", label, draws, med(v), v[0], v[$ - 1],
                med(submitUs[key]), med(gpuUs[key]), v.length);
        }
}
