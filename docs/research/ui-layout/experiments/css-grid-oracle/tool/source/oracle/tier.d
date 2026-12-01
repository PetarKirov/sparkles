/**
 * The fractional-font tolerance tier (`SCHEMA.md`, "The fractional-font
 * tier"): which fixtures enter it, decided from their inputs alone, and the
 * per-size calibration probe that decides which engines vote on them.
 *
 * A fixture enters the tier when some element's resolved `font-size` or
 * `line-height` is not a whole number of CSS px. The values are resolved
 * statically from the fixture tree (inheritance, `em`, `%`, keywords,
 * `calc()` with container query units against a container of known width),
 * never from what an engine laid out, and never because a vote failed.
 */
module oracle.tier;

import std.algorithm : canFind, endsWith, sort, startsWith, uniq;
import std.array : array;
import std.ascii : isAlpha, isDigit, isWhite;
import std.conv : to;
import std.format : format;
import std.math : abs, floor, isNaN;
import std.string : strip, toLower;

import oracle.fixture : Element, flatten;
import oracle.jsonout : formatNumber;

/// The feature tag of a tier fixture.
enum tierTag = "fractional-font";

/// How far a probed advance may be from the exact one, in px: one layout unit (Blink, WebKit).
enum probeTolerance = 1.0 / 64;

/// What the static analysis found.
struct TierInfo
{
    bool inTier;
    string[] why; /// "node 2: font-size 13.445378px", one per fractional value (the first few)
    string[] sizes; /// every resolved font size of the fixture's elements, as probe keys
    string[] glyphSizes; /// the sizes at which visible glyphs (not only U+200B) are laid out
    string[] unresolved; /// values the analysis could not resolve (the fixture then stays out of the tier)
}

/// A size as a probe key: the canonical number (`13.445378`, `10`).
string sizeKey(double v) => formatNumber(v);

private bool fractional(double v) => abs(v - floor(v + 0.5)) > 1e-6;

/// The resolved font size and line-height of every element of the tree under `root`, and the tier decision.
TierInfo tierOf(ref const Element root, const(Element)* viewport, string base)
{
    TierInfo t;
    const ua = base == "ua";
    const flat = flatten(root);
    auto size = new double[](flat.elements.length);
    auto lh = new LineHeight[](flat.elements.length);
    auto container = new double[](flat.elements.length); // the inline size cqi resolves against, for children
    string[] keys, glyphKeys;

    // The viewport (or the body) is the root's parent: 16px, `line-height: normal`, no container.
    double parentSize = 16;
    LineHeight parentLh = LineHeight(LineHeight.Kind.normal, 1);
    double parentContainer = double.nan; // NaN: no query container: cqi is 1% of the small viewport width
    if (viewport !is null)
    {
        resolveOwn(*viewport, false, ua, 16, parentSize, parentLh, double.nan, t, -1, parentSize, parentLh);
        parentContainer = containerWidth(*viewport, ua, parentSize, double.nan);
    }

    foreach (i, e; flat.elements)
    {
        const p = flat.parents[i];
        const ps = p < 0 ? parentSize : size[p];
        const plh = p < 0 ? parentLh : lh[p];
        const pc = p < 0 ? parentContainer : container[p];
        resolveOwn(*e, p < 0, ua, ps, ps, plh, pc, t, cast(int) i, size[i], lh[i]);
        const own = containerWidth(*e, ua, size[i], pc);
        container[i] = isNaN(own) && !isContainer(*e) ? pc : own;

        const lhPx = lh[i].kind == LineHeight.Kind.number || lh[i].kind == LineHeight.Kind.normal
            ? lh[i].value * size[i] : lh[i].value;
        if (!isNaN(size[i]) && fractional(size[i]))
            t.why ~= format!"node %d: font-size %spx"(i, sizeKey(size[i]));
        if (!isNaN(lhPx) && !isNaN(size[i]) && fractional(lhPx))
            t.why ~= format!"node %d: line-height %spx"(i, sizeKey(lhPx));
        if (!isNaN(size[i]))
        {
            keys ~= sizeKey(size[i]);
            foreach (c; e.children)
                if (c.element is null && visibleGlyphs(c.text))
                    glyphKeys ~= sizeKey(size[i]);
        }
    }
    t.sizes = keys.sort.uniq.array;
    t.glyphSizes = glyphKeys.sort.uniq.array;
    t.inTier = t.why.length > 0 && t.unresolved.length == 0;
    return t;
}

/// Text with something other than whitespace and U+200B (a zero-width break opportunity).
bool visibleGlyphs(string s)
{
    foreach (dchar c; s)
        if (!isWhite(c) && c != '​')
            return true;
    return false;
}

/// A resolved `line-height`: a factor of the font size (`normal` is 1 for Ahem), or px.
struct LineHeight
{
    enum Kind { normal, number, px }
    Kind kind;
    double value;
}

private immutable double[string] uaTagEm;
shared static this()
{
    uaTagEm = ["h1": 2.0, "h2": 1.5, "h3": 1.17, "h4": 1.0, "h5": 0.83, "h6": 0.67];
}

private void resolveOwn(ref const Element e, bool isRoot, bool ua, double parentSize, double emBase,
    LineHeight parentLh, double cq, ref TierInfo t, int node, out double size, out LineHeight lh)
{
    // font-size: the inline style, else Taffy's `#test-root` rule, else the UA's tag default, else inherited.
    string fs = e.styleOf("font-size");
    size = parentSize;
    if (fs.length == 0 && isRoot && !ua)
        fs = "10px";
    if (fs.length == 0)
    {
        if (auto em = e.tag in uaTagEm)
            size = parentSize * *em;
        else if (["small", "sub", "sup"].canFind(e.tag))
            size = parentSize / 1.2;
        else if (e.tag == "big")
            size = parentSize * 1.2;
    }
    else
    {
        size = fontSizeValue(fs.strip.toLower, parentSize, cq);
        if (isNaN(size))
        {
            t.unresolved ~= format!"node %d: font-size %s"(node, fs);
            size = parentSize;
        }
    }

    string l = e.styleOf("line-height");
    if (l.length == 0 && isRoot && !ua)
        l = "1";
    lh = parentLh;
    if (l.length)
    {
        const v = l.strip.toLower;
        if (v == "normal" || v == "initial")
            lh = LineHeight(LineHeight.Kind.normal, 1);
        else if (v == "inherit")
            lh = parentLh;
        else if (isNumber(v))
            lh = LineHeight(LineHeight.Kind.number, v.to!double);
        else
        {
            const px = lengthValue(v, size, size, cq);
            if (isNaN(px))
                t.unresolved ~= format!"node %d: line-height %s"(node, l);
            else
                lh = LineHeight(LineHeight.Kind.px, px);
        }
    }
}

private bool isContainer(ref const Element e)
{
    const c = e.styleOf("container-type").strip;
    return c == "inline-size" || c == "size";
}

/// The content-box inline size of `e` when it is a query container of known size, else NaN.
private double containerWidth(ref const Element e, bool ua, double fontSize, double cq)
{
    if (!isContainer(e))
        return double.nan;
    const wm = e.styleOf("writing-mode");
    if (wm.length && wm != "horizontal-tb")
        return double.nan;
    double w = lengthValue(e.styleOf("width").strip.toLower, fontSize, double.nan, cq);
    if (isNaN(w))
        return double.nan;
    const bs = e.styleOf("box-sizing");
    const borderBox = bs.length ? bs == "border-box" : !ua;
    if (borderBox)
        foreach (side; ["padding-left", "padding-right", "border-left-width", "border-right-width"])
        {
            const v = e.styleOf(side);
            if (v.length == 0)
                continue;
            const d = lengthValue(v.strip.toLower, fontSize, double.nan, cq);
            if (isNaN(d))
                return double.nan;
            w -= d;
        }
    if (e.styleOf("padding").length || e.styleOf("border").length || e.styleOf("border-width").length)
        return double.nan; // shorthands: not worth parsing here
    return w;
}

private bool isNumber(string v)
{
    if (v.length == 0)
        return false;
    foreach (c; v)
        if (!isDigit(c) && c != '.' && c != '-' && c != '+')
            return false;
    return true;
}

private double fontSizeValue(string v, double parent, double cq)
{
    switch (v)
    {
    case "xx-small": return 9;
    case "x-small": return 10;
    case "small": return 13;
    case "medium", "initial": return 16;
    case "large": return 18;
    case "x-large": return 24;
    case "xx-large": return 32;
    case "xxx-large": return 48;
    case "smaller": return parent / 1.2;
    case "larger": return parent * 1.2;
    case "inherit", "unset": return parent;
    default: return lengthValue(v, parent, parent, cq);
    }
}

/// A length or `calc()` in px. `em` is `emBase`, `%` of `percentBase` (NaN: unresolved), `cqi` of `cq`.
double lengthValue(string v, double emBase, double percentBase, double cq)
{
    auto p = Calc(v, 0, emBase, percentBase, cq);
    const r = p.sum();
    p.skipWhite();
    if (p.pos != v.length || r.isNumber && r.value != 0)
        return double.nan;
    return r.value;
}

private struct Q
{
    double value;
    bool isNumber; /// a plain number, not a length
}

/// A small `calc()` evaluator over px, em, rem, %, cqi/cqw, vw/vh/vmin/vmax and pt.
private struct Calc
{
    string s;
    size_t pos;
    double em, percent, cq;

    void skipWhite()
    {
        while (pos < s.length && isWhite(s[pos]))
            pos++;
    }

    Q sum()
    {
        auto a = product();
        while (true)
        {
            skipWhite();
            if (pos < s.length && (s[pos] == '+' || s[pos] == '-'))
            {
                const op = s[pos++];
                auto b = product();
                a.value = op == '+' ? a.value + b.value : a.value - b.value;
                a.isNumber = a.isNumber && b.isNumber;
            }
            else
                return a;
        }
    }

    Q product()
    {
        auto a = term();
        while (true)
        {
            skipWhite();
            if (pos < s.length && (s[pos] == '*' || s[pos] == '/'))
            {
                const op = s[pos++];
                auto b = term();
                if (op == '*')
                {
                    a.value *= b.value;
                    a.isNumber = a.isNumber && b.isNumber;
                }
                else
                    a.value /= b.value;
            }
            else
                return a;
        }
    }

    Q term()
    {
        skipWhite();
        if (s.length - pos >= 5 && s[pos .. pos + 5] == "calc(")
            pos += 4;
        if (pos < s.length && s[pos] == '(')
        {
            pos++;
            auto r = sum();
            skipWhite();
            if (pos < s.length && s[pos] == ')')
                pos++;
            else
                return Q(double.nan, false);
            return r;
        }
        const start = pos;
        if (pos < s.length && (s[pos] == '-' || s[pos] == '+'))
            pos++;
        while (pos < s.length && (isDigit(s[pos]) || s[pos] == '.'))
            pos++;
        if (pos == start)
            return Q(double.nan, false);
        double n;
        try
            n = s[start .. pos].to!double;
        catch (Exception)
            return Q(double.nan, false);
        const u0 = pos;
        while (pos < s.length && (isAlpha(s[pos]) || s[pos] == '%'))
            pos++;
        const cqUnit = isNaN(cq) ? 8.0 : cq / 100; // no container: the small viewport width (800 px)
        switch (s[u0 .. pos])
        {
        case "": return Q(n, true);
        case "px": return Q(n, false);
        case "em": return Q(n * em, false);
        case "rem": return Q(n * 16, false);
        case "%": return Q(n * percent / 100, false);
        case "cqi", "cqw": return Q(n * cqUnit, false);
        case "vw": return Q(n * 8, false);
        case "vh": return Q(n * 6, false);
        case "vmin": return Q(n * 6, false);
        case "vmax": return Q(n * 8, false);
        case "pt": return Q(n * 4.0 / 3, false);
        default: return Q(double.nan, false);
        }
    }
}

// ---------------------------------------------------------------- the probe

/// One engine's calibration probe at one font size: Ahem "H" and "HHHH", and one and four 1em inline-block atoms.
struct Probe
{
    double glyph1 = double.nan, glyph4 = double.nan, atom1 = double.nan, atom4 = double.nan;
}

/// Why an engine cannot vote at font size `key` (null: it can). Per kind (Ahem glyphs, when the fixture lays
/// them out at that size, and 1em atoms), the advance is a quarter of the run of four; it must be the size
/// within 1/64 px, and the single box must measure that advance within 1/64 px (no per-box snapping). An
/// engine that keeps the font size itself in its own units (Gecko's 1/60 px) passes: that is within 1/64.
string probeFailure(string key, in Probe p, bool glyphs)
{
    const s = key.to!double;
    string check(string what, double one, double four)
    {
        if (isNaN(one) || isNaN(four))
            return format!"no %s probe at %spx"(what, key);
        const adv = four / 4;
        if (abs(adv - s) > probeTolerance)
            return format!"%s advances at %spx are %s (four measure %s)"(what, key, formatNumber(adv),
                formatNumber(four));
        if (abs(one - adv) > probeTolerance)
            return format!"one %s at %spx measures %s, four %s"(what, key, formatNumber(one), formatNumber(four));
        return null;
    }

    if (auto a = check("1em atom", p.atom1, p.atom4))
        return a;
    return glyphs ? check("Ahem", p.glyph1, p.glyph4) : null;
}

@("tier.utopia")
unittest
{
    import oracle.fixture : parseHtml;

    auto r = parseHtml(`<div id="test-root" style="display: block; width: 390px; container-type: inline-size;">`
        ~ `<div style="display: block; font-size: calc(12.5px + 2.5 * (100cqi - 210px) / 476); line-height: 1.3;">`
        ~ `<div style="display: block;">x</div></div></div>`)[0];
    const t = tierOf(*r, null, null);
    assert(t.inTier && t.unresolved.length == 0, t.unresolved.to!string);
    assert(t.sizes == ["10", "13.445378"], t.sizes.to!string);
    assert(t.glyphSizes == ["13.445378"]);

    auto whole = parseHtml(`<div id="test-root" style="display: grid;"><div style="font-size: 20px">HH</div></div>`)[0];
    assert(!tierOf(*whole, null, null).inTier);
    auto half = parseHtml(`<div id="test-root" style="display: grid;"><div style="line-height: 1.25">H</div></div>`)[0];
    assert(tierOf(*half, null, null).why == ["node 1: line-height 12.5px"]);
    assert(lengthValue("calc(10px + 2 * (3em - 1px))", 10, double.nan, double.nan) == 68);
}

@("tier.probe")
unittest
{
    assert(probeFailure("12.5", Probe(12.515625, 50.015625, 12.5, 50), true) is null); // Blink: a box snapped up
    assert(probeFailure("12.6", Probe(12.6, 50.4, 12.6, 50.4), true) is null); // Gecko: the size in 1/60 px
    assert(probeFailure("12.5", Probe(13, 52, 12.5, 50), false) is null);
    assert(probeFailure("12.5", Probe(13, 52, 12.5, 50), true) !is null); // WebKit: whole-pixel advances
    assert(probeFailure("10.789916", Probe(10.765625, 43.0625, 10.796875, 43.15625), true) !is null);
}
