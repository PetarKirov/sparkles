/**
 * Running pages in the three engines at once, and turning what they `POST`
 * into raw runs.
 */
module oracle.runner;

import core.thread : Thread;
import core.time : seconds;
import std.file : mkdirRecurse;
import std.json : JSONType, JSONValue;
import std.path : buildPath;
import std.stdio : writefln;

import oracle.golden : CorpusEntry, linesOf, probesOf, writeRun;
import oracle.harness : EngineResult, runEngine;
import oracle.jsonout : canonical;
import oracle.page : batchPage;
import oracle.vote : Box, Measured, Run;

/// Serves `page` to every engine of `engineNames` in parallel; their results in the same order.
EngineResult[] runPages(string page, string[] engineNames, int timeoutSeconds, string pagePath = "/",
    string staticRoot = null)
{
    auto results = new EngineResult[](engineNames.length);
    Thread[] threads;
    // A delegate made in the loop would share `i` and `e` (D closures capture the variable): bind them here.
    Thread worker(size_t i, string e)
    {
        return new Thread({
            try
                results[i] = runEngine(e, page, timeoutSeconds.seconds, pagePath, staticRoot);
            catch (Exception ex)
                results[i] = EngineResult(e, null, ex.msg);
        });
    }

    // $CSS_GRID_ORACLE_SERIAL: one engine at a time, for a host short of memory.
    import std.process : environment;

    const serial = environment.get("CSS_GRID_ORACLE_SERIAL", null).length > 0;
    foreach (i, e; engineNames)
    {
        auto t = worker(i, e);
        t.start();
        if (serial)
            t.join();
        else
            threads ~= t;
    }
    foreach (t; threads)
        t.join();
    return results;
}

/// One measurement as the page reports it.
Measured measuredOf(in JSONValue f)
{
    Measured m;
    if (auto er = "error" in f.object)
    {
        m.error = er.str;
        return m;
    }
    foreach (n; f["nodes"].array)
        m.nodes ~= Box(n[0].get!double, n[1].get!double, n[2].get!double, n[3].get!double);
    m.ox = f["origin"][0].get!double;
    m.oy = f["origin"][1].get!double;
    m.columns = f["columns"].type == JSONType.string ? f["columns"].str : null;
    m.rows = f["rows"].type == JSONType.string ? f["rows"].str : null;
    if (auto fs = "first" in f.object)
        foreach (n; fs.array)
            m.first ~= Box(n[0].get!double, n[1].get!double, n[2].get!double, n[3].get!double);
    m.lines = linesOf(f);
    return m;
}

/// Runs `corpus` in `engineNames`, all in parallel, writing `<outDir>/<engine>.json`.
Run[] runAll(CorpusEntry[] corpus, string corpusName, string[] engineNames, string css, int k,
    int timeoutSeconds, string outDir)
{
    const page = batchPage(corpus, css, uaCss(corpus), k);
    auto results = runPages(page, engineNames, timeoutSeconds);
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
            run.fixtures[name] = measuredOf(f);
        run.probe = probesOf(r.result["calibration"]);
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
        writefln("%s %s: %d fixtures (%d unstable), calibration %s, in-page %.2f s, wall %.2f s", r.engine,
            r.version_, run.fixtures.length, unstable, canonical(r.result["calibration"]),
            (timing["calibrationMs"].get!double + timing["measureMs"].get!double) / 1000, r.wallSeconds);
        runs ~= run;
    }
    return runs;
}

/// The base stylesheet: `path`, else Taffy's from the pinned flake input.
string baseCss(string path)
{
    import std.file : readText;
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

/// The stylesheet of a "ua" fixture's page: WPT's Ahem as a data URL, nothing else. Empty when no
/// fixture of `corpus` needs it.
string uaCss(const(CorpusEntry)[] corpus)
{
    import std.algorithm : any;
    import std.base64 : Base64;
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;

    if (!corpus.any!(e => e.base == "ua"))
        return null;
    return ahemFontFace();
}

/// WPT's Ahem as an `@font-face` with a data URL.
string ahemFontFace()
{
    import std.base64 : Base64;
    import std.file : read;
    import std.process : environment;

    const wpt = environment.get("SPARKLES_WPT_CSS_GRID", null);
    if (wpt.length == 0)
        throw new Exception("WPT and Ladybird fixtures need WPT's Ahem: run from `nix develop .#ui-research` "
            ~ "($SPARKLES_WPT_CSS_GRID is unset)");
    const ttf = cast(const(ubyte)[]) read(buildPath(wpt, "fonts", "Ahem.ttf"));
    return "@font-face { font-family: Ahem; src: url(data:font/ttf;base64," ~ Base64.encode(ttf).idup ~ "); }";
}
