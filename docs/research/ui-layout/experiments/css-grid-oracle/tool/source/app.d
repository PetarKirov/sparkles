/**
 * `css-grid-oracle`: the UI-Q9 CSS Grid oracle's command line. See the
 * directory's README for the workflow; `SCHEMA.md` beside the goldens for
 * the formats.
 */
module app;

import std.algorithm : any, canFind, countUntil, map, sort, startsWith;
import std.array : array, join;
import std.conv : to;
import std.file : exists, mkdirRecurse;
import std.format : format;
import std.getopt : config, defaultGetoptPrinter, getopt, GetoptResult;
import std.json : JSONType, JSONValue, parseJSON;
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
    case "harvest": return cmdHarvest(rest);
    case "inventory": return cmdInventory(rest);
    case "fuzz": return cmdFuzz(rest);
    case "propose-wpt": return cmdProposeWpt(rest);
    case "revote": return cmdRevote(rest);
    case "utopia": return cmdUtopia(rest);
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
    stderr.writefln("  %-16s %s", "inventory", "a test suite's pages: what harvest would take, and why not");
    stderr.writefln("  %-16s %s", "harvest", "a test suite -> checked fixtures -> goldens");
    stderr.writefln("  %-16s %s", "propose-wpt", "overrides for disputed fixtures whose WPT checks pass in one engine only");
    stderr.writefln("  %-16s %s", "fuzz", "generate, vote, shrink the interesting cases, write them to a corpus");
    stderr.writefln("  %-16s %s", "revote", "re-vote goldens from the votes they hold (overrides, tier, scope labels)");
    stderr.writefln("  %-16s %s", "utopia", "the utopia.fyi demo fixture, text as em-sized atoms, at 19 widths");
    foreach (ref c; extraCommands)
        stderr.writefln("  %-16s %s", c.name, c.help);
    return 2;
}

private int cmdCorpusTaffy(string[] args)
{
    string taffy, out_, dir = "grid", path, name;
    auto h = getopt(args, "taffy", "Taffy checkout", &taffy, config.required, "out", "corpus file", &out_, "dir",
        "test_fixtures sub-directory (grid)", &dir, "path", "a directory of gentest-format fixtures instead",
        &path, "name", "the corpus name (with --path)", &name);
    if (h.helpWanted)
        return help("corpus-taffy", h);
    string[string] excluded;
    auto c = taffyCorpus(taffy, excluded, dir, path, name);
    writeCorpus(out_, path.length ? name : "taffy-" ~ dir, c, excluded);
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
    size_t[string] reviews, scopes;
    size_t tier;
    foreach (ref e; c)
    {
        auto o = e.name in ov;
        auto rec = voteFixture(e.name, name, e.source, *e.fixture, e.viewport, runs, o, e.base, e.extra);
        counts[rec["status"].str]++;
        foreach (string eng, v; rec["votes"].object)
            if ("unstable" in v.object)
                unstable[eng]++;
        if (auto d = "dissent" in rec.object)
            foreach (x; d.array)
                dissent[x.str]++;
        if (rec["exact"].boolean)
            counts["exact"]++;
        if (auto ov_ = "override" in rec.object)
            reviews[(*ov_)["review"].str]++;
        if (auto s = "outOfScope" in rec.object)
            foreach (x; s.array)
                scopes[x.str]++;
        tier += ("tier" in rec.object) !is null;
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
    cs["tier"] = tier;
    cs["total"] = records.length;
    header["counts"] = cs;
    JSONValue rs = JSONValue.emptyObject;
    foreach (k, v; reviews)
        rs[k] = v;
    header["overrides"] = rs;
    JSONValue ss = JSONValue.emptyObject;
    foreach (k, v; scopes)
        ss[k] = v;
    header["outOfScope"] = ss;
    const excluded = corpusExcluded(corpus);
    header["excluded"] = excluded.object.length;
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
    writeExcluded(out_, excluded);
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

import oracle.page : batchPage;
import oracle.runner;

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
    auto c = readCorpus(corpus);
    write(out_, batchPage(c, baseCss(css), uaCss(c), k));
    return 0;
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


// ---------------------------------------------------------------- suites

import oracle.wpt : ladybirdInventory, TestPage, wptInventory;

private TestPage[] inventory(string suite, string root, string dir, string[] only, string skip, string kind)
{
    import std.algorithm : filter;
    import std.process : environment;

    auto pages = suite == "ladybird" ? ladybirdInventory(root, dir) : wptInventory(root, dir);
    return pages.filter!(p => (only.length == 0 || only.any!(o => p.path.canFind(o))) && (skip.length == 0 || !p.path.canFind(skip))
        && (kind.length == 0 || p.kind == kind || p.excluded !is null && kind == "checkLayout" && p.selectors.length))
        .array;
}

private string suiteRoot(string suite, string root)
{
    import std.path : buildPath;
    import std.process : environment;

    if (root.length)
        return root;
    const v = suite == "ladybird" ? "SPARKLES_LADYBIRD_GRID_TESTS" : "SPARKLES_WPT_CSS_GRID";
    const r = environment.get(v, null);
    if (r.length == 0)
        throw new Exception("pass --root, or run from `nix develop .#ui-research` ($" ~ v ~ " is unset)");
    return r;
}

private int cmdInventory(string[] args)
{
    string suite = "wpt", root, dir = "css/css-grid", skip, kind;
    string[] only;
    bool verbose;
    auto h = getopt(args, "suite", "wpt|ladybird", &suite, "root", "the suite's checkout", &root, "dir",
        "directory under it", &dir, "only", "keep paths containing this (repeatable: any of them)", &only, "skip",
        "drop paths containing this", &skip, "kind", "checkLayout|reftest|testharness", &kind, "v",
        "list every page", &verbose);
    if (h.helpWanted)
        return help("inventory", h);
    if (suite == "ladybird" && dir == "css/css-grid")
        dir = "Tests/LibWeb/Layout/input/grid";
    auto pages = inventory(suite, suiteRoot(suite, root), dir, only, skip, kind);
    size_t[string] kinds, reasons;
    foreach (p; pages)
    {
        kinds[p.kind]++;
        if (p.excluded !is null)
            reasons[p.excluded.length > 40 ? p.excluded[0 .. 40] : p.excluded]++;
        if (verbose)
            writefln("%-12s %s %s", p.kind, p.path, p.excluded);
    }
    writefln("%d pages: %s; excluded: %s", pages.length, kinds, reasons);
    return 0;
}

private int cmdHarvest(string[] args)
{
    import std.file : tempDir;
    import std.path : buildPath;
    import oracle.harvest : harvestCorpus;

    string suite = "wpt", root, dir = "css/css-grid", skip, kind, name, out_, overrides, css, runsDir;
    string[] probe, only;
    int k = 8, timeout = 900;
    auto h = getopt(args, "suite", "wpt|ladybird", &suite, "root", "the suite's checkout", &root, "dir",
        "directory under it", &dir, "only", "keep paths containing this (repeatable: any of them)", &only, "skip",
        "drop paths containing this", &skip, "kind", "checkLayout|reftest|testharness", &kind,
        config.required, "name", "corpus name", &name, config.required, "out", "golden directory", &out_,
        "overrides", "spec-overrides.jsonl", &overrides, "base-css", "Taffy's base stylesheet", &css, "k",
        "pages in flight", &k, "timeout", "seconds per engine", &timeout, "runs", "keep the raw runs here",
        &runsDir, "probe", "harvest in these engines only, and stop", &probe);
    if (h.helpWanted)
        return help("harvest", h);
    if (suite == "ladybird" && dir == "css/css-grid")
        dir = "Tests/LibWeb/Layout/input/grid";
    const r = suiteRoot(suite, root);
    auto pages = inventory(suite, r, dir, only, skip, kind);
    if (runsDir.length == 0)
        runsDir = buildPath(tempDir, "css-grid-oracle-runs-" ~ name);
    return harvestCorpus(pages, r, suite, name, out_, css.length ? baseCss(css) : null, overrides, k, timeout,
        runsDir, &voteCorpus, probe);
}

// ---------------------------------------------------------------- fuzzing

private int cmdFuzz(string[] args)
{
    import std.file : exists, tempDir;
    import std.path : buildPath;
    import oracle.fuzz : fuzz, FuzzConfig;

    FuzzConfig cfg;
    uint seed = 1;
    int count = 200;
    string writeTo, name = "fuzz", overrides, css;
    auto h = getopt(args, "seed", "first seed", &seed, "count", "fixtures to generate", &count, "target",
        "disagree|engine", &cfg.target, "engine-cmd", "engine under test: CMD CORPUS RUN", &cfg.engineCmd,
        "max-shrink", "interesting cases to shrink", &cfg.maxShrink, "max-rounds", "shrink rounds per case",
        &cfg.maxRounds, "write", "golden directory to add the shrunk cases to", &writeTo, "name", "its corpus name",
        &name, "overrides", "spec-overrides.jsonl", &overrides, "base-css", "Taffy's base stylesheet", &css, "k",
        "fixtures in flight", &cfg.k, "timeout", "seconds per engine and batch", &cfg.timeout);
    if (h.helpWanted)
        return help("fuzz", h);
    if (cfg.target == "engine" && cfg.engineCmd.length == 0)
        throw new Exception("--target engine needs --engine-cmd");
    cfg.css = baseCss(css);
    cfg.workDir = buildPath(tempDir, format!"css-grid-oracle-fuzz-%d"(seed));
    auto found = fuzz(seed, count, cfg);
    if (writeTo.length == 0 || found.length == 0)
        return 0;
    // Add the shrunk cases to the corpus, and re-vote all of it.
    CorpusEntry[] all = exists(writeTo) ? readCorpus(writeTo) : null;
    foreach (f; found)
        if (!all.canFind!(e => e.name == f.name))
            all ~= f;
    const cf = buildPath(cfg.workDir, name ~ ".corpus.jsonl");
    writeCorpus(cf, name, all);
    auto runs = runAll(all, name, engines.dup, cfg.css, cfg.k, cfg.timeout, buildPath(cfg.workDir, "final"));
    return voteCorpus(cf, name, runs, writeTo, overrides, null);
}

/// Proposes an override for each disputed fixture of a harvested corpus whose own WPT (or Ladybird)
/// assertions pass in exactly one engine: the spec-authored numbers then pick the layout.
private int cmdProposeWpt(string[] args)
{
    import std.file : append, exists, readText;
    import std.string : lineSplitter;
    import oracle.fixture : flatten, fromJson;
    import oracle.jsonout : canonical;

    string golden, overrides;
    auto h = getopt(args, config.required, "golden", "golden directory", &golden, config.required, "overrides",
        "spec-overrides.jsonl to append to", &overrides);
    if (h.helpWanted)
        return help("propose-wpt", h);
    string[] have;
    if (exists(overrides))
        foreach (l; readText(overrides).lineSplitter)
            if (l.length)
                have ~= parseJSON(l)["name"].str;
    JSONValue header;
    auto recs = readGoldens(golden, header);
    size_t n;
    foreach (name; recs.keys.sort)
    {
        auto rec = recs[name];
        if (rec["status"].str != "disputed" || have.canFind(name))
            continue;
        auto w = "wpt" in rec.object;
        if (w is null)
            w = "ladybird" in rec.object;
        if (w is null || (*w)["checks"].integer == 0)
            continue;
        string[] pass;
        string[] fails;
        foreach (string e, v; (*w)["failed"].object)
            if (v.integer == 0)
                pass ~= e;
            else
                fails ~= format!"%s %d"(e, v.integer);
        if (pass.length != 1 || "nodes" !in rec["votes"][pass[0]].object)
            continue;
        auto fx = fromJson(rec["fixture"]);
        const v = rec["votes"][pass[0]];
        Measured m;
        foreach (q; v["nodes"].array)
            m.nodes ~= Box(q[0].get!double, q[1].get!double, q[2].get!double, q[3].get!double);
        if (auto o = "origin" in v.object)
        {
            m.ox = o.array[0].get!double;
            m.oy = o.array[1].get!double;
        }
        JSONValue p = JSONValue.emptyObject;
        p["corpus"] = rec["corpus"];
        p["name"] = name;
        p["edges"] = JSONValue(roundedEdges(m, flatten(*fx).parents).map!(q => JSONValue(q[])).array);
        p["follows"] = pass[0];
        p["review"] = "proposed";
        p["spec"] = "the test's own data-expected-* assertions (" ~ (*w)["path"].str ~ "), written from the spec";
        p["why"] = format!"No two engines agree. The page's %d WPT assertions all pass only in %s; they fail in %s. Proposed mechanically from that; the spec section the test cites has not been re-read for this fixture."(
            (*w)["checks"].integer, pass[0], fails.sort.release.join(", "));
        append(overrides, canonical(p) ~ "\n");
        n++;
    }
    writefln("%d overrides proposed -> %s", n, overrides);
    return 0;
}

/// Re-votes goldens from the votes they hold, without running an engine: after a change to the overrides,
/// the vote, the tier or the scope labels. `--splice` first replaces the fixtures of some pages with those
/// of a partial harvest of them (`harvest --only`), so a fix to the harvest re-records only what it touches.
private int cmdRevote(string[] args)
{
    string golden, name, out_, overrides, splice;
    auto h = getopt(args, config.required, "golden", "golden directory", &golden, "name", "corpus name (the header's)",
        &name, "out", "golden directory to write (the same)", &out_, "overrides", "spec-overrides.jsonl", &overrides,
        "splice", "goldens of a harvest of some pages: they replace this corpus's fixtures of those pages", &splice);
    if (h.helpWanted)
        return help("revote", h);
    if (out_.length == 0)
        out_ = golden;
    if (splice.length)
    {
        spliceGoldens(golden, splice, out_);
        golden = out_;
    }
    JSONValue header;
    auto recs = readGoldens(golden, header);
    if (name.length == 0)
        name = header["corpus"].str;
    Run[] runs;
    foreach (e; engines)
    {
        auto he = e in header["engines"].object;
        if (he is null)
            continue;
        Run r;
        r.engine = e;
        r.version_ = (*he)["version"].str;
        if (auto u = "ua" in he.object)
            r.ua = u.str;
        foreach (n, rec; recs)
        {
            auto v = e in rec["votes"].object;
            r.fixtures[n] = v is null ? Measured("not run") : measuredFromJson(*v);
            if (auto t = "tier" in rec.object)
                if (auto p = e in (*t)["probe"].object)
                    foreach (string k, q; p.object)
                        r.probe[k] = probeFromJson(q);
        }
        runs ~= r;
    }
    const note = "note" in header.object ? header["note"].str : null;
    return voteCorpus(golden, name, runs, out_, overrides, note);
}

/// Writes the utopia.fyi demo fixture, its text as em-sized atoms, at 19 widths, as gentest HTML files.
private int cmdUtopia(string[] args)
{
    import std.file : write;
    import std.path : buildPath;
    import oracle.utopia : utopiaHtml, utopiaWidths;

    string out_;
    auto h = getopt(args, config.required, "out", "directory for utopia_demo_<width>.html", &out_);
    if (h.helpWanted)
        return help("utopia", h);
    mkdirRecurse(out_);
    foreach (w; utopiaWidths)
        write(buildPath(out_, format!"utopia_demo_%d.html"(w)), utopiaHtml(w));
    writefln("%d fixtures -> %s", utopiaWidths.length, out_);
    return 0;
}

/// The page a harvested fixture's name comes from (the name without its `#n`).
private string pageOf(string name)
{
    const i = name.countUntil('#');
    return i < 0 ? name : name[0 .. i];
}

/// Writes to `out_` the goldens at `golden` with every fixture of the pages `from` holds (records and
/// exclusions) replaced by `from`'s. The engines must be the same versions.
private void spliceGoldens(string golden, string from, string out_)
{
    JSONValue gh, fh;
    auto g = readGoldens(golden, gh);
    auto f = readGoldens(from, fh);
    foreach (string e, v; fh["engines"].object)
        if (auto ge = e in gh["engines"].object)
        {
            if ((*ge)["version"].str != v["version"].str)
                throw new Exception(format!"splice: %s is %s in %s, %s in %s"(e, v["version"].str, from,
                    (*ge)["version"].str, golden));
        }
        else
            throw new Exception("splice: " ~ e ~ " did not vote in " ~ golden);
    auto gx = corpusExcluded(golden), fx = corpusExcluded(from);
    bool[string] pages;
    foreach (n; f.byKey)
        pages[pageOf(n)] = true;
    foreach (string n, _; fx.object)
        pages[pageOf(n)] = true;
    JSONValue[] records;
    size_t replaced, added, dropped;
    foreach (n, r; g)
        if (pageOf(n) !in pages)
            records ~= r;
        else if (n in f)
            replaced++;
        else
            dropped++;
    foreach (n, r; f)
    {
        added += (n in g) is null;
        records ~= r;
    }
    JSONValue x = JSONValue.emptyObject;
    foreach (string n, v; gx.object)
        if (pageOf(n) !in pages)
            x[n] = v;
    foreach (string n, v; fx.object)
        x[n] = v;
    writeShards(out_, gh, records);
    writeExcluded(out_, x);
    writefln("splice: %d pages from %s: %d fixtures replaced, %d added, %d now excluded (%d excluded there)",
        pages.length, from, replaced, added, dropped, fx.object.length);
}
