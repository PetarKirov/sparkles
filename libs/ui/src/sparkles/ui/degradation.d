/**
The degradation report (`CAP6`): what a frame asked for that its target could
not honour, and the published substitution it got instead.

A capability the target lacks is never silently dropped. Each way of making do
is a member of $(LREF Substitution), and each member names — as data, checked
at compile time — the $(REF TargetCapabilities, sparkles,ui,tokens) field whose
absence triggers it (`CAP2`). $(LREF degradationsOf) walks a built display list
against a declaration and counts the substitutions, so the same frame can be
asked "what did this cost at `baseline`?" and "at `full`?" without painting it
twice.

The report describes the $(I contract), not one painter: a cell backend that
receives `unicode = false` must draw ASCII chrome, and the report says it will.
Each row carries a test against `sparkles:ui-tui`'s grid painter that the
painter does what the row claims.
*/
module sparkles.ui.degradation;

import std.traits : EnumMembers, getUDAs;

import sparkles.base.term_color : ColorDepth, RgbColor;
import sparkles.base.term_style : UnderlineStyle;
import sparkles.ui.canvas : DrawOp, FillRect, Glyph, Ink, Line, LineStyle, match,
    FillSpan, GlyphRun, ImageDraw, PopClip, PopEffect, PopShift, PushClip, PushEffect, PushShift,
    Rule, RuleEdge, Scrollbar, TextRun;
import sparkles.base.term_caps : BlockTier;
import sparkles.ui.glyphs : admits, GlyphNeed, needOf;
import sparkles.ui.image_raster : ImageRung, imageRungOf;
import sparkles.ui.style : BorderStyle, FontRole;
import sparkles.ui.tokens : projectBorder, TargetCapabilities;
import sparkles.wired.policy : AnyFormat, CaseStyle, resolveCaseStyle, WireCase,
    wireNames;

/// The capability field whose absence triggers a $(LREF Substitution) — a
/// UDA, so the mapping is declared on the member and checked against
/// $(REF TargetCapabilities, sparkles,ui,tokens) at compile time.
struct needs
{
    string field; /// a member of `TargetCapabilities` (or of its `output`)
}

/**
Each published way a frame makes do (`CAP6`), in report order.

Adding a member means naming its capability; the `static assert` below rejects
a name that is not a `TargetCapabilities` field, so a substitution can never
cite a capability the declaration cannot express (`CAP2`).
*/
@WireCase(CaseStyle.kebabCase)
enum Substitution : ubyte
{
    @needs("colorDepth") colorFolded,        /// RGB folded to the 256/16-color palette
    @needs("colorDepth") colorDropped,       /// no SGR color at all
    @needs("unicode") asciiBorder,           /// box, bar and rule chrome drawn with `+-|`
    @needs("unicode") asciiScrollbar,        /// scrollbar drawn with `|` and `#`
    @needs("unicode") asciiGlyph,            /// a glyph in text folded to ASCII (`GLY1`)
    @needs("blocks") blocksFolded,           /// a block element thinned to a stroke or shade
    @needs("braille") brailleFolded,         /// a braille cell coarsened to a shade
    @needs("nerdFont") iconFolded,           /// a Nerd Font icon replaced by its mark or `?`
    @needs("radius") radiusAsGlyph,          /// a corner radius became rounded box corners
    @needs("radius") radiusDropped,          /// a corner radius became square corners
    @needs("radius") weightDropped,          /// a heavy rounded border kept its arcs, drawn light (D31)
    @needs("shadow") shadowDropped,          /// a drop shadow was not drawn
    @needs("alpha") alphaFlattened,          /// translucency pre-composited or drawn opaque
    @needs("hyperlinks") linkAsText,         /// a link run painted as plain styled text
    /// a curly, dotted or dashed underline became a straight one, or an
    /// underline lost its own colour to the text's
    @needs("extendedUnderline") plainUnderline,
    @needs("textSizing") textSizeIgnored,    /// a scaled run painted at 1em
    @needs("proportionalText") monospaceDocs, /// a docs run painted in the monospace face
    /// an interface (`FontRole.ui`) run painted in the monospace face at 1em
    @needs("proportionalText") monospaceUi,
    @needs("images") imageRastered,          /// an image drawn in cells: a block or braille raster (`GLY9`)
    @needs("images") imageAsAlt,             /// an image shown as its alt text (`IMG4`)
    /// a grapheme cluster the target would lay out wider or narrower than
    /// its cell, shown as its leading code point
    @needs("graphemeClusters") graphemeFolded,
}

/// The kebab-case names (`ascii-border`, …), from the enum's own `@WireCase`.
alias substitutionNames = wireNames!(AnyFormat, Substitution,
    resolveCaseStyle!(AnyFormat, Substitution));

/// The capability each substitution cites, from its `@needs` UDA.
static immutable string[] substitutionCapabilities = () {
    string[] r;
    static foreach (m; EnumMembers!Substitution)
        r ~= getUDAs!(m, needs)[0].field;
    return r;
}();

static foreach (i, m; EnumMembers!Substitution)
{
    static assert(m == i, "Substitution must stay a contiguous 0-based enum");
    static assert(getUDAs!(m, needs).length == 1,
        "every Substitution names exactly one capability");
    static assert(__traits(hasMember, TargetCapabilities, getUDAs!(m, needs)[0].field),
        "`" ~ getUDAs!(m, needs)[0].field ~ "` is not a TargetCapabilities field");
}

/// How many operations of one frame took each substitution.
struct DegradationReport
{
    uint[EnumMembers!Substitution.length] counts; /// indexed by `Substitution`

    /// The count for `s`.
    uint opIndex(Substitution s) const @safe pure nothrow @nogc => counts[s];

    /// `true` iff the frame rendered exactly as authored.
    bool empty() const @safe pure nothrow @nogc
    {
        foreach (c; counts)
            if (c)
                return false;
        return true;
    }

    /**
    One line per substitution taken, in declaration order:
    `ascii-border ×3 (unicode)`. An empty report writes nothing — a caller
    that wants a verdict asks $(LREF DegradationReport.empty).
    */
    void toString(W)(ref W w) const
    {
        import std.range.primitives : put;
        import sparkles.base.text.writers : writeInteger;

        foreach (i, c; counts)
        {
            if (!c)
                continue;
            put(w, substitutionNames[i]);
            put(w, " ×");
            writeInteger(w, c);
            put(w, " (");
            put(w, substitutionCapabilities[i]);
            put(w, ")\n");
        }
    }

    private void note(Substitution s) @safe pure nothrow @nogc
    {
        ++counts[s];
    }
}

/**
The substitutions `ops` takes on a target declaring `caps` (`CAP6`).

One count per operation per substitution: a bordered, translucent box on a
`baseline` terminal counts once under `ascii-border`, once under
`alpha-flattened` and once under `color-dropped`.
*/
DegradationReport degradationsOf(in DrawOp[] ops, in TargetCapabilities caps)
    @safe pure nothrow @nogc
{
    DegradationReport r;

    void color()
    {
        if (caps.colorDepth == ColorDepth.none)
            r.note(Substitution.colorDropped);
        else if (caps.colorDepth != ColorDepth.trueColor)
            r.note(Substitution.colorFolded);
    }

    void ink(in Ink k)
    {
        color();
        if (!caps.alpha && (k.fgAlpha != 0xFF || (k.hasBg && k.bgAlpha != 0xFF)
                || (k.underline != UnderlineStyle.none && k.underlineAlpha != 0xFF)))
            r.note(Substitution.alphaFlattened);
        if (!caps.hyperlinks && k.linkId != 0)
            r.note(Substitution.linkAsText);
        if (!caps.extendedUnderline && k.underline != UnderlineStyle.none
                && k.underline != UnderlineStyle.single)
            r.note(Substitution.plainUnderline);
        if (!caps.textSizing && k.fontScale != 100)
            r.note(Substitution.textSizeIgnored);
        if (!caps.proportionalText && k.fontRole == FontRole.body)
            r.note(Substitution.monospaceDocs);
        if (!caps.proportionalText && k.fontRole == FontRole.ui)
            r.note(Substitution.monospaceUi);
    }

    // The glyphs of one operation the target cannot show, each noted once
    // under the capability that stopped it (`GLY1`).
    void glyphs(Text)(scope Text text)
    {
        import sparkles.base.text.tokens : byUtfToken;
        import sparkles.base.text.utf : UtfMode;

        bool[Substitution.max + 1] seen;
        foreach (token; byUtfToken(text, UtfMode.replacement))
        {
            const g = token.scalar;
            const n = needOf(g);
            if (admits(caps, n))
                continue;
            const s = !caps.unicode ? Substitution.asciiGlyph
                : n == GlyphNeed.braille ? Substitution.brailleFolded
                : n == GlyphNeed.nerdFont ? Substitution.iconFolded
                : Substitution.blocksFolded;
            if (!seen[s])
                r.note(s);
            seen[s] = true;
        }
    }

    // A cluster a target that does not cluster would move the row with: a
    // ZWJ sequence, an emoji promoted by VS16 — not a flag or a combining
    // mark, which keep their cell either way.
    void clusters(in char[] text)
    {
        import sparkles.base.text.grapheme : byGraphemeCluster;

        if (caps.graphemeClusters)
            return;
        foreach (c; text.byGraphemeCluster)
            if (!c.isEscape && c.codepoints > 1 && c.unclustered != c.width)
            {
                r.note(Substitution.graphemeFolded);
                return;
            }
    }

    // A block-element stroke (an eighth-block accent, a solid thumb) on a
    // Unicode target with no block tier.
    const noBlocks = caps.unicode && caps.blocks == BlockTier.none;

    foreach (ref op; ops)
        op.match!(
            (in FillRect f) {
                if (f.hasBg || f.chrome !is null)
                    color();
                if (!caps.alpha && f.hasBg && f.bgAlpha != 0xFF)
                    r.note(Substitution.alphaFlattened);
                if (f.chrome is null)
                    return;
                const ch = f.chrome;
                // A cell target strokes a bottom-only border as the row's
                // underline (a one-row solid one is a `─` rule instead), so
                // it takes no glyph — but a dotted or dashed one needs the
                // styled underline.
                const bw = ch.border.width;
                const underline = bw.bottom > 0 && bw.top == 0 && bw.left == 0
                    && bw.right == 0
                    && !(ch.border.style == BorderStyle.solid && f.rect.height == 1);
                if (ch.border.any && !caps.unicode && !underline)
                    r.note(Substitution.asciiBorder);
                // A right-only accent is an eighth-block column.
                if (ch.border.any && noBlocks && bw.right > 0 && bw.top == 0
                        && bw.bottom == 0 && bw.left == 0)
                    r.note(Substitution.blocksFolded);
                // Its colour is the border's own, and its style may be dotted
                // or dashed: either needs the styled underline.
                if (underline && !caps.extendedUnderline)
                    r.note(Substitution.plainUnderline);
                if (ch.borderRadius > 0 && !caps.radius)
                {
                    const p = projectBorder(ch.border, ch.borderRadius, caps);
                    r.note(p.rounded ? Substitution.radiusAsGlyph : Substitution.radiusDropped);
                    const bw2 = ch.border.width;
                    if (p.rounded && (bw2.top >= 2 || bw2.right >= 2 || bw2.bottom >= 2
                            || bw2.left >= 2))
                        r.note(Substitution.weightDropped);
                }
                if (ch.shadow.any && !caps.shadow)
                    r.note(Substitution.shadowDropped);
            },
            (in TextRun t) { ink(t.ink); glyphs(t.text); clusters(t.text); },
            (in Glyph g) { ink(g.ink); dchar[1] one = [g.glyph]; glyphs(one[]); },
            (in Line l) {
                ink(l.ink);
                // A horizontal line is an underline in the line's own colour,
                // wavy or straight.
                if (!caps.extendedUnderline && !(l.from.x == l.to.x && l.from.y != l.to.y))
                    r.note(Substitution.plainUnderline);
                // A vertical line is drawn as an eighth-block bar on a cell
                // target.
                if (l.from.x == l.to.x && l.from.y != l.to.y)
                {
                    if (!caps.unicode)
                        r.note(Substitution.asciiBorder);
                    else if (noBlocks)
                        r.note(Substitution.blocksFolded);
                }
            },
            (in Rule ru) {
                ink(ru.ink);
                if (!caps.unicode)
                    r.note(Substitution.asciiBorder);
                // `GLY2a`: an edge hairline is a thin boundary glyph only
                // with the half blocks; without them it is the cell line.
                else if (noBlocks && ru.edge != RuleEdge.centerX
                        && ru.edge != RuleEdge.centerY)
                    r.note(Substitution.blocksFolded);
            },
            (in Scrollbar s) {
                color();
                if (!caps.unicode)
                    r.note(Substitution.asciiScrollbar);
                else if (noBlocks && (needOf(s.thumbGlyph) >= GlyphNeed.blocksHalf
                        || needOf(s.trackGlyph) >= GlyphNeed.blocksHalf))
                    r.note(Substitution.blocksFolded);
                if (!caps.alpha && (s.fgAlpha != 0xFF || (s.trackLit && s.trackAlpha != 0xFF)))
                    r.note(Substitution.alphaFlattened);
            },
            // An image takes `GLY9`'s ladder: the target's own means, else
            // a raster in the finest cells it has, else `IMG4`'s bracketed
            // alt text in the op's colours. A raster's glyphs are the rung's
            // own, so only its colours can fold further.
            (in ImageDraw i) {
                final switch (imageRungOf(caps))
                {
                    case ImageRung.native:
                        break;
                    case ImageRung.alt:
                        r.note(Substitution.imageAsAlt);
                        color();
                        glyphs(i.alt);
                        break;
                    case ImageRung.braille, ImageRung.halfBlocks,
                            ImageRung.quadrants, ImageRung.sextants, ImageRung.octants:
                        r.note(Substitution.imageRastered);
                        color();
                        break;
                }
            },
            (in PushClip _) {},
            (in PopClip _) {},
            // An effect's degradation is its own declaration (`EFX3`), not
            // a capability of the target's.
            (in PushEffect _) {},
            (in PopEffect _) {},
            (in PushShift _) {},
            (in PopShift _) {},
            // A target without proportional text is handed none: its host lays
            // the paragraph out in cells (`STX18`).
            (in GlyphRun g) { ink(g.ink); },
            // `GLY8`: eighth-blocks need the half blocks; without them a fill
            // takes whole cells, and below Unicode it is ASCII.
            (in FillSpan s) {
                color();
                if (!caps.unicode)
                    r.note(Substitution.asciiGlyph);
                else if (noBlocks)
                    r.note(Substitution.blocksFolded);
                if (!caps.alpha && s.fgAlpha != 0xFF)
                    r.note(Substitution.alphaFlattened);
            },
        );
    return r;
}

/**
What `c` looks like on a target of color depth `d` — the fold a terminal does
on the wire, for a target that paints RGB itself (a window previewing a
narrower profile). `trueColor` keeps it; `ansi256` and `ansi16` snap it to the
nearest palette entry as the xterm palette defines it; `none` has no color at
all, so a background becomes the palette's black and anything drawn on it the
default foreground.
*/
RgbColor projectColor(in RgbColor c, ColorDepth d, bool background)
    @safe pure nothrow @nogc
{
    import sparkles.base.term_color : ansi16FromRgb, ansi256FromRgb, xterm256ToRgb;

    final switch (d)
    {
        case ColorDepth.trueColor: return c;
        case ColorDepth.ansi256:   return xterm256ToRgb(ansi256FromRgb(c));
        case ColorDepth.ansi16:    return xterm256ToRgb(ansi16FromRgb(c));
        case ColorDepth.none:      return xterm256ToRgb(background ? 0 : 7);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

version (unittest)
{
    import sparkles.ui.canvas : BoxChrome;
    import sparkles.ui.geometry : Insets, Point, Rect;
    import sparkles.ui.style : BoxBorder, Shadow;
    import sparkles.ui.tokens : capabilitiesOf, Profile;
}

@("ui.degradation.names.fromTheEnum")
@safe pure nothrow @nogc
unittest
{
    assert(substitutionNames[Substitution.asciiBorder] == "ascii-border");
    assert(substitutionNames[Substitution.plainUnderline] == "plain-underline");
    assert(substitutionCapabilities[Substitution.asciiBorder] == "unicode");
    assert(substitutionCapabilities[Substitution.colorFolded] == "colorDepth");
}

@("ui.degradation.everyCapabilityCitedIsAField")
@safe pure nothrow @nogc
unittest
{
    // `CAP2`, the half a compiler can check: the static asserts above reject
    // an unknown field; this pins that the check is live by naming one that
    // is not.
    static assert(!__traits(hasMember, TargetCapabilities, "roundedCorners"));
}

@("ui.degradation.decoratedBoxAcrossProfiles")
@safe pure nothrow @nogc
unittest
{
    static immutable BoxChrome chrome = () {
        BoxChrome c;
        c.border.width = Insets(1, 1, 1, 1);
        c.border.style = BorderStyle.solid;
        c.borderRadius = 4;
        c.shadow.dy = 2;
        c.shadow.blur = 6;
        c.shadow.color = RgbColor(0, 0, 0);
        c.shadow.alpha = 0x80;
        return c;
    }();
    FillRect f;
    f.rect = Rect(0, 0, 10, 4);
    f.chrome = &chrome;
    f.hasBg = true;
    f.bgAlpha = 0xC0;
    const DrawOp[1] ops = [DrawOp(f)];

    const b = degradationsOf(ops[], capabilitiesOf(Profile.baseline));
    assert(b[Substitution.asciiBorder] == 1);
    assert(b[Substitution.radiusDropped] == 1, "ASCII has no rounded corner");
    assert(b[Substitution.radiusAsGlyph] == 0);
    assert(b[Substitution.shadowDropped] == 1);
    assert(b[Substitution.alphaFlattened] == 1);
    assert(b[Substitution.colorDropped] == 1);

    const e = degradationsOf(ops[], capabilitiesOf(Profile.enhanced));
    assert(e[Substitution.asciiBorder] == 0);
    assert(e[Substitution.radiusAsGlyph] == 1, "a unicode cell target rounds with `╭`");
    assert(e[Substitution.colorFolded] == 1 && e[Substitution.colorDropped] == 0);

    // A target that honours every axis reports nothing: `full` is a terminal,
    // so only a window-shaped declaration clears radius/shadow/alpha.
    auto window = capabilitiesOf(Profile.full);
    window.radius = window.shadow = window.alpha = true;
    assert(degradationsOf(ops[], window).empty);
}

@("ui.degradation.uiRunOnACellTarget")
@safe pure nothrow @nogc
unittest
{
    // `GLY10`: an interface run keeps its rows and columns on a terminal, in
    // the one face, and the report says so; a window draws it as asked.
    import sparkles.ui.style : TypeStep;

    TextRun t;
    t.text = "Settings";
    t.ink.fontRole = FontRole.ui;
    t.ink.typeStep = TypeStep.title;
    const DrawOp[1] ops = [DrawOp(t)];

    assert(degradationsOf(ops[], capabilitiesOf(Profile.full))[Substitution.monospaceUi] == 1);
    TargetCapabilities window;
    window.proportionalText = true;
    assert(degradationsOf(ops[], window)[Substitution.monospaceUi] == 0);
}

@("ui.degradation.inkRows")
@safe pure nothrow @nogc
unittest
{
    TextRun t;
    t.text = "x";
    t.ink.linkId = 3;
    t.ink.underline = UnderlineStyle.curly;
    t.ink.fontScale = 150;
    t.ink.fontRole = FontRole.body;
    Line squiggle;
    squiggle.from = Point(0, 1);
    squiggle.to = Point(4, 1);
    squiggle.style = LineStyle.wavy;
    const DrawOp[2] ops = [DrawOp(t), DrawOp(squiggle)];

    const b = degradationsOf(ops[], capabilitiesOf(Profile.baseline));
    assert(b[Substitution.linkAsText] == 1);
    assert(b[Substitution.plainUnderline] == 2);
    assert(b[Substitution.textSizeIgnored] == 1);
    assert(b[Substitution.monospaceDocs] == 1);
    assert(b[Substitution.asciiBorder] == 0, "a horizontal line is an underline, not a glyph");

    const f = degradationsOf(ops[], capabilitiesOf(Profile.full));
    assert(f[Substitution.linkAsText] == 0 && f[Substitution.plainUnderline] == 0);
    assert(f[Substitution.textSizeIgnored] == 0);
    assert(f[Substitution.monospaceDocs] == 1, "a terminal has one face at every profile");
}

@("ui.degradation.report.toString")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkToString;

    DegradationReport r;
    checkToString(r, "");
    r.counts[Substitution.asciiBorder] = 3;
    r.counts[Substitution.colorDropped] = 7;
    checkToString(r, "color-dropped ×7 (colorDepth)\nascii-border ×3 (unicode)\n");
    assert(!r.empty && DegradationReport.init.empty);
}

@("ui.degradation.glyphTiers")
@safe pure nothrow @nogc
unittest
{
    TextRun t;
    t.text = "✔ ▏⣿";
    const DrawOp[1] ops = [DrawOp(t)];

    // At baseline one substitution names the whole story: no Unicode at all.
    const b = degradationsOf(ops[], capabilitiesOf(Profile.baseline));
    assert(b[Substitution.asciiGlyph] == 1);
    assert(b[Substitution.blocksFolded] == 0 && b[Substitution.iconFolded] == 0);

    // At enhanced, each finer tier the target lacks is its own row; the
    // half block it has is not one.
    const e = degradationsOf(ops[], capabilitiesOf(Profile.enhanced));
    assert(e[Substitution.asciiGlyph] == 0 && e[Substitution.blocksFolded] == 0);
    assert(e[Substitution.brailleFolded] == 1 && e[Substitution.iconFolded] == 1);

    assert(degradationsOf(ops[], capabilitiesOf(Profile.full)).empty);
}

@("ui.degradation.heavyRoundedKeepsItsArcs")
@safe pure nothrow @nogc
unittest
{
    // D31: a 2px rounded panel on a cell target keeps its arcs and says
    // the weight went; a window honours both and says nothing.
    static immutable BoxChrome panel = () {
        BoxChrome c;
        c.border.width = Insets(2, 2, 2, 2);
        c.border.style = BorderStyle.solid;
        c.borderRadius = 6;
        return c;
    }();
    FillRect f;
    f.chrome = &panel;
    const DrawOp[1] ops = [DrawOp(f)];
    const e = degradationsOf(ops[], capabilitiesOf(Profile.enhanced));
    assert(e[Substitution.radiusAsGlyph] == 1 && e[Substitution.weightDropped] == 1);
    auto window = capabilitiesOf(Profile.full);
    window.radius = true;
    assert(degradationsOf(ops[], window)[Substitution.weightDropped] == 0);
}

@("ui.degradation.projectColor")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.term_color : xterm256ToRgb;

    const orange = RgbColor(0xff, 0x87, 0x00);
    assert(projectColor(orange, ColorDepth.trueColor, false) == orange);
    assert(projectColor(orange, ColorDepth.ansi256, false) == orange, "palette-exact");
    const odd = RgbColor(0x12, 0x34, 0x56);
    const p256 = projectColor(odd, ColorDepth.ansi256, false);
    assert(projectColor(p256, ColorDepth.ansi256, false) == p256, "idempotent");
    // At `none` every color is one of two: nothing is carried by color.
    assert(projectColor(orange, ColorDepth.none, true) == xterm256ToRgb(0));
    assert(projectColor(odd, ColorDepth.none, false) == xterm256ToRgb(7));
}

@("ui.degradation.imagesTakeTheLadder")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.term_caps : ImageProtocol;
    import sparkles.ui.canvas : imageOp;
    import sparkles.ui.geometry : Rect;
    import sparkles.ui.image : ImageFit, ImageHandle;
    import sparkles.ui.tokens : capabilitiesOf, meet, Profile;

    // GLY9: one image, three documented targets, three rungs.
    const DrawOp[1] ops = [imageOp(Rect(0, 0, 8, 4), ImageHandle(1, 1), ImageFit.contain, "logo")];

    const b = degradationsOf(ops[], capabilitiesOf(Profile.baseline));
    assert(b[Substitution.imageAsAlt] == 1 && b[Substitution.imageRastered] == 0);

    const e = degradationsOf(ops[], capabilitiesOf(Profile.enhanced));
    assert(e[Substitution.imageRastered] == 1 && e[Substitution.imageAsAlt] == 0);
    assert(e[Substitution.asciiGlyph] == 0, "a raster's glyphs are its tier's own");

    assert(degradationsOf(ops[], capabilitiesOf(Profile.full)).empty);

    // A window draws its own pixels; previewing `full` it still does, and
    // previewing `enhanced` it rasters like the terminal would.
    TargetCapabilities window = capabilitiesOf(Profile.full);
    window.images = ImageProtocol.pixels;
    assert(degradationsOf(ops[], meet(window, capabilitiesOf(Profile.full)))[Substitution.imageRastered] == 0);
    assert(degradationsOf(ops[], meet(window, capabilitiesOf(Profile.enhanced)))[Substitution.imageRastered] == 1);
}

@("ui.degradation.graphemesFoldWhereTheyWouldMove")
@safe pure nothrow @nogc
unittest
{
    // A heart with VS16 and a woman-technologist ZWJ sequence move the row of
    // a terminal that does not cluster; a flag and an accented letter do not.
    TextRun moves, keeps;
    moves.text = "a❤️ \U0001F469‍\U0001F4BB";
    keeps.text = "\U0001F1FA\U0001F1F8 é";
    const DrawOp[2] ops = [DrawOp(moves), DrawOp(keeps)];

    auto xterm = capabilitiesOf(Profile.enhanced);
    assert(!xterm.graphemeClusters);
    assert(degradationsOf(ops[], xterm)[Substitution.graphemeFolded] == 1,
        "once per run, and only the run that moves");
    xterm.graphemeClusters = true;
    assert(degradationsOf(ops[], xterm)[Substitution.graphemeFolded] == 0);
    assert(substitutionNames[Substitution.graphemeFolded] == "grapheme-folded");
}
