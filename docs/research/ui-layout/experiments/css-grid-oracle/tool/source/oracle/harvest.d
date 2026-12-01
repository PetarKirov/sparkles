/**
 * `harvest`: a browser test suite → a checked fixture corpus → goldens.
 *
 * 1. The inventory picks the pages (and says why it leaves any out).
 * 2. Every engine loads every page from a localhost copy of the suite and
 *    reports each root as a fixture tree with its original layout.
 * 3. Chromium's trees become the corpus, laid out as fixtures in every engine.
 * 4. A fixture whose layout differs from the original page's, in any engine,
 *    is excluded with the difference as the reason; the rest are voted.
 */
module oracle.harvest;

import std.algorithm : canFind, endsWith, map, sort, startsWith;
import std.array : array, join, replace;
import std.conv : to;
import std.file : mkdirRecurse, tempDir, write;
import std.format : format;
import std.json : JSONType, JSONValue;
import std.path : buildPath, stripExtension;
import std.stdio : writefln, writeln;

import oracle.fixture : flatten, fromJson;
import oracle.golden : CorpusEntry, writeCorpus;
import oracle.jsonout : canonical;
import oracle.runner : ahemFontFace, measuredOf, runAll, runPages;
import oracle.vote : engines, Measured, roundedEdges, Run;
import oracle.wpt : harvestPage, ladybirdInventory, TestPage, wptInventory;

/// A fixture's name from its page's path and its root's index among the page's roots.
string fixtureName(string path, size_t index, size_t count) @safe pure
{
    string n = path.stripExtension;
    if (n.startsWith("/css/"))
        n = n["/css/".length .. $];
    else if (n.startsWith("/Tests/LibWeb/Layout/input/"))
        n = "ladybird/" ~ n["/Tests/LibWeb/Layout/input/".length .. $];
    else if (n.startsWith("/"))
        n = n[1 .. $];
    return count > 1 ? format!"%s#%d"(n, index + 1) : n;
}

/// Harvests `pages` (served from `root`) into the goldens at `out_`. Returns the process status.
int harvestCorpus(TestPage[] pages, string root, string suite, string name, string out_, string css,
    string overrides, int k, int timeout, string runsDir,
    int function(string, string, Run[], string, string, string) vote, string[] only = null)
{
    import std.datetime.stopwatch : StopWatch;

    StopWatch sw;
    sw.start();
    string[string] excluded;
    foreach (ref p; pages)
        if (p.excluded !is null)
            excluded[fixtureName(p.path, 0, 1)] = p.excluded;

    // 2. Every engine harvests every page.
    const page = harvestPage(pages, k, suite == "ladybird" ? ahemFontFace() : null);
    string[] voters = only.length ? only : engines.dup;
    auto results = runPages(page, voters, timeout, "/__oracle/harvest", root);
    if (only.length)
        return 0; // a probe of the harvest alone
    JSONValue[string] byEngine;
    foreach (ref r; results)
    {
        if (r.error !is null)
            throw new Exception(r.error);
        byEngine[r.engine] = r.result["fixtures"];
        writefln("harvest %s %s: %d pages, wall %.2f s", r.engine, r.version_, r.result["fixtures"].object.length,
            r.wallSeconds);
    }

    // 3. Chromium's trees are the corpus; every engine's original layout is kept for the check.
    CorpusEntry[] corpus;
    Measured[string][string] original; // engine -> name -> layout
    foreach (ref p; pages)
    {
        if (p.excluded !is null)
            continue;
        auto ch = p.path in byEngine["chromium"].object;
        if (ch is null || "error" in ch.object)
        {
            excluded[fixtureName(p.path, 0, 1)] = ch is null ? "not harvested" : (*ch)["error"].str;
            continue;
        }
        const roots = (*ch)["roots"].array;
        foreach (i, r; roots)
        {
            const fname = fixtureName(p.path, i, roots.length);
            if (r["problems"].array.length)
            {
                excluded[fname] = "uses what the fixture model has no form for: "
                    ~ r["problems"].array.map!(x => x.str).array.sort.join(", ");
                continue;
            }
            JSONValue wpt = JSONValue.emptyObject;
            wpt["path"] = p.path;
            wpt["kind"] = p.kind;
            wpt["checks"] = r["checks"];
            JSONValue failed = JSONValue.emptyObject;
            foreach (e; engines)
            {
                auto er = p.path in byEngine[e].object;
                if (er is null || "error" in er.object || (*er)["roots"].array.length != roots.length)
                    continue;
                const re = (*er)["roots"].array[i];
                failed[e] = re["failed"];
                original[e][fname] = measuredOf(re["measured"]);
            }
            wpt["failed"] = failed;
            JSONValue extra = JSONValue.emptyObject;
            extra[suite == "ladybird" ? "ladybird" : "wpt"] = wpt;
            corpus ~= CorpusEntry(fname, suite ~ ":" ~ p.path, fromJson(r["fixture"]), fromJson(r["viewport"]),
                "ua", extra);
        }
    }
    writefln("harvested %d fixtures from %d pages (%d excluded so far)", corpus.length, pages.length,
        excluded.length);

    // 4. Lay the fixtures out, and keep those whose layout is the page's in every engine.
    mkdirRecurse(runsDir);
    auto runs = runAll(corpus, name, engines.dup, css, k, timeout, runsDir);
    CorpusEntry[] kept;
    foreach (ref e; corpus)
    {
        const parents = flatten(*e.fixture).parents;
        string[] differ;
        foreach (ref run; runs)
        {
            auto t = e.name in run.fixtures;
            auto o = e.name in original.get(run.engine, null);
            if (o is null)
            {
                differ ~= run.engine ~ " (the page did not report this root)";
                continue;
            }
            if (t is null || t.error !is null || t.nodes.length != o.nodes.length || o.error !is null)
            {
                differ ~= run.engine ~ " (" ~ (t is null ? "not run" : t.error !is null ? t.error
                    : format!"%d nodes against the page's %d"(t.nodes.length, o.nodes.length)) ~ ")";
                continue;
            }
            const a = roundedEdges(*t, parents), b = roundedEdges(*o, parents);
            if (a != b)
            {
                size_t i;
                while (a[i] == b[i])
                    i++;
                differ ~= format!"%s (node %d: %s, the page %s)"(run.engine, i, a[i], b[i]);
            }
        }
        if (differ.length)
            excluded[e.name] = "the fixture does not lay out as the page does: " ~ differ.join("; ");
        else
            kept ~= e;
    }
    writefln("%s: %d of %d harvested fixtures lay out as their page in all three engines", name, kept.length,
        corpus.length);
    const corpusFile = buildPath(runsDir, name ~ ".corpus.jsonl");
    writeCorpus(corpusFile, name, kept, excluded);
    sw.stop();
    writefln("harvest and check: %.1f s", sw.peek.total!"msecs" / 1000.0);
    return vote(corpusFile, name, runs, out_, overrides, null);
}

@("harvest.fixtureName")
@safe pure unittest
{
    assert(fixtureName("/css/css-grid/subgrid/line-names-001.html", 0, 1) == "css-grid/subgrid/line-names-001");
    assert(fixtureName("/css/css-grid/a/b.xht", 1, 3) == "css-grid/a/b#2");
    assert(fixtureName("/Tests/LibWeb/Layout/input/grid/subgrid-columns.html", 0, 1) == "ladybird/grid/subgrid-columns");
}
