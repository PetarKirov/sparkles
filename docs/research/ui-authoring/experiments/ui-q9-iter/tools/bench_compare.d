#!/usr/bin/env dub
/+ dub.sdl:
    name "bench_compare"
+/
/**
Compares `--bench --perf --group-by=case` logs of the prototype: instructions
per iteration (and median time) per (case, implementation), each log against
the first. With several logs per side (`a1,a2 b1,b2`), each side takes the
per-row minimum of instructions and of time.

    dub run --single tools/bench_compare.d -- before.txt after.txt [--md]
*/
module bench_compare;

import std.algorithm : canFind, map, min, splitter, startsWith;
import std.array : array, split;
import std.conv : to;
import std.math : isNaN;
import std.stdio : File, writefln, writeln;
import std.string : strip, indexOf;

struct Row { double instr = double.nan, timeNs = double.nan; }

double parseNum(string s)
{
    s = s.strip;
    if (s.length == 0 || s == "—")
        return double.nan;
    double mul = 1;
    if (s.startsWith("±"))
        return double.nan;
    const suffixes = [["k", "1e3"], ["M", "1e6"], ["G", "1e9"]];
    foreach (sf; suffixes)
        if (s.length > sf[0].length && s[$ - sf[0].length .. $] == sf[0])
        {
            mul = sf[1].to!double;
            s = s[0 .. $ - sf[0].length];
            break;
        }
    return s.to!double * mul;
}

double parseTime(string s)
{
    s = s.strip;
    const pm = s.indexOf("±");
    if (pm >= 0)
        s = s[0 .. pm].strip;
    double mul = 1;
    foreach (u; [["ns", "1"], ["µs", "1e3"], ["ms", "1e6"], ["s", "1e9"]])
        if (s.length > u[0].length && s[$ - u[0].length .. $] == u[0])
        {
            mul = u[1].to!double;
            s = s[0 .. $ - u[0].length];
            break;
        }
    try
        return s.to!double * mul;
    catch (Exception)
        return double.nan;
}

Row[string] load(string path, ref string[] order)
{
    Row[string] rows;
    string bench;
    foreach (line; File(path).byLineCopy)
    {
        const bi = line.indexOf("benchmark: ");
        if (bi >= 0)
        {
            auto rest = line[bi + "benchmark: ".length .. $];
            bench = rest[0 .. rest.indexOf(" ╾")].idup;
            continue;
        }
        if (!line.startsWith("│") || bench.length == 0)
            continue;
        auto cells = line.split("│").map!(c => c.strip).array;
        // "", impl, group, nodes, n, median, min, max, instr, ...
        if (cells.length < 9 || cells[1] == "implementation")
            continue;
        const key = bench ~ " | " ~ cells[1];
        Row r = Row(parseNum(cells[8]), parseTime(cells[5]));
        if (auto p = key in rows)
        {
            p.instr = min(p.instr, r.instr);
            p.timeNs = min(p.timeNs, r.timeNs);
        }
        else
        {
            rows[key] = r;
            order ~= key;
        }
    }
    return rows;
}

Row[string] loadSide(string spec, ref string[] order)
{
    Row[string] acc;
    foreach (p; spec.splitter(","))
    {
        string[] o;
        foreach (k, v; load(p, o))
            if (auto q = k in acc)
            {
                q.instr = isNaN(q.instr) ? v.instr : min(q.instr, v.instr);
                q.timeNs = isNaN(q.timeNs) ? v.timeNs : min(q.timeNs, v.timeNs);
            }
            else
                acc[k] = v;
        foreach (k; o)
            if (!order.canFind(k))
                order ~= k;
    }
    return acc;
}

string fmt(double v)
{
    if (isNaN(v))
        return "—";
    if (v >= 1e6)
        return format2(v / 1e6) ~ " M";
    if (v >= 1e3)
        return format2(v / 1e3) ~ " k";
    return format2(v);
}

string format2(double v)
{
    import std.format : format;
    return v >= 100 ? format("%.0f", v) : v >= 10 ? format("%.1f", v) : format("%.2f", v);
}

void main(string[] args)
{
    const md = args.canFind("--md");
    string[] pos;
    foreach (a; args[1 .. $])
        if (a != "--md")
            pos ~= a;
    string[] order;
    auto base = loadSide(pos[0], order);
    Row[string][] others;
    foreach (p; pos[1 .. $])
    {
        string[] o;
        others ~= loadSide(p, o);
    }
    if (md)
        writeln("| case | impl | before instr | after instr | Δ instr | before time | after time | Δ time |\n| --- | --- | --- | --- | --- | --- | --- | --- |");
    foreach (k; order)
    {
        const b = base[k];
        foreach (o; others)
        {
            auto a = k in o;
            if (a is null)
                continue;
            const di = (a.instr / b.instr - 1) * 100, dt = (a.timeNs / b.timeNs - 1) * 100;
            auto parts = k.split(" | ");
            if (md)
                writefln("| %s | %s | %s | %s | %+.1f %% | %s | %s | %+.1f %% |", parts[0], parts[1], fmt(b.instr),
                    fmt(a.instr), di, fmt(b.timeNs) ~ "ns", fmt(a.timeNs) ~ "ns", dt);
            else
                writefln("%-28s %-34s %9s %9s %+7.1f%%   %9s %9s %+7.1f%%", parts[0], parts[1], fmt(b.instr),
                    fmt(a.instr), di, fmt(b.timeNs), fmt(a.timeNs), dt);
        }
    }
}
