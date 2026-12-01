/**
 * The vote (`SCHEMA.md`, "status"): three engines' measurements of one
 * fixture become one golden record. Engines are compared on edge-rounded
 * boxes, never on widths (the research's §5.5).
 */
module oracle.vote;

import std.algorithm : all, canFind, map, max, sort;
import std.array : array;
import std.json : JSONType, JSONValue;
import std.math : abs, floor;

import oracle.features : featuresOf;
import oracle.fixture : Element, Flat, flatten, renderBody, toJson;

/// The engines that vote, in the order goldens list them.
immutable string[] engines = ["chromium", "firefox", "webkit"];

/// Preference among agreeing engines for the track lists a golden reports.
immutable string[] trackPreference = ["chromium", "webkit", "firefox"];

/// A border box, relative to the parent element's border box.
struct Box
{
    double x, y, w, h;
}

/// One engine's measurement of one fixture.
struct Measured
{
    string error; /// non-null: the fixture failed in this engine
    Box[] nodes; /// pre-order; the root at (0, 0)
    double ox = 0, oy = 0; /// the root's offset in the page
    string columns, rows; /// the root's resolved `grid-template-*`
    Box[] first; /// non-empty: the boxes before a second round of layout queries changed them (unstable)
}

/// One engine's run over a corpus.
struct Run
{
    string engine, version_, ua;
    Measured[string] fixtures;
}

/// JavaScript's `Math.round`: halves go up.
long jsRound(double v) @safe pure nothrow @nogc => cast(long) floor(v + 0.5);

/// Absolute unrounded edges [l, t, r, b] of every node, relative to the page.
double[4][] absoluteEdges(in Measured m, in int[] parents) @safe pure nothrow
{
    auto a = new double[4][](m.nodes.length);
    foreach (i, b; m.nodes)
    {
        const p = parents[i];
        const px = p < 0 ? m.ox : a[p][0], py = p < 0 ? m.oy : a[p][1];
        const x = p < 0 ? 0 : b.x, y = p < 0 ? 0 : b.y;
        a[i] = [px + x, py + y, px + x + b.w, py + y + b.h];
    }
    return a;
}

/// Edge-rounded boxes [l, t, r, b], relative to the root's rounded origin.
long[4][] roundedEdges(in Measured m, in int[] parents) @safe pure nothrow
{
    const a = absoluteEdges(m, parents);
    auto r = new long[4][](a.length);
    if (a.length == 0)
        return r;
    const ol = jsRound(a[0][0]), ot = jsRound(a[0][1]);
    foreach (i, e; a)
        r[i] = [jsRound(e[0]) - ol, jsRound(e[1]) - ot, jsRound(e[2]) - ol, jsRound(e[3]) - ot];
    return r;
}

/// Parent-relative boxes from root-relative edges.
Box[] boxesFromEdges(T)(in T[4][] e, in int[] parents)
{
    auto b = new Box[](e.length);
    foreach (i, q; e)
    {
        const p = parents[i];
        const px = p < 0 ? q[0] : e[p][0], py = p < 0 ? q[1] : e[p][1];
        b[i] = Box(q[0] - px, q[1] - py, q[2] - q[0], q[3] - q[1]);
    }
    return b;
}

private bool isIntegral(double v) @safe pure nothrow @nogc => abs(v - floor(v + 0.5)) < 1e-9;

/// An approved spec override: the golden for a fixture the engines do not settle.
struct Override
{
    string name, why, spec, review;
    JSONValue edges; /// [l, t, r, b] per node, root-relative, or null
    JSONValue nodes; /// [x, y, w, h] per node, parent-relative, or null
}

/// Votes one fixture. `fixture` is its tree; `runs` the engines that ran it.
JSONValue voteFixture(string name, string corpus, string source, ref const Element fixture,
    const(Element)* viewport, const(Run)[] runs, const(Override)* override_, string base = null,
    JSONValue extra = JSONValue.init)
{
    const flat = flatten(fixture);
    const parents = flat.parents;

    JSONValue rec = JSONValue.emptyObject;
    rec["name"] = name;
    rec["corpus"] = corpus;
    if (source.length)
        rec["source"] = source;
    rec["fixture"] = toJson(fixture);
    if (viewport !is null)
        rec["viewport"] = toJson(*viewport);
    if (base.length)
        rec["base"] = base;
    if (extra.type == JSONType.object)
        foreach (string k, x; extra.object)
            rec[k] = x;
    rec["html"] = renderBody(fixture, viewport, base != "ua");
    rec["features"] = JSONValue(featuresOf(fixture, base));

    // Per-engine votes, and each valid one's rounded edges.
    JSONValue votes = JSONValue.emptyObject;
    long[4][][string] rounded;
    double[4][][string] relative; // unrounded edges, relative to the root's top-left
    foreach (ref run; runs)
    {
        JSONValue v = JSONValue.emptyObject;
        auto m = name in run.fixtures;
        if (m is null)
            v["error"] = "not run";
        else if (m.error !is null)
            v["error"] = m.error;
        else if (m.nodes.length != flat.elements.length)
            v["error"] = "node count " ~ toStr(m.nodes.length) ~ " != fixture's " ~ toStr(flat.elements.length);
        else
        {
            v["nodes"] = JSONValue(m.nodes.map!(b => JSONValue([b.x, b.y, b.w, b.h])).array);
            if (m.ox != 0 || m.oy != 0)
                v["origin"] = JSONValue([m.ox, m.oy]);
            v["columns"] = m.columns;
            v["rows"] = m.rows;
            if (m.first.length)
            {
                v["unstable"] = true;
                v["first"] = JSONValue(m.first.map!(b => JSONValue([b.x, b.y, b.w, b.h])).array);
            }
            rounded[run.engine] = roundedEdges(*m, parents);
            auto a = absoluteEdges(*m, parents);
            const ox = a[0][0], oy = a[0][1];
            foreach (ref q; a)
                q = [q[0] - ox, q[1] - oy, q[2] - ox, q[3] - oy];
            relative[run.engine] = a;
        }
        votes[run.engine] = v;
    }
    rec["votes"] = votes;

    // Classes of engines with the same layout: identical rounded edges, or (the research's §5.5)
    // off the pixel grid and within 1 px at every unrounded edge (Gecko's 1/60 px against
    // Blink's and WebKit's 1/64 px can round an edge either way).
    bool same(string x, string y)
    {
        if (rounded[x] == rounded[y])
            return true;
        bool fractional;
        double worst = 0;
        foreach (i, q; relative[x])
            foreach (k; 0 .. 4)
            {
                fractional = fractional || !isIntegral(q[k]) || !isIntegral(relative[y][i][k]);
                worst = max(worst, abs(q[k] - relative[y][i][k]));
            }
        return fractional && worst < 1;
    }

    string[][] classes;
    foreach (e; engines)
    {
        if (e !in rounded)
            continue;
        bool placed = false;
        foreach (ref c; classes)
            if (c.all!(x => same(x, e)))
            {
                c ~= e;
                placed = true;
                break;
            }
        if (!placed)
            classes ~= [e];
    }
    sort!((a, b) => a.length > b.length)(classes);
    const voters = runs.map!(r => r.engine).array;

    string[] agree;
    if (classes.length && classes[0].length == voters.length && voters.length == engines.length)
        rec["status"] = "agreed";
    else if (classes.length && classes[0].length >= 2)
    {
        rec["status"] = "majority";
        rec["dissent"] = JSONValue(voters.filterOut(classes[0]));
    }
    else
        rec["status"] = "disputed";
    if (classes.length && classes[0].length >= 2)
        agree = classes[0].dup;

    if (agree.length)
    {
        rec["agree"] = JSONValue(agree);
        // Median of each unrounded root-relative edge over the agreeing engines.
        double[4][][] abses;
        bool exact = true;
        foreach (e; agree)
        {
            const run = runs.findRun(e);
            const m = run.fixtures[name];
            auto a = absoluteEdges(m, parents);
            const ox = a[0][0], oy = a[0][1];
            foreach (ref q; a)
                q = [q[0] - ox, q[1] - oy, q[2] - ox, q[3] - oy];
            exact = exact && m.nodes.all!(b => isIntegral(b.x) && isIntegral(b.y) && isIntegral(b.w) && isIntegral(b.h))
                && isIntegral(m.ox) && isIntegral(m.oy);
            abses ~= a;
        }
        auto med = new double[4][](parents.length);
        foreach (i; 0 .. parents.length)
            foreach (k; 0 .. 4)
                med[i][k] = median(abses.map!(a => a[i][k]).array);
        exact = exact && abses.all!(a => a == abses[0]);
        rec["exact"] = exact;
        if (!exact)
            rec["features"] = JSONValue(rec["features"].array.map!(x => x.str).array ~ "subpixel");

        JSONValue expected = JSONValue.emptyObject;
        expected["nodes"] = JSONValue(boxesFromEdges(med, parents).map!(b => JSONValue([b.x, b.y, b.w, b.h])).array);
        if (agree.all!(e => rounded[e] == rounded[agree[0]]))
            expected["edges"] = JSONValue(rounded[agree[0]].map!(q => JSONValue(q[])).array);
        else // agreeing within 1 px: the rounded medians
            expected["edges"] = JSONValue(med.map!(q => JSONValue([jsRound(q[0]), jsRound(q[1]), jsRound(q[2]),
                jsRound(q[3])])).array);
        foreach (e; trackPreference)
            if (agree.canFind(e))
            {
                const m = runs.findRun(e).fixtures[name];
                expected["columns"] = m.columns;
                expected["rows"] = m.rows;
                break;
            }
        bool tracksAgree = true;
        foreach (e; agree)
        {
            const m = runs.findRun(e).fixtures[name];
            tracksAgree = tracksAgree && m.columns == expected["columns"].str && m.rows == expected["rows"].str;
        }
        expected["tracksAgree"] = tracksAgree;
        rec["expected"] = expected;

        // How far each dissenter is from the majority, in px at the worst edge.
        if (agree.length < voters.length)
        {
            JSONValue delta = JSONValue.emptyObject;
            foreach (e; voters)
                if (!agree.canFind(e))
                {
                    if (auto r = e in rounded)
                    {
                        long d = 0;
                        foreach (i, q; *r)
                            foreach (k; 0 .. 4)
                                d = max(d, abs(q[k] - rounded[agree[0]][i][k]));
                        delta[e] = d;
                    }
                    else
                        delta[e] = null;
                }
            rec["dissentDelta"] = delta;
        }
    }
    else
        rec["exact"] = false;

    if (override_ !is null)
    {
        JSONValue o = JSONValue.emptyObject;
        o["review"] = override_.review;
        o["why"] = override_.why;
        if (override_.spec.length)
            o["spec"] = override_.spec;
        rec["override"] = o;
        // Only an approved override supplies (or replaces) the golden.
        if (override_.review == "approved")
        {
            JSONValue expected = JSONValue.emptyObject;
            if (override_.edges.type == JSONType.array)
            {
                expected["edges"] = override_.edges;
                long[4][] q;
                foreach (e; override_.edges.array)
                    q ~= [e[0].integer, e[1].integer, e[2].integer, e[3].integer];
                expected["nodes"] = JSONValue(boxesFromEdges(q, parents).map!(b => JSONValue([b.x, b.y, b.w, b.h])).array);
            }
            rec["expected"] = expected;
            rec["exact"] = true;
        }
    }
    return rec;
}

private string toStr(size_t n)
{
    import std.conv : to;

    return n.to!string;
}

private string[] filterOut(const(string)[] all_, const(string)[] drop)
{
    string[] r;
    foreach (e; all_)
        if (!drop.canFind(e))
            r ~= e;
    return r;
}

private const(Run) findRun(const(Run)[] runs, string engine)
{
    foreach (ref r; runs)
        if (r.engine == engine)
            return r;
    assert(0, "no run for " ~ engine);
}

private double median(double[] v)
{
    sort(v);
    return v.length % 2 ? v[$ / 2] : (v[$ / 2 - 1] + v[$ / 2]) / 2;
}

@("vote.majority")
unittest
{
    import oracle.fixture : parseHtml;

    auto fx = parseHtml(`<div id="test-root" style="display: grid"><div></div></div>`)[0];
    Run mk(string e, double w)
    {
        Run r;
        r.engine = e;
        r.fixtures["f"] = Measured(null, [Box(0, 0, 100, 10), Box(0, 0, w, 10)], 0, 0, "100px", "10px");
        return r;
    }

    auto rec = voteFixture("f", "t", null, *fx, null, [mk("chromium", 33.33), mk("firefox", 40), mk("webkit", 33.34)], null);
    assert(rec["status"].str == "majority");
    assert(rec["dissent"].array[0].str == "firefox");
    assert(rec["dissentDelta"]["firefox"].integer == 7);
    assert(rec["exact"].type == JSONType.false_);
    assert(rec["expected"]["edges"].array[1].array[2].integer == 33);

    auto all3 = voteFixture("f", "t", null, *fx, null, [mk("chromium", 40), mk("firefox", 40), mk("webkit", 40)], null);
    assert(all3["status"].str == "agreed" && all3["exact"].type == JSONType.true_);
    auto none = voteFixture("f", "t", null, *fx, null, [mk("chromium", 40), mk("firefox", 50), mk("webkit", 60)], null);
    assert(none["status"].str == "disputed" && "expected" !in none.object);
}

@("vote.roundedEdges.notWidths")
@safe pure nothrow unittest
{
    // Three 33.333 px siblings: rounding widths gives 33 + 33 + 33; edges give 0, 33, 67, 100.
    const m = Measured(null, [Box(0, 0, 100, 10), Box(0, 0, 33.333, 10), Box(33.333, 0, 33.333, 10),
        Box(66.667, 0, 33.333, 10)]);
    const r = roundedEdges(m, [-1, 0, 0, 0]);
    assert(r[2] == [33, 0, 67, 10] && r[3] == [67, 0, 100, 10]);
}
