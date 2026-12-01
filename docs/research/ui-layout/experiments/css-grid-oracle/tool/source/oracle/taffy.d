/**
 * Taffy's corpus: its `test_fixtures/grid/*.html` as fixture trees, and the
 * Python prototype's `describeElement` output as raw runs (so its results
 * can be voted, and the D harness's checked against them).
 */
module oracle.taffy;

import std.algorithm : sort, startsWith;
import std.array : array;
import std.file : dirEntries, readText, SpanMode;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, stripExtension;

import oracle.fixture : Decl, Element, Flat, flatten, parseTestRoot;
import oracle.golden : CorpusEntry;
import oracle.vote : Box, Measured, Run;

/// The active grid fixtures of a Taffy checkout (an `x` prefix disables one).
/// `path`, when given, is a directory of gentest-format fixtures to read instead (the review corpus),
/// named `source` in each record.
CorpusEntry[] taffyCorpus(string taffy, out string[string] excluded, string dir = "grid", string path = null,
    string source = null)
{
    CorpusEntry[] c;
    auto files = dirEntries(path.length ? path : buildPath(taffy, "test_fixtures", dir), "*.html", SpanMode.shallow)
        .map_!(e => e.name).array;
    sort(files);
    foreach (f; files)
    {
        const name = f.baseName.stripExtension;
        if (name.startsWith("x"))
            continue;
        if (auto why = name in taffyExclusions)
        {
            excluded[name] = *why;
            continue;
        }
        auto t = parseTestRoot(readText(f));
        c ~= CorpusEntry(name, path.length ? source ~ ":" ~ f.baseName : "taffy:test_fixtures/" ~ dir ~ "/" ~ f.baseName,
            t.root, t.viewport);
    }
    return c;
}

private auto map_(alias f, R)(R r)
{
    import std.algorithm : map;

    return r.map!f;
}

private double num(in JSONValue v)
    => v.type == JSONType.integer ? v.integer : v.type == JSONType.uinteger ? v.uinteger : v.floating;

/// The computed `position` of a fixture element: the base stylesheet makes every div relative.
private string positionOf(const(Element)* e)
{
    const p = e.styleOf("position");
    return p.length ? p : "relative";
}

/// Converts one engine's `describeElement` output (the Python run) into a raw run.
Run importDescribe(string path, string engine, string version_, CorpusEntry[] corpus)
{
    auto j = parseJSON(readText(path));
    Run r;
    r.engine = engine;
    r.version_ = version_;
    if (auto u = "ua" in j.object)
        r.ua = u.str;
    foreach (ref c; corpus)
    {
        auto d = c.name in j["out"].object;
        Measured m;
        if (d is null)
            m.error = "not run";
        else if (auto e = "error" in d.object)
            m.error = e.str;
        else
        {
            const flat = flatten(*c.fixture);
            // describeElement's x and y are relative to the containing block
            // (test_helper.js `containingBlockElement`); ours to the parent.
            JSONValue[] described;
            void walk(JSONValue n)
            {
                described ~= n;
                foreach (ch; n["children"].array)
                    walk(ch);
            }

            walk(*d);
            if (described.length != flat.elements.length)
            {
                m.error = "describeElement tree does not match the fixture";
                r.fixtures[c.name] = m;
                continue;
            }
            auto ax = new double[](described.length), ay = new double[](described.length);
            foreach (i, n; described)
            {
                const u = n["unroundedLayout"];
                const p = flat.parents[i];
                if (p < 0)
                {
                    ax[i] = num(u["x"]);
                    ay[i] = num(u["y"]);
                    m.ox = ax[i];
                    m.oy = ay[i];
                    m.columns = stringOr(n, "resolvedGridTemplateColumns");
                    m.rows = stringOr(n, "resolvedGridTemplateRows");
                    m.nodes ~= Box(0, 0, num(u["width"]), num(u["height"]));
                    continue;
                }
                int cb = p;
                const pos = positionOf(flat.elements[i]);
                if (pos == "absolute" || pos == "fixed")
                {
                    cb = p;
                    while (cb != 0)
                    {
                        if (pos != "fixed" && positionOf(flat.elements[cb]) != "static")
                            break;
                        cb = flat.parents[cb];
                    }
                }
                ax[i] = ax[cb] + num(u["x"]);
                ay[i] = ay[cb] + num(u["y"]);
                m.nodes ~= Box(ax[i] - ax[p], ay[i] - ay[p], num(u["width"]), num(u["height"]));
            }
        }
        r.fixtures[c.name] = m;
    }
    return r;
}

private string stringOr(JSONValue n, string k)
{
    auto v = k in n.object;
    return v && v.type == JSONType.string ? v.str : null;
}

/// Taffy fixtures the corpus leaves out, and why.
immutable string[string] taffyExclusions;

shared static this()
{
    enum overlarge = "builds an 84 KB `repeat(auto-fill, 1px x 21000)` track list in a <script> to probe the "
        ~ "UA's track limit, which css-grid-2 #overlarge-grids leaves UA-defined; written as an inline style, Firefox 158 "
        ~ "does not finish laying it out in 280 s and Chromium 156 drops the declaration (89990 px instead of "
        ~ "the scripted 8999 px), so the fixture has no engine-independent inline form";
    taffyExclusions = [
        "grid_overlarge_auto_repeat_track_list_over_u16": overlarge,
        "grid_overlarge_auto_repeat_fixed_plus_large_track_list": overlarge,
    ];
}
