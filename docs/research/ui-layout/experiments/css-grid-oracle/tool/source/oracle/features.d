/**
 * Feature tags: what CSS a fixture uses, so an engine under test can skip
 * (and count) what it does not support yet instead of failing on it.
 * `SCHEMA.md` lists the tags.
 */
module oracle.features;

import std.algorithm : any, canFind, endsWith, sort, startsWith, uniq;
import std.array : array;
import std.string : indexOf;

import oracle.fixture : Element, Flat, flatten;

/// The sorted feature tags of the tree under `root`.
string[] featuresOf(ref const Element root, string base = null)
{
    import std.string : toLower;

    string[] tags;
    bool ahem = base != "ua"; // Taffy's base stylesheet sets Ahem on the root
    bool text;
    const f = flatten(root);
    foreach (i, e; f.elements)
    {
        const isRoot = i == 0;
        foreach (c; e.children)
            if (c.element is null)
            {
                tags ~= "text";
                text = true;
            }
        foreach (d; e.style)
        {
            const n = d.name, v = d.value;
            void tag(string t)
            {
                tags ~= t;
            }

            if (v.canFind("%"))
                tag(n.startsWith("padding") ? "percent-padding" : n.endsWith("gap") ? "percent-gap" : "percent");
            if (v.canFind("calc("))
                tag("calc");
            if (n == "font-family")
            {
                if (v.toLower.canFind("ahem"))
                    ahem = true;
                else
                    tag("non-ahem-font");
            }
            switch (n)
            {
            case "display":
                if (v == "grid" || v == "inline-grid")
                    tag("grid");
                else if (v == "flex" || v == "inline-flex")
                    tag("flex");
                else if (v == "block" || v == "inline-block" || v == "flow-root")
                    tag("block");
                else if (v == "none")
                    tag("display-none");
                else if (v == "contents")
                    tag("display-contents");
                if (isRoot && v != "grid" && v != "inline-grid")
                    tag("non-grid-root");
                break;
            case "position":
                if (v == "absolute" || v == "fixed")
                    tag("abspos");
                else if (v == "static")
                    tag("position-static");
                break;
            case "top", "left", "right", "bottom", "inset":
                tag("insets");
                break;
            case "aspect-ratio":
                tag("aspect-ratio");
                break;
            case "overflow", "overflow-x", "overflow-y":
                if (v.canFind("scroll") || v.canFind("auto"))
                    tag("overflow-scroll");
                else if (v != "visible")
                    tag("overflow-clip");
                break;
            case "scrollbar-gutter":
                tag("scrollbar-gutter");
                break;
            case "writing-mode":
                if (v != "horizontal-tb")
                    tag("vertical-writing-mode");
                break;
            case "direction":
                if (v == "rtl")
                    tag("rtl");
                break;
            case "box-sizing":
                if (v == "content-box")
                    tag("content-box");
                break;
            case "grid-template-areas", "grid-area":
                if (n == "grid-template-areas" || v.any!(ch => ch >= 'a' && ch <= 'z'))
                    tag("areas");
                break;
            case "grid-auto-flow":
                if (v.canFind("dense"))
                    tag("dense");
                if (v.canFind("column"))
                    tag("column-flow");
                break;
            case "margin", "margin-left", "margin-right", "margin-top", "margin-bottom",
                "margin-inline", "margin-block", "margin-inline-start", "margin-inline-end",
                "margin-block-start", "margin-block-end":
                tag(v.canFind("auto") ? "auto-margin" : "margin");
                break;
            case "padding", "padding-left", "padding-right", "padding-top", "padding-bottom",
                "padding-inline", "padding-block":
                tag("padding");
                break;
            case "border", "border-width", "border-left", "border-right", "border-top", "border-bottom",
                "border-left-width", "border-right-width", "border-top-width", "border-bottom-width":
                tag("border");
                break;
            case "min-width", "min-height", "max-width", "max-height", "min-inline-size",
                "min-block-size", "max-inline-size", "max-block-size":
                tag("min-max-size");
                break;
            case "gap", "row-gap", "column-gap", "grid-gap", "grid-row-gap", "grid-column-gap":
                tag("gap");
                break;
            case "align-items", "align-self", "justify-items", "justify-self":
                tag(v.canFind("baseline") ? (v.canFind("last") ? "last-baseline" : "baseline") : "self-alignment");
                break;
            case "align-content", "justify-content", "place-content":
                tag("content-alignment");
                break;
            case "place-items", "place-self":
                tag(v.canFind("baseline") ? "baseline" : "self-alignment");
                break;
            default:
                break;
            }
            if (n.startsWith("grid-template") || n.startsWith("grid-auto-") && n != "grid-auto-flow"
                || n == "grid-template" || n == "grid")
            {
                if (v.canFind("subgrid"))
                    tag("subgrid");
                if (v.canFind("["))
                    tag("named-lines");
                if (v.canFind("auto-fill") || v.canFind("auto-fit"))
                    tag("auto-repeat");
                if (v.canFind("fr"))
                    tag("fr");
                if (v.canFind("minmax("))
                    tag("minmax");
                if (v.canFind("fit-content"))
                    tag("fit-content");
                if (v.canFind("min-content") || v.canFind("max-content") || hasWord(v, "auto"))
                    tag("intrinsic-track");
                if (v.canFind("masonry"))
                    tag("masonry");
            }
            if (n == "grid-row" || n == "grid-column" || n == "grid-area" || n.startsWith("grid-row-")
                || n.startsWith("grid-column-"))
            {
                if (v.canFind("span"))
                    tag(spanNamed(v) ? "span-name" : "span");
                if (v.canFind("-") && v.indexOf("-") + 1 < v.length && isDigitAt(v, v.indexOf("-") + 1))
                    tag("negative-line");
                if (namedLine(v))
                    tag("named-line-placement");
            }
            if (n == "width" || n == "height" || n == "inline-size" || n == "block-size")
                if (v.canFind("content") || v == "fit-content" || v.startsWith("fit-content"))
                    tag("intrinsic-size");
        }
    }
    if (text && !ahem)
        tags ~= "non-ahem-font";
    sort(tags);
    return tags.uniq.array;
}

private bool hasWord(string v, string w)
{
    import std.algorithm : splitter;
    import std.ascii : isAlphaNum;

    size_t i = 0;
    while ((i = indexOfFrom(v, w, i)) != size_t.max)
    {
        const before = i == 0 || !(isAlphaNum(v[i - 1]) || v[i - 1] == '-');
        const after = i + w.length >= v.length || !(isAlphaNum(v[i + w.length]) || v[i + w.length] == '-');
        if (before && after)
            return true;
        i += w.length;
    }
    return false;
}

private size_t indexOfFrom(string v, string w, size_t from)
{
    const k = v[from .. $].indexOf(w);
    return k < 0 ? size_t.max : from + k;
}

private bool isDigitAt(string v, size_t i) => i < v.length && v[i] >= '0' && v[i] <= '9';

/// `span name` or `span 2 name`: a span counted in named lines.
private bool spanNamed(string v)
{
    import std.algorithm : splitter;

    bool afterSpan = false;
    foreach (w; v.splitter!(c => c == ' ' || c == '/'))
    {
        if (w.length == 0)
            continue;
        if (w == "span")
            afterSpan = true;
        else if (afterSpan && w[0] >= 'a' && w[0] <= 'z')
            return true;
        else if (afterSpan && !(w[0] >= '0' && w[0] <= '9'))
            afterSpan = false;
    }
    return false;
}

/// A placement naming a line or area (anything but numbers, `span` and `auto`).
private bool namedLine(string v)
{
    import std.algorithm : splitter;

    foreach (w; v.splitter!(c => c == ' ' || c == '/'))
        if (w.length && w != "span" && w != "auto" && (w[0] >= 'a' && w[0] <= 'z' || w[0] >= 'A' && w[0] <= 'Z'))
            return true;
    return false;
}

@("features.basic")
unittest
{
    import oracle.fixture : parseHtml;

    auto r = parseHtml(`<div style="display: grid; grid-template-columns: [a] 1fr minmax(10px, auto); padding: 5%">`
        ~ `<div style="grid-column: span a / 3; margin-top: 2px">HH</div></div>`)[0];
    assert(featuresOf(*r) == ["fr", "grid", "intrinsic-track", "margin", "minmax", "named-line-placement",
        "named-lines", "padding", "percent-padding", "span-name", "text"]);
}
