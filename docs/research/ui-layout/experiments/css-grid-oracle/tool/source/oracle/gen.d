/**
 * The fuzzer's generator: seeded random fixture trees in Taffy's setting,
 * weighted towards the hard parts of CSS Grid the research lists (§5.2.4):
 * spanning items across intrinsic and flexible tracks (§11.5), fr summing
 * below 1 (§11.7), `fit-content()`, auto-fit collapse, dense packing,
 * baseline groups, and subgrids with gaps, line names, margins, padding and
 * borders, nested. Sizes stay integer-friendly: multiples of 10 px, Ahem
 * text in whole glyphs, so most fixtures come out `exact`.
 */
module oracle.gen;

import std.algorithm : canFind, map;
import std.array : array, join;
import std.conv : to;
import std.format : format;
import std.random : Random, uniform, uniform01;

import oracle.fixture : Child, Decl, Element;

/// A seeded generator; the same seed always gives the same fixture.
struct Generator
{
    Random rng;

    this(uint seed) @safe
    {
        rng = Random(seed);
    }

    private bool chance(double p) => uniform01(rng) < p;
    private int between(int lo, int hi) => uniform!"[]"(lo, hi, rng);
    private T pick(T)(T[] xs) => xs[uniform(0, xs.length, rng)];

    private string px(int lo, int hi) => format!"%dpx"(between(lo, hi) * 10);

    /// One track sizing function, weighted towards the intrinsic and flexible ones.
    private string track(bool allowFlex = true)
    {
        switch (between(0, 15))
        {
        case 0, 1: return px(1, 10);
        case 2: return format!"%d%%"(pick([10, 20, 25, 50]));
        case 3, 4: return allowFlex ? pick(["1fr", "2fr", "1fr", "0.5fr", "0.25fr", "3fr"]) : "auto";
        case 5, 6: return "auto";
        case 7: return "min-content";
        case 8: return "max-content";
        case 9, 10: return format!"minmax(%s, %s)"(pick(["0", px(1, 5), "auto", "min-content", "max-content"]),
            pick(allowFlex ? ["1fr", "auto", "max-content", "min-content", px(2, 10), "0.5fr"]
                : ["auto", "max-content", "min-content", px(2, 10)]));
        case 11, 12: return format!"fit-content(%s)"(pick([px(1, 8), "50%"]));
        case 13: return format!"minmax(min-content, %s)"(allowFlex ? pick(["1fr", "auto"]) : "auto");
        default: return pick(["auto", "1fr", "min-content"]);
        }
    }

    /// A track list: plain, with `repeat()`, auto-fill/auto-fit, or named lines.
    private string trackList(int n, ref string[] names)
    {
        if (chance(0.12))
            return format!"repeat(%s, %s)"(pick(["auto-fill", "auto-fit"]), chance(0.6) ? px(2, 8)
                : format!"minmax(%s, 1fr)"(px(2, 8)));
        string[] parts;
        foreach (i; 0 .. n)
        {
            if (chance(0.15))
            {
                const nm = pick(["a", "b", "c", "mid", "x"]);
                names ~= nm;
                parts ~= "[" ~ nm ~ "]";
            }
            parts ~= track();
        }
        if (chance(0.1))
        {
            names ~= "end";
            parts ~= "[end]";
        }
        if (chance(0.1) && n >= 2)
            return format!"repeat(%d, %s) %s"(between(2, 3), parts[0], parts[1 .. $].join(" "));
        return parts.join(" ");
    }

    /// Ahem text: words of whole glyphs, separated by break opportunities.
    private string text()
    {
        string[] words;
        foreach (_; 0 .. between(1, 4))
            words ~= replicate("H", between(1, 6));
        return words.join("​");
    }

    private static string replicate(string s, int n)
    {
        string r;
        foreach (_; 0 .. n)
            r ~= s;
        return r;
    }

    /// A placement for one axis.
    private string placement(int tracks, string[] names)
    {
        switch (between(0, 9))
        {
        case 0, 1: return format!"span %d"(between(2, tracks < 2 ? 2 : tracks));
        case 2: return format!"%d / span %d"(between(1, tracks), between(1, 3));
        case 3: return format!"%d"(between(1, tracks + 1));
        case 4: return format!"%d / %d"(between(1, tracks), -1);
        case 5: return names.length ? pick(names) ~ (chance(0.5) ? " / span 2" : "") : "auto";
        case 6: return names.length ? "span " ~ pick(names) : "span 2";
        case 7: return format!"%d / -%d"(between(1, 2), between(1, 2));
        default: return "auto";
        }
    }

    /// One grid item, maybe a nested grid or a subgrid.
    private Element* item(int cols, int rows, string[] colNames, string[] rowNames, int depth)
    {
        auto e = new Element;
        if (chance(0.55))
            e.style ~= Decl("grid-column", placement(cols, colNames));
        if (chance(0.3))
            e.style ~= Decl("grid-row", placement(rows, rowNames));
        if (chance(0.25))
            e.style ~= Decl("width", chance(0.8) ? px(1, 12) : format!"%d%%"(pick([50, 100])));
        if (chance(0.2))
            e.style ~= Decl("height", px(1, 8));
        if (chance(0.12))
            e.style ~= Decl(pick(["min-width", "max-width", "min-height", "max-height"]), px(0, 10));
        if (chance(0.15))
            e.style ~= Decl("margin", chance(0.8) ? px(0, 2) : pick(["auto", "0 auto", "10px 5%"]));
        if (chance(0.15))
            e.style ~= Decl("padding", chance(0.85) ? px(0, 2) : "5%");
        if (chance(0.1))
            e.style ~= Decl("border", format!"%dpx solid"(pick([1, 2, 5, 10])));
        if (chance(0.18))
            e.style ~= Decl(pick(["align-self", "justify-self"]), pick(["start", "end", "center", "stretch",
                "baseline", "last baseline", "safe end", "unsafe center"]));
        if (chance(0.06))
            e.style ~= Decl("aspect-ratio", pick(["1", "2 / 1", "1 / 2"]));
        if (chance(0.05))
            e.style ~= Decl("overflow", "hidden");
        if (depth < 2 && chance(depth == 0 ? 0.18 : 0.08))
        {
            // A subgrid (or a plain nested grid) spanning several of the parent's tracks.
            const sub = chance(0.7);
            e.style ~= Decl("display", "grid");
            const span = between(2, 3);
            e.style ~= Decl("grid-column", format!"span %d"(span));
            string[] inner;
            if (sub)
            {
                string v = "subgrid";
                if (chance(0.3))
                {
                    v ~= " [s1] [s2]";
                    inner ~= ["s1", "s2"];
                }
                e.style ~= Decl("grid-template-columns", v);
                if (chance(0.3))
                    e.style ~= Decl("grid-template-rows", "subgrid");
            }
            else
                e.style ~= Decl("grid-template-columns", trackList(span, inner));
            if (chance(0.3))
                e.style ~= Decl("column-gap", px(0, 2));
            if (chance(0.3))
                e.style ~= Decl("padding", px(0, 2));
            foreach (_; 0 .. between(1, 4))
                e.children ~= Child(item(span, 1, inner, null, depth + 1), null);
            return e;
        }
        if (chance(0.7))
            e.children ~= Child(null, text());
        return e;
    }

    /// One fixture: a grid root and its items.
    Element* fixture()
    {
        auto root = new Element;
        root.attrs = [Decl("id", "test-root")];
        root.style ~= Decl("display", "grid");
        if (chance(0.6))
            root.style ~= Decl("width", chance(0.85) ? px(10, 50) : pick(["min-content", "max-content", "fit-content"]));
        if (chance(0.3))
            root.style ~= Decl("height", px(5, 30));
        const cols = between(1, 6), rows = between(0, 3);
        string[] colNames, rowNames;
        root.style ~= Decl("grid-template-columns", trackList(cols, colNames));
        if (rows)
            root.style ~= Decl("grid-template-rows", trackList(rows, rowNames));
        if (chance(0.3))
            root.style ~= Decl(pick(["gap", "column-gap", "row-gap"]), pick([px(1, 2), "5%"]));
        if (chance(0.15))
            root.style ~= Decl("grid-auto-flow", pick(["dense", "column", "row dense", "column dense"]));
        if (chance(0.2))
            root.style ~= Decl("grid-auto-columns", track());
        if (chance(0.2))
            root.style ~= Decl(pick(["align-items", "justify-items"]), pick(["start", "end", "center",
                "baseline", "last baseline", "stretch"]));
        if (chance(0.2))
            root.style ~= Decl(pick(["align-content", "justify-content"]), pick(["start", "end", "center",
                "space-between", "space-around", "space-evenly", "stretch"]));
        if (chance(0.1))
            root.style ~= Decl("padding", px(1, 2));
        if (chance(0.05))
            root.style ~= Decl("direction", "rtl");
        foreach (_; 0 .. between(1, 8))
            root.children ~= Child(item(cols, rows ? rows : 1, colNames, rowNames, 0), null);
        return root;
    }
}

@("gen.deterministic")
unittest
{
    import oracle.fixture : renderHtml;

    auto a = Generator(7).fixture(), b = Generator(7).fixture(), c = Generator(8).fixture();
    assert(renderHtml(*a) == renderHtml(*b));
    assert(renderHtml(*a) != renderHtml(*c));
}
