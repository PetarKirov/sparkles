#!/usr/bin/env dub
/+ dub.sdl:
    name "p2-summarize"
+/
/**
Folds `measure.sh`'s tables into one Markdown table per driver: for each
recording's last frame (its steady state), the canvas's whole recording
(`beginFrame`…`endFrame`, the replayed calls included), its `endFrame` alone
(the GPU-facing half), the RHI painter's recording, and both GPU times:
each the median across `measure.sh`'s rounds of the round's median.

    dub run --single summarize.d -- results/time-radv   # time-radv-{canvas,rhi}-r*.txt
*/
module summarize;

import std.algorithm : canFind, startsWith;
import std.array : replace, split;
import std.conv : to;
import std.stdio : File, writefln;
import std.string : strip;

void main(string[] args)
{
    import std.algorithm : sort;
    import std.file : dirEntries, SpanMode;
    import std.path : baseName, dirName;

    string[] order;
    double[][string][string] values; // [recording][column] → per-round values
    string[][string] rhiRow;
    foreach (e; dirEntries(dirName(args[1]), baseName(args[1]) ~ "-canvas-r*.txt", SpanMode.shallow))
    {
        string[][string] canvas, rhi;
        read(e.name, e.name.replace("-canvas-", "-rhi-"), canvas, rhi, order);
        foreach (n, c; canvas)
        {
            auto r = rhi[n];
            rhiRow[n] = r;
            values[n]["cr"] ~= c[2].to!double;
            values[n]["ce"] ~= c[3].to!double;
            values[n]["cg"] ~= c[4].to!double;
            values[n]["rr"] ~= r[4].to!double;
            values[n]["rg"] ~= r[5].to!double;
            values[n]["rc"] ~= r[6].to!double;
        }
    }
    static double med(double[] v) { sort(v); return v[$ / 2]; }
    writefln("| Recording | Quads | Runs | Canvas record µs | Canvas `endFrame` µs | RHI record µs | of it, record copy µs | Canvas GPU µs | RHI GPU µs |");
    writefln("| --------- | ----: | ---: | ---------------: | -------------------: | ------------: | --------------------: | ------------: | ---------: |");
    foreach (n; order)
    {
        auto v = values[n];
        writefln("| %s | %s | %s | %.1f | %.1f | %.1f | %.1f | %.1f | %.1f |", n, rhiRow[n][2], rhiRow[n][1],
            med(v["cr"]), med(v["ce"]), med(v["rr"]), med(v["rc"]), med(v["cg"]), med(v["rg"]));
    }
}

// One round's two tables: each recording's last frame.
void read(string canvasPath, string rhiPath, ref string[][string] canvas, ref string[][string] rhi,
    ref string[] order)
{
    string name;
    foreach (line; File(canvasPath).byLineCopy)
    {
        if (line.startsWith("## "))
        {
            name = line[3 .. $].strip;
            if (!order.canFind(name))
                order ~= name;
        }
        else if (line.length && line[0] >= '0' && line[0] <= '9')
            canvas[name] = line.split;
    }
    foreach (line; File(rhiPath).byLineCopy)
        if (line.canFind("/f"))
        {
            auto f = line.split;
            rhi[f[0].split("/")[0]] = f;
        }
}
