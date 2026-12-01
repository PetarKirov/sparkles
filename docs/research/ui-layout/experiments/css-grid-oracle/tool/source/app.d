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
import std.json : JSONType, JSONValue;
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
    case "page": return cmdPage(rest);
    case "run": return cmdRun(rest);
    case "regen": return cmdRegen(rest);
    case "compare-runs": return cmdCompareRuns(rest);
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
    stderr.writefln("  %-16s %s", "edges", "one engine's rounded edges of one golden fixture");
    stderr.writefln("  %-16s %s", "page", "a corpus -> its batch page (for a browser by hand)");
    stderr.writefln("  %-16s %s", "run", "lay a corpus out in the engines -> raw runs");
    stderr.writefln("  %-16s %s", "regen", "run, then vote: regenerate a corpus's goldens");
    stderr.writefln("  %-16s %s", "compare-runs", "two runs of one engine, fixture by fixture");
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
    string[string] excluded;
    auto c = taffyCorpus(taffy, excluded, dir);
    writeCorpus(out_, "taffy-" ~ dir, c, excluded);
    writefln("%d fixtures (%d excluded) -> %s", c.length, excluded.length, out_);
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
    size_t[string] unstable;
    foreach (ref e; c)
    {
        auto o = e.name in ov;
        auto rec = voteFixture(e.name, name, e.source, *e.fixture, e.viewport, runs, o);
        counts[rec["status"].str]++;
        foreach (string eng, v; rec["votes"].object)
            if ("unstable" in v.object)
                unstable[eng]++;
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
    header["excluded"] = corpusExcluded(corpus);
    JSONValue ds = JSONValue.emptyObject;
    foreach (k, v; dissent)
        ds[k] = v;
    header["dissent"] = ds;
    JSONValue us = JSONValue.emptyObject;
    foreach (k, v; unstable)
        us[k] = v;
    header["unstable"] = us;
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

// ---------------------------------------------------------------- harness

import oracle.harness : EngineResult, runEngine;
import oracle.page : batchPage;

/// The base stylesheet: `--base-css`, else Taffy's from the pinned flake input.
private string baseCss(string path)
{
    import std.file : readText;
    import std.path : buildPath;
    import std.process : environment;

    if (path.length == 0)
    {
        const taffy = environment.get("SPARKLES_FLAKE_INPUT_TAFFY_SRC", null);
        if (taffy.length == 0)
            throw new Exception("pass --base-css, or run from `nix develop .#ui-research` "
                ~ "($SPARKLES_FLAKE_INPUT_TAFFY_SRC is unset)");
        path = buildPath(taffy, "scripts", "gentest", "test_base_style.css");
    }
    return readText(path);
}

private int cmdPage(string[] args)
{
    import std.file : write;

    string corpus, out_, css;
    int k = 16;
    auto h = getopt(args, config.required, "corpus", "corpus file or golden directory", &corpus,
        config.required, "out", "the page", &out_, "base-css", "base stylesheet", &css, "k",
        "fixtures in flight", &k);
    if (h.helpWanted)
        return help("page", h);
    write(out_, batchPage(readCorpus(corpus), baseCss(css), k));
    return 0;
}

/// Runs `corpus` in `engineNames`, all in parallel, writing `<outDir>/<engine>.json`.
private Run[] runAll(CorpusEntry[] corpus, string corpusName, string[] engineNames, string css, int k,
    int timeoutSeconds, string outDir)
{
    import core.thread : Thread;
    import core.time : seconds;
    import std.path : buildPath;

    const page = batchPage(corpus, css, k);
    auto results = new EngineResult[](engineNames.length);
    Thread[] threads;
    // A delegate made in the loop would share `i` and `e` (D closures capture the variable): bind them here.
    Thread worker(size_t i, string e)
    {
        return new Thread({
            try
                results[i] = runEngine(e, page, timeoutSeconds.seconds);
            catch (Exception ex)
                results[i] = EngineResult(e, null, ex.msg);
        });
    }

    foreach (i, e; engineNames)
    {
        auto t = worker(i, e);
        t.start();
        threads ~= t;
    }
    foreach (t; threads)
        t.join();
    mkdirRecurse(outDir);
    Run[] runs;
    foreach (ref r; results)
    {
        if (r.error !is null)
            throw new Exception(r.error);
        Run run;
        run.engine = r.engine;
        run.version_ = r.version_;
        run.ua = r.result["ua"].str;
        foreach (string name, f; r.result["fixtures"].object)
        {
            Measured m;
            if (auto er = "error" in f.object)
                m.error = er.str;
            else
            {
                foreach (n; f["nodes"].array)
                    m.nodes ~= Box(n[0].get!double, n[1].get!double, n[2].get!double, n[3].get!double);
                m.ox = f["origin"][0].get!double;
                m.oy = f["origin"][1].get!double;
                m.columns = f["columns"].type == JSONType.string ? f["columns"].str : null;
                m.rows = f["rows"].type == JSONType.string ? f["rows"].str : null;
                if (auto fs = "first" in f.object)
                    foreach (n; fs.array)
                        m.first ~= Box(n[0].get!double, n[1].get!double, n[2].get!double, n[3].get!double);
            }
            run.fixtures[name] = m;
        }
        size_t unstable;
        foreach (m; run.fixtures)
            unstable += m.first.length > 0;
        JSONValue extra = JSONValue.emptyObject;
        extra["calibration"] = r.result["calibration"];
        auto timing = r.result["timing"];
        timing["wallSeconds"] = r.wallSeconds;
        timing["k"] = k;
        extra["timing"] = timing;
        writeRun(buildPath(outDir, r.engine ~ ".json"), run, corpusName, extra);
        writefln("%s %s: %d fixtures (%d unstable), calibration %s, in-page %.2f s, wall %.2f s", r.engine, r.version_,
            run.fixtures.length, unstable, canonicalOf(r.result["calibration"]),
            (timing["calibrationMs"].get!double + timing["measureMs"].get!double) / 1000, r.wallSeconds);
        runs ~= run;
    }
    return runs;
}

private string canonicalOf(JSONValue v)
{
    import oracle.jsonout : canonical;

    return canonical(v);
}

private int cmdRun(string[] args)
{
    string corpus, name, outDir, css;
    string[] engs;
    int k = 16, timeout = 300;
    auto h = getopt(args, config.required, "corpus", "corpus file or golden directory", &corpus, "name",
        "corpus name", &name, config.required, "out", "directory for <engine>.json", &outDir, "engine",
        "an engine (repeatable; default all three)", &engs, "base-css", "base stylesheet", &css, "k",
        "fixtures in flight", &k, "timeout", "seconds per engine", &timeout);
    if (h.helpWanted)
        return help("run", h);
    if (engs.length == 0)
        engs = engines.dup;
    runAll(readCorpus(corpus), name, engs, baseCss(css), k, timeout, outDir);
    return 0;
}

private int cmdRegen(string[] args)
{
    import std.file : tempDir;
    import std.path : buildPath;

    string corpus, name, out_, overrides, css, runsDir;
    int k = 16, timeout = 300;
    auto h = getopt(args, config.required, "corpus", "corpus file or golden directory", &corpus,
        config.required, "name", "corpus name", &name, config.required, "out", "golden directory", &out_,
        "overrides", "spec-overrides.jsonl", &overrides, "base-css", "base stylesheet", &css, "runs",
        "keep the raw runs here", &runsDir, "k", "fixtures in flight", &k, "timeout", "seconds per engine",
        &timeout);
    if (h.helpWanted)
        return help("regen", h);
    if (runsDir.length == 0)
        runsDir = buildPath(tempDir, "css-grid-oracle-runs-" ~ name);
    auto c = readCorpus(corpus);
    auto runs = runAll(c, name, engines.dup, baseCss(css), k, timeout, runsDir);
    return voteCorpus(corpus, name, runs, out_, overrides, null);
}

private int cmdCompareRuns(string[] args)
{
    import std.math : abs;
    import oracle.fixture : flatten;

    string a, b, corpus;
    double tol = 1e-3;
    auto h = getopt(args, config.required, "a", "a raw run", &a, config.required, "b", "a raw run", &b,
        config.required, "corpus", "corpus file or golden directory", &corpus, "tol",
        "unrounded tolerance, px", &tol);
    if (h.helpWanted)
        return help("compare-runs", h);
    auto ra = readRun(a), rb = readRun(b);
    size_t sameRaw, sameEdges, n;
    foreach (ref e; readCorpus(corpus))
    {
        auto ma = e.name in ra.fixtures, mb = e.name in rb.fixtures;
        if (ma is null || mb is null)
            continue;
        n++;
        if (ma.error !is null || mb.error !is null || ma.nodes.length != mb.nodes.length)
        {
            writefln("  %s: %s / %s", e.name, ma.error, mb.error);
            continue;
        }
        bool raw = abs(ma.ox - mb.ox) <= tol && abs(ma.oy - mb.oy) <= tol;
        foreach (i, q; ma.nodes)
        {
            const p = mb.nodes[i];
            raw = raw && abs(q.x - p.x) <= tol && abs(q.y - p.y) <= tol && abs(q.w - p.w) <= tol && abs(q.h - p.h) <= tol;
        }
        const parents = flatten(*e.fixture).parents;
        const edges = roundedEdges(*ma, parents) == roundedEdges(*mb, parents);
        sameRaw += raw;
        sameEdges += edges;
        if (!edges)
            writefln("  %s: rounded edges differ", e.name);
        else if (!raw)
            writefln("  %s: unrounded boxes differ (edges equal)", e.name);
    }
    writefln("%s vs %s: %d fixtures; unrounded equal %d; rounded edges equal %d", ra.version_, rb.version_, n,
        sameRaw, sameEdges);
    return 0;
}
