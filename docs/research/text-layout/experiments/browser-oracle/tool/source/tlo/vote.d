/**
 * The vote over the three engines' lines, and `sparkles:text-layout`'s lines
 * held against it.
 *
 * A case (one fixture at one width) is voted as the UI-Q9 oracle votes a
 * fractional-font fixture (`ui-q9-iter/fixtures/oracle/SCHEMA.md`, "The
 * fractional-font tier"): the break positions must be identical; each line's
 * width (its end edge, the start edge being the line's origin) is the median
 * of three voters, every voter within 1 px of it, or the midpoint of two
 * voters within 1 px of each other. An engine under test must break at the
 * same positions and put every line's end within `[lo, hi]`.
 */
module tlo.vote;

import std.algorithm : canFind, filter, map, max, min, sort, sum;
import std.array : array, join;
import std.conv : to;
import std.format : format;
import std.json : JSONValue;
import std.math : abs, floor;
import std.range : iota;

import tlo.fixture : Fixture, num, visibleText;

/// One engine's lines of one case.
struct Lines
{
    long[] breaks; /// visible code points before each line
    double[] widths;
    bool error;
}

/// A run's cases by key.
Lines[string] linesOf(in JSONValue run)
{
    Lines[string] r;
    foreach (c; run["cases"].array)
    {
        Lines l;
        if ("error" in c.object)
            l.error = true;
        else
            foreach (ln; c["lines"].array)
            {
                l.breaks ~= cast(long) num(ln["vis"]);
                l.widths ~= num(ln["width"]);
            }
        r[key(c["name"].str, num(c["width"]))] = l;
    }
    return r;
}

/// The key of a case.
string key(string name, double width) => format!"%s@%g"(name, width);

/// The vote of one case.
struct Golden
{
    string status; /// agreed, majority or disputed
    string[] agree;
    string dissent, dissentWhy; /// majority only: the third engine, and whether its breaks or widths differ
    long[] breaks;
    double[] median, lo, hi;
}

enum string[] engines = ["chromium", "firefox", "webkit"];

/// Votes one case over `votes` (by engine; absent or failed engines do not vote).
Golden voteCase(in Lines[string] votes)
{
    Golden g;
    string[] voters = engines.filter!(e => e in votes && !votes[e].error).array;
    // Classes of identical breaks, largest first.
    string[][] classes;
    foreach (e; voters)
    {
        bool placed;
        foreach (ref c; classes)
            if (votes[c[0]].breaks == votes[e].breaks)
            {
                c ~= e;
                placed = true;
                break;
            }
        if (!placed)
            classes ~= [e];
    }
    classes.sort!((a, b) => a.length > b.length);
    if (!classes.length || classes[0].length < 2)
    {
        g = Golden.init;
        g.status = "disputed";
        return g;
    }
    auto top = classes[0];
    g.breaks = votes[top[0]].breaks.dup;
    const n = g.breaks.length;
    if (top.length == 3)
    {
        double[] med = new double[](n);
        foreach (i; 0 .. n)
        {
            double[] ws = top.map!(e => cast(double) votes[e].widths[i]).array;
            ws.sort;
            med[i] = ws[1];
        }
        string[] outside = top.filter!(e => iota(n).canFindIdx!(i => abs(votes[e].widths[i] - med[i]) > 1)).array;
        if (!outside.length)
        {
            g.status = "agreed";
            g.agree = top.dup;
            g.median = med;
            g.lo = med.map!(x => x - 1).array;
            g.hi = med.map!(x => x + 1).array;
            return g;
        }
        if (outside.length > 1)
        {
            g = Golden.init;
            g.status = "disputed";
            return g;
        }
        g.dissent = outside[0];
        g.dissentWhy = "widths";
        top = top.filter!(e => e != outside[0]).array;
    }
    else
    {
        g.dissent = voters.filter!(e => !top.canFind(e)).array.join(",");
        if (!g.dissent.length)
            g.dissent = engines.filter!(e => !top.canFind(e)).array.join(",");
        g.dissentWhy = voters.length == 3 ? "breaks" : "no vote";
    }
    // Two voters: their midpoint, each within 1 px of the other.
    const a = votes[top[0]].widths, b = votes[top[1]].widths;
    foreach (i; 0 .. n)
        if (abs(a[i] - b[i]) > 1)
        {
            g = Golden.init;
            g.status = "disputed";
            return g;
        }
    g.status = "majority";
    g.agree = top.dup;
    g.median = iota(n).map!(i => (a[i] + b[i]) / 2).array;
    g.lo = iota(n).map!(i => max(a[i], b[i]) - 1).array;
    g.hi = iota(n).map!(i => min(a[i], b[i]) + 1).array;
    return g;
}

private bool canFindIdx(alias pred, R)(R r)
{
    foreach (i; r)
        if (pred(i))
            return true;
    return false;
}

/**
 * The breaks-only vote: all three engines vote on where lines break, widths
 * aside, WebKitGTK's whole-pixel advances included. `median` is the mean of
 * the agreeing engines' widths (for the fit heuristic only); `lo`/`hi` are
 * empty.
 */
Golden voteBreaks(in Lines[string] every)
{
    Golden g;
    string[] voters = engines.filter!(e => e in every && !every[e].error).array;
    string[][] classes;
    foreach (e; voters)
    {
        bool placed;
        foreach (ref c; classes)
            if (every[c[0]].breaks == every[e].breaks)
            {
                c ~= e;
                placed = true;
                break;
            }
        if (!placed)
            classes ~= [e];
    }
    classes.sort!((a, b) => a.length > b.length);
    if (!classes.length || classes[0].length < 2)
    {
        g.status = "disputed";
        return g;
    }
    const top = classes[0];
    g.status = top.length == 3 ? "agreed" : "majority";
    g.agree = top.dup;
    g.dissent = voters.filter!(e => !top.canFind(e)).array.join(",");
    g.breaks = every[top[0]].breaks.dup;
    g.median = iota(g.breaks.length).map!(i => top.map!(e => cast(double) every[e].widths[i]).sum / top.length).array;
    return g;
}

/// How text-layout's lines of a case compare with the vote.
struct Verdict
{
    bool breaksMatch, widthsOk;
    string cls; /// null when both hold
    string context; /// the text around the first differing break, `|` at the vote's, `^` at ours
    long line = -1, golden = -1, ours = -1;
    string[] matchesEngines; /// the engines whose breaks are ours
}

/// Holds `tl` against `g` for fixture `fx` at `width`.
Verdict judge(in Fixture fx, double width, in Golden g, in Lines tl, in Lines[string] votes, bool breaksOnly = false)
{
    Verdict v;
    foreach (e; engines)
        if (e in votes && !votes[e].error && votes[e].breaks == tl.breaks)
            v.matchesEngines ~= e;
    if (!g.breaks.length)
        return v;
    v.breaksMatch = tl.breaks == g.breaks;
    if (v.breaksMatch && breaksOnly)
        return v;
    if (v.breaksMatch)
    {
        v.widthsOk = true;
        foreach (i, w; tl.widths)
            if (w < g.lo[i] - 1e-6 || w > g.hi[i] + 1e-6)
                v.widthsOk = false;
        if (!v.widthsOk)
            v.cls = "width";
        return v;
    }
    const V = visibleText(fx.text);
    size_t i;
    while (i < g.breaks.length && i < tl.breaks.length && g.breaks[i] == tl.breaks[i])
        ++i;
    const gb = i < g.breaks.length ? g.breaks[i] : cast(long) V.length;
    const tb = i < tl.breaks.length ? tl.breaks[i] : cast(long) V.length;
    v.line = cast(long) i - 1;
    v.golden = gb;
    v.ours = tb;
    v.context = context(V, gb, tb);
    v.cls = classify(fx, width, V, gb, tb, i, g, tl);
    return v;
}

private string context(in dstring V, long gb, long tb)
{
    const lo = max(0L, min(gb, tb) - 6), hi = min(cast(long) V.length, max(gb, tb) + 6);
    dstring s;
    foreach (k; lo .. hi + 1)
    {
        if (k == gb)
            s ~= '|';
        if (k == tb)
            s ~= '^';
        if (k < hi)
            s ~= V[k];
    }
    return s.to!string;
}

private bool dictionaryScript(dchar c)
    => (c >= 0x0E00 && c <= 0x0EFF) || (c >= 0x1780 && c <= 0x17FF) || (c >= 0x1000 && c <= 0x109F);

/// Characters around which CSS's CJK line breaking differs from untailored UAX #14.
private bool cjkTailored(dchar c)
    => "ぁぃぅぇぉっゃゅょゎゕゖァィゥェォッャュョヮヵヶㇰㇱㇲㇳㇴㇵㇶㇷㇸㇹㇺㇻㇼㇽㇾㇿーｰ々〻ゝゞヽヾ〜゠‐–—―‥…・‼⁇⁈⁉！？%％℃‰¥￥$＄°′″"d
        .canFind(c);

private string classify(in Fixture fx, double width, in dstring V, long gb, long tb, size_t i, in Golden g,
    in Lines tl)
{
    dchar at(long k) => k >= 0 && k < V.length ? V[k] : ' ';
    const around = [at(gb - 1), at(gb), at(tb - 1), at(tb)];
    if (around.canFind!(c => dictionaryScript(c)))
        return "dictionary";
    // After a solidus (URLs, "and/or"), after a hyphen before a digit, after a maqaf: classes of their own.
    foreach (b; [gb, tb])
    {
        if (at(b - 1) == '/')
            return "solidus";
        if (at(b - 1) == '-' && at(b) >= '0' && at(b) <= '9')
            return "hyphen-digit";
        if (at(b - 1) == '\u05BE')
            return "maqaf";
    }
    if ((fx.lang == "zh" || fx.lang == "ja") && around.canFind!(c => cjkTailored(c)))
        return "cjk-tailoring";
    // The longer of the two lines is within 1 px of the width: one side fits it, the other does not.
    if (i >= 1)
    {
        const longer = gb > tb ? g.median[i - 1] : tl.widths[i - 1];
        if (longer >= width - 1 && longer <= width + 1)
            return "fit-boundary";
    }
    return "other";
}

/// Rounds `x` to 1/10000 px for the records.
double r4(double x) => floor(x * 10_000 + 0.5) / 10_000;
