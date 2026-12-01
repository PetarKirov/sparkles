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

// ---------------------------------------------------------------- scope

/// The needs outside the engine's scope that the tree under `root` has (`SCHEMA.md`, `outOfScope`), sorted.
///
/// In scope, and so never labelled: Grid, flex and block layout; lines of atoms (`inline-block`,
/// `inline-grid`, `inline-flex`) and Ahem text with the strut, `line-height` and `vertical-align: baseline`,
/// in every writing mode; `<br>`; anonymous blocks around lines; a floated test root (shrink-to-fit);
/// `line-clamp` (`-webkit-line-clamp` on `display: -webkit-box`) over such lines. A lone text run in a block
/// container is the engine's text leaf, whatever its font (the `non-ahem-font` feature tag says which).
///
/// The labels: `dejavu-text`, `dejavu-metrics`, `monospace-text` (non-Ahem text in lines, below),
/// `inline-box`, `block-in-inline`, `text-indent`, `vertical-align`, `float`, `multicol`, `table`,
/// `webkit-box`, `sticky`, `pseudo-element`.
string[] outOfScope(ref const Element root, const(Element)* viewport, string base)
{
    import oracle.tier : visibleGlyphs;

    const ua = base == "ua";
    string[] modes;
    const fixtureBaseline = usesBaselineAlignment(root);
    string viewportDisplay = viewport !is null && viewport.styleOf("display").length
        ? viewport.styleOf("display") : viewport !is null ? (ua ? "block" : "flex") : "block";

    /// What a line's font is, for its metrics and advances.
    enum Font { ahem, monospace, proportional }

    struct Inherited
    {
        Font font;
        string lineHeight = "normal";
        string textIndent;
        bool zeroSize; /// `font-size: 0`: no glyph or strut has an extent, whatever the font
    }

    Font fontOf(string family, Font parent)
    {
        import std.string : toLower;

        if (family.length == 0 || family == "inherit")
            return parent;
        auto f = family.toLower;
        const first = f.indexOf(',') >= 0 ? f[0 .. f.indexOf(',')] : f;
        if (first.canFind("ahem"))
            return Font.ahem;
        if (first.canFind("monospace") || first.canFind("mono"))
            return Font.monospace;
        return Font.proportional;
    }

    bool zero(string v) => v == "0" || v == "0px" || v == "0em";
    bool sizedZero(string size, bool parent) => size.length == 0 || size == "inherit" ? parent : zero(size);
    Font eff(in Inherited i) => i.zeroSize ? Font.ahem : i.font;
    bool isAbs(ref const Element e) => e.styleOf("position") == "absolute" || e.styleOf("position") == "fixed";
    bool hasClamp(ref const Element e)
    {
        const c = e.styleOf("-webkit-line-clamp"), c2 = e.styleOf("line-clamp");
        return c.length && c != "none" || c2.length && c2 != "none";
    }

    string displayOf(ref const Element e)
    {
        string d = e.styleOf("display");
        return d.length ? d : defaultDisplay(e.tag, ua);
    }

    /// A box's display as its children see it: `-webkit-box` with a line clamp lays its children out as
    /// a block container's.
    string asParent(ref const Element e, string d) => d.canFind("-webkit-box") && hasClamp(e) ? "flow-root" : d;

    bool blockifies(string parentDisplay) => parentDisplay.canFind("flex") || parentDisplay.canFind("grid")
        || parentDisplay.canFind("-webkit-box");

    /// One block container's line content, through inline boxes and `display: contents`.
    struct Lines
    {
        char[] seq; /// a atom, t text, w a space, b <br>, B block-level box
        Font[] fonts; /// per entry: the font of a text or space entry
        bool inlineBox, blockInInline, otherVerticalAlign;
    }

    void collect(ref const Element e, Inherited inh, ref Lines l, bool insideInline)
    {
        foreach (ref c; e.children)
        {
            if (c.element is null)
            {
                if (visibleGlyphs(c.text))
                {
                    l.seq ~= 't';
                    l.fonts ~= eff(inh);
                }
                else if (c.text.any!(ch => ch == ' ' || ch == '\n' || ch == '\t' || ch == '\r' || ch == '\f'))
                {
                    l.seq ~= 'w';
                    l.fonts ~= eff(inh);
                }
                continue;
            }
            const k = c.element;
            const d = displayOf(*k);
            const fl = k.styleOf("float");
            if (d == "none" || isAbs(*k) || fl.length && fl != "none")
                continue; // out of flow: not on a line (a float is labelled by the walk)
            Inherited ki = inh;
            ki.font = fontOf(k.styleOf("font-family"), inh.font);
            ki.zeroSize = sizedZero(k.styleOf("font-size"), inh.zeroSize);
            if (d == "contents")
            {
                collect(*k, ki, l, insideInline);
                continue;
            }
            const va = k.styleOf("vertical-align");
            if (k.tag == "br")
            {
                l.seq ~= 'b';
                l.fonts ~= eff(ki);
                continue;
            }
            if (d.startsWith("inline-"))
            {
                l.seq ~= 'a';
                l.fonts ~= eff(ki);
                l.otherVerticalAlign |= alignedOffBaseline(va);
                continue;
            }
            if (d == "inline")
            {
                l.inlineBox = true;
                l.otherVerticalAlign |= alignedOffBaseline(va);
                collect(*k, ki, l, true);
                continue;
            }
            l.seq ~= 'B';
            l.fonts ~= eff(ki);
            l.blockInInline |= insideInline;
        }
    }

    void lineNeeds(ref const Element e, Inherited inh)
    {
        Lines l;
        collect(e, inh, l, false);
        const hasLine = l.seq.canFind('a') || l.seq.canFind('t') || l.seq.canFind('b') || l.inlineBox;
        if (!hasLine)
            return;
        if (inh.textIndent.length && !zero(inh.textIndent))
            modes ~= "text-indent";
        if (l.inlineBox)
            modes ~= "inline-box";
        if (l.blockInInline)
            modes ~= "block-in-inline";
        if (l.otherVerticalAlign)
            modes ~= "vertical-align";
        // A lone text run (or runs split only by blocks' absence) is the text leaf: its font is a feature.
        const complex = l.seq.canFind('a') || l.seq.canFind('b') || l.inlineBox
            || l.seq.canFind('t') && l.seq.canFind('B');
        if (!complex)
            return;
        string label(Font f) => f == Font.monospace ? "monospace-text" : "dejavu-text";
        foreach (i, ch; l.seq)
        {
            if (l.fonts[i] == Font.ahem)
                continue;
            if (ch == 't')
                modes ~= label(l.fonts[i]);
            else if (ch == 'w' && i > 0 && i + 1 < l.seq.length && "at".canFind(l.seq[i - 1])
                && "at".canFind(l.seq[i + 1]))
                modes ~= label(l.fonts[i]); // a space between two things on a line: its advance
        }
        // The strut: its ascent and descent place the baseline in the line, unless the line height is 0.
        if (eff(inh) != Font.ahem && !zero(inh.lineHeight))
            if (inh.lineHeight == "normal" || l.seq.canFind('a') || fixtureBaseline)
                modes ~= eff(inh) == Font.monospace ? "monospace-text" : "dejavu-metrics";
    }

    void walk(ref const Element e, string parentDisplay, Inherited parentInh, bool isRoot)
    {
        const d = displayOf(e);
        const pos = e.styleOf("position");
        const fl = e.styleOf("float");
        Inherited inh = parentInh;
        inh.font = fontOf(e.styleOf("font-family"), parentInh.font);
        inh.zeroSize = sizedZero(e.styleOf("font-size"), parentInh.zeroSize);
        if (e.styleOf("line-height").length && e.styleOf("line-height") != "inherit")
            inh.lineHeight = e.styleOf("line-height");
        if (e.styleOf("text-indent").length && e.styleOf("text-indent") != "inherit")
            inh.textIndent = e.styleOf("text-indent");
        if (d.startsWith("table") || d.startsWith("inline-table") || ua && tableTags.canFind(e.tag))
            modes ~= "table";
        if (fl.length && fl != "none" && !isRoot && !blockifies(parentDisplay) && pos != "absolute"
            && pos != "fixed")
            modes ~= "float";
        if (isBlockContainer(d))
        {
            const cc = e.styleOf("column-count"), cw = e.styleOf("column-width");
            if (cc.length && cc != "auto" || cw.length && cw != "auto")
                modes ~= "multicol";
        }
        if (d.canFind("-webkit-box") && !hasClamp(e))
            modes ~= "webkit-box";
        if (pos == "sticky")
            modes ~= "sticky";
        if (e.pseudo.length)
            modes ~= "pseudo-element";
        const self = asParent(e, d);
        if (isBlockContainer(self))
            lineNeeds(e, inh);
        else if (self.canFind("grid") || self.canFind("flex"))
        {
            // Text in a grid or flex container is an anonymous item holding a lone text run: only its
            // `text-indent` matters here.
            if (e.children.any!(c => c.element is null && visibleGlyphs(c.text)) && inh.textIndent.length
                && !zero(inh.textIndent))
                modes ~= "text-indent";
        }
        const childParent = d == "contents" ? parentDisplay : self;
        foreach (ref c; e.children)
            if (c.element !is null)
                walk(*c.element, childParent, inh, false);
    }

    Inherited top;
    top.font = ua ? Font.proportional : Font.ahem; // the UA's default font; Taffy's base sets Ahem
    if (viewport !is null)
    {
        top.font = fontOf(viewport.styleOf("font-family"), top.font);
        if (viewport.styleOf("line-height").length)
            top.lineHeight = viewport.styleOf("line-height");
    }
    walk(root, viewportDisplay, top, true);
    if (viewport !is null && viewport.pseudo.length)
        modes ~= "pseudo-element";
    sort(modes);
    return modes.uniq.array;
}

/// Whether any element of the tree aligns by its baseline (`align-*`, `justify-*` or `place-*`).
private bool usesBaselineAlignment(ref const Element root)
{
    foreach (e; flatten(root).elements)
        foreach (d; e.style)
            if ((d.name.startsWith("align-") || d.name.startsWith("justify-") || d.name.startsWith("place-"))
                && d.value.canFind("baseline"))
                return true;
    return false;
}

private immutable string[] tableTags = ["table", "caption", "thead", "tbody", "tfoot", "tr", "td", "th",
    "col", "colgroup"];

private immutable string[] uaBlockTags = ["div", "p", "article", "section", "header", "footer", "main", "nav",
    "aside", "figure", "figcaption", "blockquote", "form", "fieldset", "dl", "dd", "dt", "pre", "address",
    "hr", "ul", "ol", "h1", "h2", "h3", "h4", "h5", "h6", "body", "html", "details", "summary", "legend"];

private string defaultDisplay(string tag, bool ua)
{
    if (!ua && tag == "div")
        return "flex"; // Taffy's base stylesheet
    if (tag == "li")
        return "list-item";
    if (tableTags.canFind(tag))
        return tag == "table" ? "table" : "table-cell";
    return uaBlockTags.canFind(tag) ? "block" : "inline";
}

private bool isBlockContainer(string d)
    => d == "block" || d == "flow-root" || d == "inline-block" || d == "list-item" || d == "table-cell"
    || d == "flow-root list-item" || d == "block flow" || d == "block flow-root";

/// The out-of-scope modes an exclusion reason names (the harvest's "replaced, form or table element <x>").
string[] outOfScopeOfReason(string reason)
{
    string[] modes;
    foreach (t; ["img", "canvas", "svg", "video", "iframe", "object", "embed", "audio"])
        if (reason.canFind("<" ~ t ~ ">"))
            modes ~= "replaced";
    foreach (t; ["input", "button", "fieldset", "legend", "select", "textarea", "meter", "progress"])
        if (reason.canFind("<" ~ t ~ ">"))
            modes ~= "form-control";
    foreach (t; tableTags)
        if (reason.canFind("<" ~ t ~ ">"))
            modes ~= "table";
    sort(modes);
    return modes.uniq.array;
}

@("features.outOfScope")
unittest
{
    import oracle.fixture : parseHtml;

    string[] labels(string html, string base = "ua") => outOfScope(*parseHtml(html)[0], null, base);

    // Atoms and Ahem text with <br>, in a clamped -webkit-box, and a floated root: in scope.
    assert(labels(`<div id="test-root" style="display: block;"><div style="display: block;">`
        ~ `<div style="display: inline-block; width: 4em;"></div>&#8203;<div style="display: inline-block;"></div>`
        ~ `</div></div>`, null) == []);
    assert(labels(`<div id="test-root" style="float: left; display: grid; font-family: Ahem;">`
        ~ `<div>HH H<br>H</div></div>`) == []);
    assert(labels(`<div id="test-root" style="display: grid; font-family: DejaVu Sans; line-height: 0;">`
        ~ `<div style="display: -webkit-box; -webkit-line-clamp: 3; -webkit-box-orient: vertical;">`
        ~ `<span style="display: inline-block; width: 1em; height: 1em;"></span><br>`
        ~ `<span style="display: inline-block; width: 1em; height: 1em;"></span></div></div>`) == []);
    // A lone run of DejaVu text in a grid item is the text leaf.
    assert(labels(`<div id="test-root" style="display: grid;"><div>i1</div></div>`) == []);
    // DejaVu text beside a <br>; a DejaVu space between atoms; DejaVu metrics under baseline alignment.
    assert(labels(`<div id="test-root" style="display: grid; line-height: 20px;"><div>a<br>b</div></div>`)
        == ["dejavu-text"]);
    {
        import oracle.fixture : Decl, fromJson;
        import std.json : parseJSON;

        // (a harvested tree keeps the whitespace between inline-level boxes; parseHtml does not)
        auto spaced = fromJson(parseJSON(`{"attrs": [["id", "test-root"]], "style": [["display", "block"], `
            ~ `["line-height", "0"]], "children": [{"style": [["display", "inline-block"]]}, " ", `
            ~ `{"style": [["display", "inline-grid"]]}]}`));
        assert(outOfScope(*spaced, null, "ua") == ["dejavu-text"]);
        // At `font-size: 0` neither the space nor the strut has an extent.
        spaced.style ~= Decl("font-size", "0px");
        assert(outOfScope(*spaced, null, "ua") == []);
    }
    assert(labels(`<div id="test-root" style="display: grid; align-items: baseline; line-height: 16px;">`
        ~ `<div>a<br>b</div></div>`) == ["dejavu-metrics", "dejavu-text"]);
    assert(labels(`<div id="test-root" style="display: block; font-family: monospace;">a<br>b</div>`)
        == ["monospace-text"]);
    // Inline boxes, a block inside one, text-indent, a real float, multicol, sticky.
    assert(labels(`<div id="test-root" style="display: block; font-family: Ahem; column-count: 2;">HH<i>H</i>`
        ~ `<div style="float: left;"></div></div>`) == ["float", "inline-box", "multicol"]);
    assert(labels(`<div id="test-root" style="display: block; font-family: Ahem;"><i>H<div></div></i></div>`)
        == ["block-in-inline", "inline-box"]);
    assert(labels(`<div id="test-root" style="display: grid; text-indent: 10px; font-family: Ahem;">A B</div>`)
        == ["text-indent"]);
    assert(labels(`<div id="test-root" style="display: grid;"><span style="float: left; position: sticky;">H</span></div>`)
        == ["sticky"]);
    assert(outOfScopeOfReason("uses ...: replaced, form or table element <caption>, <img>") == ["replaced", "table"]);
}

/// A `vertical-align` that is not the baseline or a shift of it: a keyword other than `baseline`
/// (`middle`, `top`, `sub`, …). A length or percentage raises the baseline by that much, which the atom
/// form of Ahem text uses (`vertical-align: -0.2em` puts an atom's baseline where Ahem's is).
private bool alignedOffBaseline(string va)
{
    import std.ascii : isAlpha;

    return va.length && va != "baseline" && va != "initial" && isAlpha(va[0]) && !va.startsWith("calc(");
}
