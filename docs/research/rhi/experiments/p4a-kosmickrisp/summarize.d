#!/usr/bin/env dub
/+ dub.sdl:
    name "p4a_summarize"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Summarizes `run.sh <driver> bench` output: rounds (`## D, -b BUILD, round K`)
of P1's benchmark, each printing the per-draw table and then the instanced
one (`# instanced`). For every build, table and N this prints the median
across rounds of the per-round medians and their spread, for recording,
submit and GPU time.

    dub run --single summarize.d -- results/bench-kk.txt results/bench-mvk.txt
*/
module summarize;

import std.algorithm : findSplitBefore, sort;
import std.array : split;
import std.conv : to;
import std.path : baseName;
import std.stdio : File, writefln, writeln;
import std.string : startsWith, strip;

struct Key { string file; string build; bool instanced; uint n; }

double median(double[] values)
{
    sort(values);
    return values[$ / 2];
}

void main(string[] args)
{
    double[][Key] record, submit, gpu;
    Key[] order;
    foreach (path; args[1 .. $])
    {
        string build;
        bool instanced;
        foreach (line; File(path).byLineCopy)
        {
            if (line.startsWith("## "))
            {
                build = line[3 .. $].findSplitBefore(", round")[0].strip;
                instanced = false;
                continue;
            }
            if (line.startsWith("# instanced")) { instanced = true; continue; }
            if (line.startsWith("#") || line.strip.length == 0) continue;
            const fields = line.split;
            if (fields.length < 6) continue;
            const key = Key(path.baseName, build, instanced, fields[0].to!uint);
            if (key !in record) order ~= key;
            record[key] ~= fields[1].to!double;
            submit[key] ~= fields[4].to!double;
            gpu[key] ~= fields[5].to!double;
        }
    }
    writeln("| file | build | draw | N | record ns per quad | spread | submit µs | GPU µs | GPU spread | rounds |");
    writeln("| --- | --- | --- | --: | --: | --: | --: | --: | --: | --: |");
    foreach (key; order)
    {
        auto r = record[key].dup, g = gpu[key].dup;
        sort(r);
        sort(g);
        writefln("| %s | %s | %s | %s | %.1f | %.1f–%.1f | %.1f | %.1f | %.1f–%.1f | %s |", key.file, key.build,
            key.instanced ? "instanced" : "per draw", key.n, median(r.dup), r[0], r[$ - 1],
            median(submit[key].dup), median(g.dup), g[0], g[$ - 1], r.length);
    }
}
