/**
 * `css-grid-oracle`: the UI-Q9 CSS Grid oracle's command line. See the
 * directory's README for the workflow; `SCHEMA.md` beside the goldens for
 * the formats.
 */
module app;

import std.algorithm : canFind, countUntil, map, sort, startsWith;
import std.array : array;
import std.conv : to;
import std.file : exists, mkdirRecurse;
import std.format : format;
import std.getopt : config, defaultGetoptPrinter, getopt, GetoptResult;
import std.json : JSONValue;
import std.stdio : stderr, writefln, writeln;

import oracle.golden;
import oracle.taffy;
import oracle.vote;

int main(string[] args)
{
    if (args.length < 2)
        return usage();
    const cmd = args[1];
    auto rest = args[0] ~ args[2 .. $];
    switch (cmd)
    {
    case "corpus-taffy": return cmdCorpusTaffy(rest);
    case "import-describe": return cmdImportDescribe(rest);
    case "vote": return cmdVote(rest);
    case "edges": return cmdEdges(rest);
    default:
        foreach (ref c; extraCommands)
            if (c.name == cmd)
                return c.run(rest);
        return usage();
    }
}

/// Commands registered by other modules (the harness, the corpora, the fuzzer).
struct Command
{
    string name, help;
    int function(string[]) run;
}

__gshared Command[] extraCommands;

private int usage()
{
    stderr.writeln("usage: css-grid-oracle <command> [options]\n");
    stderr.writefln("  %-16s %s", "corpus-taffy", "Taffy's grid fixtures -> a corpus file");
    stderr.writefln("  %-16s %s", "import-describe", "the Python run's describeElement JSON -> a raw run");
    stderr.writefln("  %-16s %s", "vote", "raw runs of a corpus -> goldens (and a drift report)");
    foreach (ref c; extraCommands)
        stderr.writefln("  %-16s %s", c.name, c.help);
    return 2;
}

private int cmdCorpusTaffy(string[] args)
{
    string taffy, out_, dir = "grid";
    auto h = getopt(args, config.required, "taffy", "Taffy checkout", &taffy, config.required, "out",
        "corpus file", &out_, "dir", "test_fixtures sub-directory (grid)", &dir);
    if (h.helpWanted)
        return help("corpus-taffy", h);
    auto c = taffyCorpus(taffy, dir);
    writeCorpus(out_, "taffy-" ~ dir, c);
    writefln("%d fixtures -> %s", c.length, out_);
    return 0;
}

private int cmdImportDescribe(string[] args)
{
    string corpus, engine, version_, in_, out_;
    auto h = getopt(args, config.required, "corpus", "corpus file", &corpus, config.required, "engine",
        "chromium|firefox|webkit", &engine, config.required, "version", "the engine's version",
        &version_, config.required, "in", "describeElement JSON", &in_, config.required, "out", "raw run", &out_);
    if (h.helpWanted)
        return help("import-describe", h);
    auto c = readCorpus(corpus);
    auto r = importDescribe(in_, engine, version_, c);
    writeRun(out_, r, null);
    size_t bad;
    foreach (m; r.fixtures)
        bad += m.error !is null;
    writefln("%s: %d fixtures (%d errors) -> %s", engine, r.fixtures.length, bad, out_);
    return 0;
}

private int cmdVote(string[] args)
{
    string corpus, name, out_, overrides, note;
    string[] runs;
    auto h = getopt(args, config.required, "corpus", "corpus file or golden directory", &corpus,
        config.required, "name", "corpus name", &name, config.required, "run", "a raw run (one per engine)",
        &runs, config.required, "out", "golden directory", &out_, "overrides", "spec-overrides.jsonl",
        &overrides, "note", "a note for the header", &note);
    if (h.helpWanted)
        return help("vote", h);
    return voteCorpus(corpus, name, runs.map!readRun.array, out_, overrides, note);
}

/// Votes `corpus` over `runs` into goldens at `out_`, printing counts and the drift.
int voteCorpus(string corpus, string name, Run[] runs, string out_, string overrides, string note)
{
    auto c = readCorpus(corpus);
    auto ov = overrides.length ? readOverrides(overrides, name) : null;
    JSONValue[] records;
    size_t[string] counts;
    size_t[string] dissent;
    foreach (ref e; c)
    {
        auto o = e.name in ov;
        auto rec = voteFixture(e.name, name, e.source, *e.fixture, e.viewport, runs, o);
        counts[rec["status"].str]++;
        if (auto d = "dissent" in rec.object)
            foreach (x; d.array)
                dissent[x.str]++;
        if (rec["exact"].boolean)
            counts["exact"]++;
        records ~= rec;
    }
    JSONValue header = JSONValue.emptyObject;
    header["schema"] = goldenSchema;
    header["corpus"] = name;
    JSONValue es = JSONValue.emptyObject;
    foreach (ref r; runs)
    {
        JSONValue e = JSONValue.emptyObject;
        e["version"] = r.version_;
        if (r.ua.length)
            e["ua"] = r.ua;
        es[r.engine] = e;
    }
    header["engines"] = es;
    JSONValue cs = JSONValue.emptyObject;
    foreach (k; ["agreed", "majority", "disputed", "exact"])
        cs[k] = counts.get(k, 0);
    cs["total"] = records.length;
    header["counts"] = cs;
    JSONValue ds = JSONValue.emptyObject;
    foreach (k, v; dissent)
        ds[k] = v;
    header["dissent"] = ds;
    header["note"] = note.length ? note : "See SCHEMA.md: nodes are border boxes [x, y, w, h] relative to the "
        ~ "parent's border box, pre-order, the root at (0, 0); edges are [l, t, r, b] rounded edges "
        ~ "relative to the root's rounded origin; Ahem 10px text";

    if (exists(out_))
    {
        JSONValue oldHeader;
        auto old = readGoldens(out_, oldHeader);
        JSONValue[string] fresh;
        foreach (r; records)
            fresh[r["name"].str] = r;
        if (old.length)
            driftReport(oldHeader, old, header, fresh);
    }
    writeShards(out_, header, records);
    writefln("%s: %d fixtures: %d agreed, %d majority, %d disputed (%d exact); dissent %s -> %s", name,
        records.length, counts.get("agreed", 0), counts.get("majority", 0), counts.get("disputed", 0),
        counts.get("exact", 0), dissent, out_);
    return 0;
}

private int help(string cmd, GetoptResult h)
{
    defaultGetoptPrinter("css-grid-oracle " ~ cmd, h.options);
    return 0;
}

/// Prints one engine's rounded edges of one golden fixture: the `edges` of a proposed override.
private int cmdEdges(string[] args)
{
    import oracle.fixture : flatten, fromJson;
    import oracle.jsonout : canonical;

    string golden, name, engine;
    auto h = getopt(args, config.required, "golden", "golden directory", &golden, config.required, "name",
        "fixture", &name, config.required, "engine", "engine", &engine);
    if (h.helpWanted)
        return help("edges", h);
    JSONValue header;
    auto recs = readGoldens(golden, header);
    auto rec = recs[name];
    auto fx = fromJson(rec["fixture"]);
    const v = rec["votes"][engine];
    Measured m;
    foreach (n; v["nodes"].array)
        m.nodes ~= Box(n[0].get!double, n[1].get!double, n[2].get!double, n[3].get!double);
    if (auto o = "origin" in v.object)
    {
        m.ox = o.array[0].get!double;
        m.oy = o.array[1].get!double;
    }
    auto e = roundedEdges(m, flatten(*fx).parents);
    writeln(canonical(JSONValue(e.map!(q => JSONValue(q[])).array)));
    return 0;
}
