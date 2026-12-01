/**
 * The vote (`SCHEMA.md`, "status"): three engines' measurements of one
 * fixture become one golden record. Engines are compared on edge-rounded
 * boxes, never on widths (the research's §5.5).
 */
module oracle.vote;

import std.algorithm : all, canFind, countUntil, filter, map, max, min, sort;
import std.array : array;
import std.json : JSONType, JSONValue;
import std.math : abs, floor;

import oracle.features : featuresOf, outOfScope;
import oracle.tier : Probe, probeFailure, TierInfo, tierOf, tierTag;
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
    int[2][] lines; /// tier fixtures: [node, line count] for every element laying out inline content
}

/// One engine's run over a corpus.
struct Run
{
    string engine, version_, ua;
    Measured[string] fixtures;
    Probe[string] probe; /// the calibration probe at each font size of the corpus's tier fixtures, by `sizeKey`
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
    string name, why, spec, review, decided, follows, decision;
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
    const modes = outOfScope(fixture, viewport, base);
    if (modes.length)
        rec["outOfScope"] = JSONValue(modes);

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
            if (m.lines.length)
                v["lines"] = JSONValue(m.lines.map!(l => JSONValue(l[])).array);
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

    // The fractional-font tier: decided from the inputs alone (oracle.tier).
    const tier = tierOf(fixture, viewport, base);
    const nonAhem = rec["features"].array.canFind!(x => x.str == "non-ahem-font");
    void plainVote()
    {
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
    }
    if (tier.inTier && !nonAhem)
        voteTier(rec, name, tier, runs, rounded, relative, parents);
    else
        plainVote();

    if (override_ !is null)
    {
        JSONValue o = JSONValue.emptyObject;
        o["review"] = override_.review;
        o["why"] = override_.why;
        if (override_.spec.length)
            o["spec"] = override_.spec;
        if (override_.follows.length)
            o["follows"] = override_.follows;
        if (override_.decided.length)
            o["decided"] = override_.decided;
        if (override_.decision.length)
            o["decision"] = override_.decision;
        rec["override"] = o;
        // Only an approved override supplies (or replaces) the golden; a proposed or rejected one is
        // shown and supplies nothing.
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
            // Exact unless the layout the override follows is off the pixel grid (a fractional
            // derivation is compared with the 1 px tolerance, like any subpixel golden).
            bool exact = true;
            foreach (ref run; runs)
                if (run.engine == override_.follows)
                    if (auto m = name in run.fixtures)
                        if (m.error is null)
                            exact = m.nodes.all!(b => isIntegral(b.x) && isIntegral(b.y) && isIntegral(b.w)
                                && isIntegral(b.h)) && isIntegral(m.ox) && isIntegral(m.oy);
            rec["exact"] = exact;
            if (!exact)
                addFeatures(rec, ["subpixel"]);
        }
    }
    return rec;
}

/// Adds `tags` to the record's feature tags, keeping them sorted and unique.
private void addFeatures(ref JSONValue rec, string[] tags)
{
    import std.algorithm : uniq;

    auto f = rec["features"].array.map!(x => x.str).array ~ tags;
    sort(f);
    rec["features"] = JSONValue(f.uniq.array);
}

/// The vote of a fractional-font tier fixture (`SCHEMA.md`, "The fractional-font tier"): only engines whose
/// calibration probe is exact at every font size the fixture uses vote; their line counts must match; the
/// golden is the per-edge median of three voters (each within 1 px of it), or of two voters within 1 px of
/// each other, and an engine under test must be within 1 px of every voter (`expected.tier.lo`/`hi`).
private void voteTier(ref JSONValue rec, string name, in TierInfo tier, const(Run)[] runs,
    long[4][][string] rounded, double[4][][string] relative, in int[] parents)
{
    import oracle.jsonout : canonical;

    enum eps = 1e-6;
    JSONValue t = JSONValue.emptyObject;
    t["why"] = JSONValue(tier.why.length > 8 ? tier.why[0 .. 8] ~ "..." : tier.why.dup);
    t["sizes"] = JSONValue(tier.sizes.dup);
    t["glyphSizes"] = JSONValue(tier.glyphSizes.dup);
    JSONValue probe = JSONValue.emptyObject, excluded = JSONValue.emptyObject;
    string[] voters;
    foreach (ref run; runs)
    {
        const e = run.engine;
        JSONValue pe = JSONValue.emptyObject;
        string why;
        foreach (k; tier.sizes)
        {
            Probe p;
            if (auto q = k in run.probe)
                p = *q;
            pe[k] = JSONValue([p.glyph1, p.glyph4, p.atom1, p.atom4]);
            if (why is null)
                why = probeFailure(k, p, tier.glyphSizes.canFind(k));
        }
        probe[e] = pe;
        if (e !in relative)
            why = "no layout: " ~ rec["votes"][e]["error"].str;
        if (why !is null)
            excluded[e] = "probe: " ~ why;
        else
            voters ~= e;
    }

    // Line counts: every voter's must be the same; a lone differing one of three does not vote.
    string linesOf(string e)
    {
        auto v = "lines" in rec["votes"][e].object;
        return v is null ? "[]" : canonical(*v);
    }

    string[][string] byLines;
    foreach (e; voters)
        byLines[linesOf(e)] ~= e;
    string[] agree = voters.length < 2 ? voters.dup : null; // one voter: nothing to compare, and no golden
    foreach (k, es; byLines)
        if (es.length >= 2 && es.length > agree.length)
            agree = es.dup;
    foreach (e; voters)
        if (voters.length >= 2 && !agree.canFind(e))
            excluded[e] = "line counts " ~ linesOf(e) ~ (agree.length ? " != " ~ linesOf(agree[0]) : " (no two voters agree)");
    sort!((a, b) => engines.countUntil(a) < engines.countUntil(b))(agree);

    const n = parents.length;
    auto med = new double[4][](n), lo = new double[4][](n), hi = new double[4][](n);
    string rule;
    bool within(string e, double[4][] c, double d)
    {
        foreach (i; 0 .. n)
            foreach (k; 0 .. 4)
                if (abs(relative[e][i][k] - c[i][k]) > d + eps)
                    return false;
        return true;
    }

    if (agree.length == 3)
    {
        foreach (i; 0 .. n)
            foreach (k; 0 .. 4)
                med[i][k] = median(agree.map!(e => relative[e][i][k]).array);
        auto pass = agree.filter!(e => within(e, med, 1)).array;
        if (pass.length == 3)
        {
            rule = "median";
            foreach (i; 0 .. n)
                foreach (k; 0 .. 4)
                {
                    lo[i][k] = med[i][k] - 1;
                    hi[i][k] = med[i][k] + 1;
                }
        }
        else
        {
            foreach (e; agree)
                if (!pass.canFind(e))
                    excluded[e] = "more than 1 px from the three voters' median";
            agree = pass;
        }
    }
    if (agree.length == 2)
    {
        if (within(agree[0], relative[agree[1]], 1))
        {
            rule = "pair";
            foreach (i; 0 .. n)
                foreach (k; 0 .. 4)
                {
                    const a = relative[agree[0]][i][k], b = relative[agree[1]][i][k];
                    med[i][k] = (a + b) / 2;
                    lo[i][k] = max(a, b) - 1;
                    hi[i][k] = min(a, b) + 1;
                }
        }
        else
        {
            foreach (e; agree)
                excluded[e] = agree[0] ~ " and " ~ agree[1] ~ " are more than 1 px apart";
            agree = null;
        }
    }
    if (rule is null)
        agree = null;
    t["probe"] = probe;
    if (excluded.object.length)
        t["excluded"] = excluded;
    rec["tier"] = t;
    addFeatures(rec, [tierTag, "subpixel"]);
    rec["exact"] = false;

    const voted = runs.map!(r => r.engine).array;
    if (agree.length == 0)
    {
        rec["status"] = "disputed";
        return;
    }
    rec["status"] = agree.length == engines.length ? "agreed" : "majority";
    rec["agree"] = JSONValue(agree);
    if (agree.length < voted.length)
        rec["dissent"] = JSONValue(voted.filterOut(agree));

    long[4][] golden;
    foreach (q; med)
        golden ~= [jsRound(q[0]), jsRound(q[1]), jsRound(q[2]), jsRound(q[3])];
    JSONValue expected = JSONValue.emptyObject;
    expected["edges"] = JSONValue(golden.map!(q => JSONValue(q[])).array);
    expected["nodes"] = JSONValue(boxesFromEdges(med, parents).map!(b => JSONValue([b.x, b.y, b.w, b.h])).array);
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
    JSONValue et = JSONValue.emptyObject;
    et["rule"] = rule;
    et["voters"] = JSONValue(agree);
    JSONValue ve = JSONValue.emptyObject;
    foreach (e; agree)
        ve[e] = JSONValue(relative[e].map!(q => JSONValue(q[])).array);
    et["edges"] = ve;
    et["median"] = JSONValue(med.map!(q => JSONValue(q[])).array);
    et["lo"] = JSONValue(lo.map!(q => JSONValue(q[])).array);
    et["hi"] = JSONValue(hi.map!(q => JSONValue(q[])).array);
    et["lines"] = rec["votes"][agree[0]].object.get("lines", JSONValue(JSONValue[].init));
    expected["tier"] = et;
    rec["expected"] = expected;

    JSONValue delta = JSONValue.emptyObject;
    foreach (e; voted)
        if (!agree.canFind(e))
        {
            if (auto r = e in rounded)
            {
                long d = 0;
                foreach (i, q; *r)
                    foreach (k; 0 .. 4)
                        d = max(d, abs(q[k] - golden[i][k]));
                delta[e] = d;
            }
            else
                delta[e] = null;
        }
    if (delta.object.length)
        rec["dissentDelta"] = delta;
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

@("vote.override.reviews")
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

    auto runs = [mk("chromium", 13.5), mk("firefox", 40), mk("webkit", 60)];
    auto edges = JSONValue([JSONValue([0, 0, 100, 10]), JSONValue([0, 0, 14, 10])]);
    auto approved = Override("f", "why", "spec", "approved", "2026-11-30", "chromium", null, edges);
    auto a = voteFixture("f", "t", null, *fx, null, runs, &approved);
    assert(a["status"].str == "disputed" && a["expected"]["edges"] == edges);
    assert(a["exact"].type == JSONType.false_, "follows a fractional layout: compared within 1 px");
    assert(a["override"]["decided"].str == "2026-11-30");
    auto rejected = Override("f", "why", "spec", "rejected", "2026-11-30", "spec", "the majority", edges);
    auto r = voteFixture("f", "t", null, *fx, null, [mk("chromium", 40), mk("firefox", 40), mk("webkit", 60)], &rejected);
    assert(r["status"].str == "majority" && r["expected"]["edges"].array[1].array[2].integer == 40);
    assert(r["override"]["review"].str == "rejected" && r["override"]["decision"].str == "the majority");
}

@("vote.tier")
unittest
{
    import oracle.fixture : parseHtml;

    // A 12.5 px font: the tier. WebKit's Ahem advances snap (its probe fails): it does not vote.
    auto fx = parseHtml(`<div id="test-root" style="display: block; width: 100px;">`
        ~ `<div style="display: block; font-size: 12.5px;">HH</div></div>`)[0];
    Run mk(string e, double h, double glyph, int lines = 1)
    {
        Run r;
        r.engine = e;
        r.fixtures["f"] = Measured(null, [Box(0, 0, 100, h), Box(0, 0, 100, h)], 0, 0, null, null, null,
            [[1, lines]]);
        r.probe["10"] = Probe(10, 40, 10, 40);
        r.probe["12.5"] = Probe(glyph, 4 * glyph, 12.5, 50);
        return r;
    }

    auto rec = voteFixture("f", "t", null, *fx, null, [mk("chromium", 12.5, 12.5), mk("firefox", 12.516, 12.5),
        mk("webkit", 13, 13)], null);
    assert(rec["features"].array.canFind(JSONValue("fractional-font")));
    assert(rec["status"].str == "majority" && rec["dissent"].array == [JSONValue("webkit")]);
    assert("webkit" in rec["tier"]["excluded"].object);
    const t = rec["expected"]["tier"];
    assert(t["rule"].str == "pair" && t["lines"].array[0].array[1].integer == 1);
    // Within 1 px of each voter: [12.516 - 1, 12.5 + 1].
    assert(abs(t["lo"].array[0].array[3].floating - 11.516) < 1e-9 && t["hi"].array[0].array[3].floating == 13.5);

    // Three voters, one more than 1 px from the median: it dissents.
    auto three = voteFixture("f", "t", null, *fx, null, [mk("chromium", 12.5, 12.5), mk("firefox", 12.516, 12.5),
        mk("webkit", 14, 12.5)], null);
    assert(three["status"].str == "majority" && three["dissent"].array == [JSONValue("webkit")]);
    auto agreed = voteFixture("f", "t", null, *fx, null, [mk("chromium", 12.5, 12.5), mk("firefox", 12.516, 12.5),
        mk("webkit", 12.75, 12.5)], null);
    assert(agreed["status"].str == "agreed" && agreed["expected"]["tier"]["rule"].str == "median");
    // A line count that differs: that engine does not vote.
    auto lines = voteFixture("f", "t", null, *fx, null, [mk("chromium", 12.5, 12.5), mk("firefox", 12.516, 12.5),
        mk("webkit", 12.5, 12.5, 2)], null);
    assert(lines["status"].str == "majority" && "webkit" in lines["tier"]["excluded"].object);
}
