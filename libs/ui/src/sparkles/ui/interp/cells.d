/**
The retained cell-grid interpreter for $(MREF sparkles,ui): $(LREF CellGrid) is a
$(REF isCanvas, sparkles,ui,canvas)-conforming canvas that paints a
$(REF DrawOp, sparkles,ui,canvas) stream into a 2-D buffer of character cells
(glyph + fg/bg + underline), then serializes to ANSI ($(LREF CellGrid.writeAnsi))
or emits a $(B minimal update) against a previous frame ($(LREF CellGrid.diff)) —
the retained path the interactive terminal twoslash overlay repaints each frame.

Unlike the immediate ANSI renderer (`sparkles:twoslash`'s `render_ansi`, which
walks the node model straight to escapes), this composites: translucent fills
($(D highlight)) blend over whatever is already in the cell, and a floating
popup simply overwrites the cells beneath it (paint order = z-order). That
compositing is exactly what a terminal overlay needs and an escape stream can't
express. GL-free; depends only on `sparkles:base`.
*/
module sparkles.ui.interp.cells;

import std.range.primitives : put;

import sparkles.ui.canvas : isCanvas, LineStyle;
import sparkles.base.term_style : TextAttr, UnderlineStyle;
import sparkles.ui.style : BorderStyle, BoxBorder;
import sparkles.base.text.grapheme : visibleWidth;
import sparkles.ui.geometry : Insets, Point, Rect, Size;
import sparkles.ui.tokens : BoxGlyphs, boxGlyphs, projectBorder, TargetCapabilities;
import sparkles.ui.overlay.arrow : arrowCell, arrowNotch, arrowNotchAt;
import sparkles.ui.style : Visual;

import sparkles.base.term_color :
    Color, ColorChannel, ColorDepth, RgbColor, writeSgrColor;
import sparkles.base.text.writers : writeInteger;

@safe:

/// One terminal cell: a glyph plus resolved fore/background and an optional
/// (possibly curly) underline. Compared field-for-field by $(LREF CellGrid.diff).
struct Cell
{
    dchar glyph = ' ';
    /// Owned complete grapheme bytes; null for scalar chrome.
    const(char)[] cluster;
    bool continuation;
    bool zeroPrefix;
    RgbColor fg;
    RgbColor bg;
    bool hasBg;
    bool underline;
    bool curly;              /// undercurl (SGR 4:3) — the error squiggle
    RgbColor underColor;
    /// Struck through (SGR 9). Here for the same reason `underline` is: a
    /// feature needs it and a cell has nowhere else to put it — `DVN6`'s
    /// deleted blocks, which must not read as text that is still there. The
    /// rest of `styleBits` (bold, italic) still has no cell analog.
    bool strikethrough;
    /// The OSC 8 hyperlink this cell belongs to — an index into the URI table
    /// $(LREF CellGrid.writeAnsi) is given, `0` for none. Not a style: two
    /// cells can share every colour and attribute while pointing at different
    /// URLs, and `diff` must repaint a cell whose link changed.
    ushort linkId;
}

/// How $(LREF CellGrid.writeAnsi) emits backgrounds — the terminal
/// `--background` modes: `spans` only where content set one, `full` fills
/// every cell (page background included), `none` never.
enum BgEmit : ubyte
{
    spans, /// only cells whose content set a background (the default)
    full,  /// every cell, the page background filling the rest
    none,  /// foreground only
}

// Emit the OSC 8 transition from `cur` to `want`, and update `cur`. `links` is
// indexed from 1; an id with no entry closes rather than opening a dangling
// hyperlink. Callers close before anything that repositions the cursor — a
// terminal binds the open link to every cell it subsequently writes.
private void writeLink(Writer)(ref Writer w, ushort want, ref ushort cur,
    scope const(char)[][] links)
{
    if (want == cur)
        return;
    const valid = want != 0 && want <= links.length;
    put(w, "\x1b]8;;");
    if (valid)
        put(w, links[want - 1]);
    put(w, "\x1b\\");
    cur = valid ? want : 0;
}

/// Alpha-composites `over` onto `base` (`a` = 0 keeps `base`, 255 = `over`).
RgbColor blend(in RgbColor base, in RgbColor over, ubyte a) pure nothrow @nogc
{
    ubyte mix(ubyte b, ubyte o) => cast(ubyte)((b * (255 - a) + o * a) / 255);
    return RgbColor(mix(base.r, over.r), mix(base.g, over.g), mix(base.b, over.b));
}

/**
The box-drawing run a border style asks for, along each axis.

Box-drawing carries dash runs in both axes — double dash for `dashed`, the
finer quadruple dash for `dotted` — so all three styles are distinguishable in
a terminal. They were not, before: every style drew `─`/`│`, which made a
catalog of the three one picture repeated, and made a dotted hover underline
look like a solid one.
*/
dchar dashedHorizontal(BorderStyle s) pure nothrow @nogc
    => lightGlyphs(s, rounded: false).horizontal;

/// ditto
dchar dashedVertical(BorderStyle s) pure nothrow @nogc
    => lightGlyphs(s, rounded: false).vertical;

/**
The four corner glyphs (top-left, top-right, bottom-left, bottom-right) of a
full box in `s`. Corners stay solid for the dashed styles — box-drawing has no
dashed corner, and a gap where two runs meet reads as a broken box — and the
double set has no rounded corners, so `rounded` is honoured only by the light
set (design-system `GLY2`: a published loss, not a silent one).
*/
dchar[4] boxCorners(BorderStyle s, bool rounded) pure nothrow @nogc
{
    const g = lightGlyphs(s, rounded);
    return [g.topLeft, g.topRight, g.bottomLeft, g.bottomRight];
}

// A one-px box in `s` on a Unicode cell target — `GLY2`'s one table, so this
// grid and the terminal's cannot stroke the same border two ways. `none`
// strokes as `solid`: a caller asking for a style's run wants a line.
private BoxGlyphs lightGlyphs(BorderStyle s, bool rounded) pure nothrow @nogc
{
    BoxBorder b;
    b.width = Insets(1, 1, 1, 1);
    b.style = s == BorderStyle.none ? BorderStyle.solid : s;
    TargetCapabilities cell;
    cell.unicode = true;
    return boxGlyphs(projectBorder(b, rounded ? 1 : 0, cell));
}

/**
The block glyph a single-side vertical accent of `px` device pixels renders as.

The eighth-blocks give three weights, so the px width a pixel target strokes
maps onto the nearest one instead of the accent disappearing. `left` picks the
left-aligned blocks and its absence the right-aligned ones — an accent has to
sit against the edge it names, or it reads as content.
*/
dchar accentGlyph(int px, bool left) pure nothrow @nogc
{
    if (left)
        return px <= 1 ? '▏' : px <= 2 ? '▎' : '▌'; // ▏ ▎ ▌
    return px <= 2 ? '▕' : '▐';                          // ▕ ▐
}

/**
The ASCII stroke a chrome glyph folds to on a target without `unicode`
(design-system `GLY2`'s `ascii` charset): a run along x → `-`, a run along y
and the bar blocks → `|`, every corner, junction and notch → `+`, a filled
block → `#` — except the finely dotted runs, which keep their texture as `.`
and `:` so a dotted border stays distinguishable from a solid one. ASCII passes through, and so does anything outside the two chrome
blocks — the glyphs inside text runs are the glyph channel's, not this table's.
*/
dchar asciiStroke(dchar g) pure nothrow @nogc
{
    switch (g)
    {
        case '┄', '┅', '┈', '┉':
            return '.';
        case '┆', '┇', '┊', '┋':
            return ':';
        case '─', '━', '╌', '╍', '═', '╴', '╶', '╸', '╺':
            return '-';
        case '│', '┃', '╎', '╏', '║', '╵', '╷', '╹', '╻':
        case '▏', '▎', '▍', '▌', '▕', '▐':
            return '|';
        default:
            if (g >= 0x2500 && g <= 0x257F)
                return '+'; // corners, junctions, the arrow notch
            if (g >= 0x2580 && g <= 0x259F)
                return '#'; // full, half and shade blocks
            return g;
    }
}

/**
A retained grid of $(LREF Cell)s (`width × height`, row-major) that paints the
`sparkles:ui` primitives. Construct with the page fore/background (the cleared
cell's colors and the blend base for translucent fills), paint a display list
into it via $(REF paint, sparkles,ui,interp,immediate), then serialize.
*/
struct CellGrid
{
    int width;
    int height;
    RgbColor pageFg;
    RgbColor pageBg;
    Cell[] cells; /// row-major, `width * height`

    /// Allocates a `w × h` grid cleared to the page colors.
    this(int w, int h, in RgbColor pageFg, in RgbColor pageBg)
    {
        this.width = w;
        this.height = h;
        this.pageFg = pageFg;
        this.pageBg = pageBg;
        cells = new Cell[](w * h);
        clear();
    }

    /// Resets every cell to a blank in the page colors.
    void clear()
    {
        foreach (ref c; cells)
            c = Cell(glyph: ' ', fg: pageFg, bg: pageBg);
    }

    /// The active clip stack (empty = unclipped). Each entry is already the
    /// intersection with the one beneath it (`pushClip` makes it so), so only
    /// the top matters for the write guard.
    private Rect[] clips;

    private bool inBounds(int x, int y) const scope pure nothrow @nogc
        => x >= 0 && x < width && y >= 0 && y < height
            && (clips.length == 0 || clips[$ - 1].contains(Point(x, y)));

    private ref Cell at(int x, int y) pure nothrow @nogc
        => cells[y * width + x];

    /// The optional clipping pair: cell writes outside the pushed rect are
    /// dropped, so a scrolled viewport cannot bleed into the chrome around it.
    /// A rect pushed inside another clips to both: a nested clip never widens
    /// the one it sits in, whoever pushes it.
    void pushClip(in Rect r)
    {
        clips ~= clips.length ? clips[$ - 1].intersection(r) : r;
    }

    /// ditto
    void popClip()
    {
        if (clips.length)
            clips = clips[0 .. $ - 1];
    }

    // --- isCanvas primitives ---

    // An opaque scrim's erasure: no glyph, no line, no link; colours kept.
    private static void eraseGlyph(ref Cell c) @safe pure nothrow @nogc
    {
        c.glyph = ' ';
        c.cluster = null;
        c.continuation = c.zeroPrefix = false;
        c.underline = c.curly = c.strikethrough = false;
        c.linkId = 0;
    }

    /**
    Composites `v.bg` (respecting its alpha) over the cells of `r`, then draws
    the box chrome the cell grid can express:

    $(LIST
        $(LI a $(B full border) becomes box-drawing glyphs on the perimeter,
            carrying the style — solid, double-dash or quadruple-dash — on the
            sides, with solid corners, and rounded corners when a radius is set;)
        $(LI the $(B open-top shapes) a glyph-composed top border row relies on
            (the markdown fence chrome): both sides as `│` columns, optionally
            closed by a rounded `╰──╯` bottom;)
        $(LI a $(B solid bottom-only) border on a one-row box becomes a `─`
            rule (a thematic break), and any other bottom-only border a cell
            underline on the last row;)
        $(LI a $(B left-only) border becomes the quote / callout bar down its
            column — `│`, heavy `┃` at 2+ wide — the vocabulary the markdown
            goldens pin;)
        $(LI a $(B right-only) accent becomes an eighth-block in that column,
            weighted by the px width the pixel target would stroke.)
    )

    What genuinely has no cell analog: the drop shadow, the radius $(I value)
    (only its presence survives, as rounded corners), and a top-only border —
    a cell has an underline attribute and no overline.
    */
    void fillRect(in Rect r, in Visual v)
    {
        if (v.hasBg && !v.insideGlyphFrame) // the glyphs are its frame here
            foreach (y; r.y .. r.y + r.height)
                foreach (x; r.x .. r.x + r.width)
                    if (inBounds(x, y))
                    {
                        auto c = &at(x, y);
                        c.bg = blend(c.hasBg ? c.bg : pageBg, v.bg, v.bgAlpha);
                        c.hasBg = true;
                        // A scrim dims the glyph too, as on the other targets
                        // (`MDL9`); a tint leaves it. (An underline here is
                        // drawn in the glyph's colour, so it dims with it.)
                        if (v.scrim && v.bgAlpha == 0xFF)
                        {
                            // Opaque, it erases the glyph: no text is left
                            // for a writer to emit beneath it.
                            // A wide glyph half under it goes whole: its
                            // other half is blanked, colours kept.
                            if (c.continuation && inBounds(x - 1, y))
                                eraseGlyph(at(x - 1, y));
                            if (inBounds(x + 1, y) && at(x + 1, y).continuation)
                                eraseGlyph(at(x + 1, y));
                            eraseGlyph(*c);
                            c.fg = v.bg;
                        }
                        else if (v.scrim)
                            c.fg = blend(c.fg, v.bg, v.bgAlpha);
                    }

        if (v.border.any && !v.insideGlyphFrame && !v.pixelsOnly) // a pixel target's frame
        {
            const bw = v.border.width;
            const bottomOnly = bw.bottom > 0 && bw.top == 0 && bw.left == 0
                && bw.right == 0;
            const leftOnly = bw.left > 0 && bw.top == 0 && bw.bottom == 0
                && bw.right == 0;
            const rightOnly = bw.right > 0 && bw.top == 0 && bw.bottom == 0
                && bw.left == 0;
            const fullBox = bw.top > 0 && bw.bottom > 0 && bw.left > 0
                && bw.right > 0;
            // The open-top shapes a glyph-composed top border row relies on
            // (the markdown fence chrome): both sides, optionally closed by
            // a rounded bottom.
            const sidesOnly = bw.left > 0 && bw.right > 0 && bw.top == 0
                && bw.bottom == 0;
            const openTop = bw.left > 0 && bw.right > 0 && bw.bottom > 0
                && bw.top == 0;
            if (sidesOnly || openTop)
            {
                const x1 = r.x + r.width - 1;
                const yEnd = r.y + r.height - (openTop ? 1 : 0);
                void setc(int x, int y, dchar g)
                {
                    if (!inBounds(x, y))
                        return;
                    auto c = &at(x, y);
                    if (!eraseCluster(x, y)) return;
                    c.glyph = g;
                    c.fg = v.border.color;
                }

                foreach (y; r.y .. yEnd)
                {
                    setc(r.x, y, '│');
                    setc(x1, y, '│');
                }
                if (openTop && r.height >= 1)
                {
                    const y1 = r.y + r.height - 1;
                    foreach (x; r.x + 1 .. x1)
                        setc(x, y1, '─');
                    setc(r.x, y1, '╰');
                    setc(x1, y1, '╯');
                }
            }
            else if (leftOnly)
            {
                // The quote / callout accent bar: glyphs down the rect's
                // left column (the panel's padding keeps content clear of
                // it) — heavy `┃` for a border 2+ wide (the callout).
                foreach (y; r.y .. r.y + r.height)
                    if (inBounds(r.x, y))
                    {
                        auto c = &at(r.x, y);
                        if (!eraseCluster(r.x, y)) continue;
                        c.glyph = bw.left >= 2 ? '┃' : '│';
                        c.fg = v.border.color;
                    }
            }
            else if (bottomOnly && v.border.style == BorderStyle.solid && r.height == 1)
            {
                // A thematic break: `─` glyphs, not an invisible underline row.
                foreach (x; r.x .. r.x + r.width)
                    if (inBounds(x, r.y))
                    {
                        auto c = &at(x, r.y);
                        if (!eraseCluster(x, r.y)) continue;
                        c.glyph = '─';
                        c.fg = v.border.color;
                    }
            }
            else if (bottomOnly)
            {
                const y = r.y + r.height - 1;
                foreach (x; r.x .. r.x + r.width)
                    if (inBounds(x, y))
                    {
                        auto c = &at(x, y);
                        c.underline = true;
                        c.curly = false;
                        c.underColor = v.border.color;
                    }
            }
            else if (rightOnly)
            {
                // A single vertical accent — the counterpart of the left bar
                // above. Previously dropped as having "no cell analog", which
                // is not so: the eighth-blocks give three usable weights, so a
                // px width maps to one of them and the accent survives into
                // the terminal instead of vanishing. (The LEFT accent is the
                // quote-bar branch above — `│`/`┃`, the form the markdown
                // goldens pin.)
                const x = r.x + r.width - 1;
                const g = accentGlyph(bw.right, left: false);
                foreach (y; r.y .. r.y + r.height)
                    if (inBounds(x, y))
                    {
                        auto c = &at(x, y);
                        if (!eraseCluster(x, y)) continue;
                        c.glyph = g;
                        c.fg = v.border.color;
                    }
            }
            else if (fullBox && r.width >= 2 && r.height >= 2)
            {
                const rounded = v.borderRadius > 0;
                // Dashed and dotted borders are expressible here: box-drawing
                // carries double- and quadruple-dash runs in both axes. Drawing
                // all three styles with `─`/`│` made them indistinguishable, so
                // a catalog of the three showed one picture three times.
                const hg = dashedHorizontal(v.border.style);
                const vg = dashedVertical(v.border.style);
                const x0 = r.x, y0 = r.y;
                const x1 = r.x + r.width - 1, y1 = r.y + r.height - 1;
                void setc(int x, int y, dchar g)
                {
                    if (!inBounds(x, y))
                        return;
                    auto c = &at(x, y);
                    if (!eraseCluster(x, y)) return;
                    c.glyph = g;
                    c.fg = v.border.color;
                }

                foreach (x; x0 + 1 .. x1)
                {
                    setc(x, y0, hg);
                    setc(x, y1, hg);
                }
                foreach (y; y0 + 1 .. y1)
                {
                    setc(x0, y, vg);
                    setc(x1, y, vg);
                }
                // The corners stay solid whatever the style: box-drawing has no
                // dashed corner, and a gap where two dashed runs meet reads as
                // a broken box rather than a dashed one.
                const corners = boxCorners(v.border.style, rounded);
                setc(x0, y0, corners[0]);
                setc(x1, y0, corners[1]);
                setc(x0, y1, corners[2]);
                setc(x1, y1, corners[3]);
                if (v.arrow)
                {
                    const a = arrowCell(v.arrowEdge, v.arrowOffset, r.width, r.height);
                    if (a.visible)
                    {
                        const at = arrowNotchAt(a, x0, y0, x1, y1);
                        setc(at[0], at[1], arrowNotch(a.edge));
                    }
                }
            }
        }
    }

    /// Paints whole owned graphemes with the shared terminalKitty advance.
    void textRun(in Point at, scope const(char)[] text, in Visual v)
    {
        import sparkles.base.text.grapheme : byGraphemeCluster;
        import sparkles.base.text.utf : decodeToken, UtfMode;
        int x = at.x;
        foreach (cluster; byGraphemeCluster(text))
        {
            if (cluster.isEscape) continue;
            const scalar = decodeToken(cluster.slice, UtfMode.replacement);
            // A cell painter cannot execute raw source controls as terminal
            // commands. Their owned profile advance is zero.
            if (scalar.token.scalar < 0x20 || scalar.token.scalar == 0x7f) continue;
            const advance = cast(int) cluster.width;
            bool complete = inBounds(x, at.y);
            foreach (dx; 1 .. advance)
                complete = complete && inBounds(x + dx, at.y);
            foreach (dx; 0 .. (advance > 0 ? advance : 1))
                complete = complete && replaceableCluster(x + dx, at.y);
            if (complete)
            {
                auto cell = &this.at(x, at.y);
                const prefix = cell.zeroPrefix ? cell.cluster : null;
                foreach (dx; 0 .. (advance > 0 ? advance : 1))
                    eraseCluster(x + dx, at.y);
                putGlyph(x, at.y, scalar.token.scalar, v);
                if (prefix.length || scalar.result.consumed != cluster.slice.length || advance == 0)
                    cell.cluster = prefix.length ? prefix ~ cluster.slice : cluster.slice.idup;
                cell.zeroPrefix = advance == 0;
                foreach (dx; 1 .. advance)
                {
                    putGlyph(x + dx, at.y, ' ', v);
                    this.at(x + dx, at.y).continuation = true;
                }
            }
            x += advance;
        }
    }

    /// Writes a single glyph `g` at `at` in `v.fg`.
    void glyph(in Point at, dchar g, in Visual v)
    {
        import sparkles.base.text.utf : encodeScalar, UtfStatus;
        char[4] bytes;
        const encoded = encodeScalar(g, bytes[]);
        if (encoded.status != UtfStatus.ok)
            throw new Exception("Invalid Unicode cell glyph");
        textRun(at, bytes[0 .. encoded.written], v);
    }

    private bool replaceableCluster(int x, int y) const
    {
        if (!inBounds(x, y)) return false;
        int start = x;
        while (start > 0 && cells[y * width + start].continuation) --start;
        int end = start + 1;
        while (end < width && cells[y * width + end].continuation) ++end;
        foreach (column; start .. end)
            if (!inBounds(column, y)) return false;
        return true;
    }

    /// Replacing any covered cell retires its complete previous grapheme.
    private bool eraseCluster(int x, int y)
    {
        if (!replaceableCluster(x, y)) return false;
        int start = x;
        while (start > 0 && at(start, y).continuation) --start;
        int end = start + 1;
        while (end < width && at(end, y).continuation) ++end;
        foreach (column; start .. end)
        {
            auto c = &at(column, y);
            c.glyph = ' ';
            c.cluster = null;
            c.continuation = false;
            c.zeroPrefix = false;
        }
        return true;
    }

    private void putGlyph(int x, int y, dchar g, in Visual v)
    {
        if (!inBounds(x, y))
            return;
        if (!eraseCluster(x, y)) return;
        auto c = &at(x, y);
        c.glyph = g;
        c.fg = v.fg;
        // Assigned, not or-ed: a glyph painted over a linked cell replaces its
        // hyperlink (or clears it), the same way it replaces the foreground.
        c.linkId = v.linkId;
        c.strikethrough = (v.styleBits & TextAttr.strikethrough.bits) != 0;
        // A text-decoration underline rides the run's own visual (the tab
        // strip's bottom border); one another op composited stays.
        if (v.underline != UnderlineStyle.none)
        {
            c.underline = true;
            c.curly = v.underline == UnderlineStyle.curly;
            c.underColor = v.fg;
        }
        if (v.hasBg)
        {
            c.bg = blend(c.hasBg ? c.bg : pageBg, v.bg, v.bgAlpha);
            c.hasBg = true;
        }
    }

    /// Underlines the row of cells `from` → `to` in `v.fg` (a terminal has no
    /// sub-cell rules, so a `line` becomes the covered cells' underline; a `wavy`
    /// line is undercurl — the twoslash error squiggle).
    void line(in Point from, in Point to, in Visual v, LineStyle style)
    {
        if (from.y == to.y || from.x != to.x)
        {
            const y = from.y;
            foreach (x; from.x .. to.x)
                if (inBounds(x, y))
                {
                    auto c = &at(x, y);
                    c.underline = true;
                    c.curly = style == LineStyle.wavy;
                    c.underColor = v.fg;
                }
            return;
        }
        // Vertical: the cell's left eighth-block, matching the accent border
        // of the same weight. See `GridCanvas.line` — one degradation, two
        // backends, so a board looks the same in a terminal and in `--render`.
        const x = from.x;
        const g = accentGlyph(1, left: true);
        foreach (y; from.y .. to.y)
            if (inBounds(x, y))
            {
                auto c = &at(x, y);
                if (!eraseCluster(x, y)) continue;
                c.glyph = g;
                c.fg = v.fg;
            }
    }

    /// The cell extent of a text run (height 1); the width authority is `visibleWidth`.
    Size measure(scope const(char)[] text) const
        => Size(cast(int) visibleWidth(text), 1);

    // --- serialization ---

    /**
    Writes the whole grid to `w` as ANSI at `depth`: each row is an SGR-styled
    run of glyphs terminated by a reset + newline. A full frame (no cursor
    positioning); the diff path handles incremental repaints.
    */
    /// `links` is the frame's OSC 8 URI table, indexed from 1 by a cell's
    /// `linkId` (`0` = none): a run of equal ids is wrapped in one hyperlink,
    /// closed at the end of its run and never carried across a row boundary.
    /// Omit it and no hyperlink sequence is emitted.
    void writeAnsi(Writer)(ref Writer w, ColorDepth depth = ColorDepth.trueColor,
        BgEmit bg = BgEmit.spans, scope const(char)[][] links = null) const
    {
        foreach (y; 0 .. height)
        {
            ushort curLink;
            foreach (x; 0 .. width)
            {
                ref const c = cells[y * width + x];
                if (c.continuation) continue;
                if (links.length)
                    writeLink(w, c.linkId, curLink, links);
                writeCell(w, c, depth, bg);
            }
            if (curLink != 0)
                writeLink(w, 0, curLink, links);
            put(w, "\x1b[0m");
            if (y + 1 < height)
                put(w, '\n');
        }
    }

    private void writeCell(Writer)(ref Writer w, in Cell c, ColorDepth depth,
        BgEmit bg = BgEmit.spans) const
    {
        import sparkles.base.text.utf : encodeScalar, UtfStatus;

        // A fresh SGR per cell keeps this simple and correct; the diff path is
        // where run-coalescing matters.
        put(w, "\x1b[0m\x1b[");
        writeSgrColor(w, Color.fromRgb(c.fg), depth, ColorChannel.foreground);
        const emitBg = bg == BgEmit.full || (bg == BgEmit.spans && c.hasBg);
        if (emitBg)
        {
            put(w, ';');
            writeSgrColor(w, Color.fromRgb(c.hasBg ? c.bg : pageBg), depth,
                ColorChannel.background);
        }
        if (c.underline)
            put(w, c.curly ? ";4:3" : ";4");
        if (c.strikethrough)
            put(w, ";9");
        put(w, 'm');
        if (c.cluster.length)
        {
            put(w, c.cluster);
            if (c.zeroPrefix) put(w, ' '); // the unpainted cell still occupies its column
            return;
        }
        char[4] enc;
        const encoded = encodeScalar(c.glyph, enc[]);
        if (encoded.status != UtfStatus.ok)
            throw new Exception("Invalid Unicode cell glyph");
        const n = encoded.written;
        put(w, enc[0 .. n]);
    }

    /**
    Emits the minimal ANSI to turn a terminal showing `prev` into this grid:
    for each changed cell, a cursor move (`ESC[y;xH`, 1-based) + its styled glyph.
    Unchanged cells are skipped, so a hover that only reveals a popup repaints a
    few cells, not the screen. `prev` must share this grid's dimensions.
    */
    void diff(Writer)(ref Writer w, in CellGrid prev, ColorDepth depth = ColorDepth.trueColor) const
    in (prev.width == width && prev.height == height, "diff requires matching dimensions")
    {
        foreach (y; 0 .. height)
            foreach (x; 0 .. width)
            {
                const idx = y * width + x;
                if (cells[idx].continuation || cells[idx] == prev.cells[idx])
                    continue;
                put(w, "\x1b[");
                writeInteger(w, y + 1);
                put(w, ';');
                writeInteger(w, x + 1);
                put(w, 'H');
                writeCell(w, cells[idx], depth);
            }
        put(w, "\x1b[0m");
    }
}

static assert(isCanvas!CellGrid);

// ---------------------------------------------------------------------------

@("ui.cells.paintCompositesFillAndText")
@safe unittest
{
    import sparkles.ui.style : Slot, defaultTwoslashPalette, resolveSlot;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;
    import sparkles.ui.geometry : Insets;
    import sparkles.ui.layout : layout;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.interp.immediate : paint;

    // popup(surface) over a one-line code run.
    auto b = Builder();
    const t = b.add(Widget(kind: WidgetKind.text, text: "T", slot: Slot.code));
    const popup = b.container(WidgetKind.popup, [t],
        slot: Slot.surface, padding: Insets.all(0), paintBackground: true);
    auto tree = b.finish(popup);

    const pageFg = RgbColor(0x22, 0x22, 0x22);
    const pageBg = RgbColor(0x1e, 0x1e, 0x2e);
    const pal = defaultTwoslashPalette();
    auto ops = buildDisplayList(tree, layout(tree), pal, pageFg, pageBg);

    auto grid = CellGrid(4, 2, pageFg, pageBg);
    paint(grid, ops);

    // Cell (0,0): the code glyph over the opaque surface background.
    assert(grid.at(0, 0).glyph == 'T');
    assert(grid.at(0, 0).fg == pageFg);           // code inherits page fg
    assert(grid.at(0, 0).hasBg && grid.at(0, 0).bg == RgbColor(0xf8, 0xf8, 0xf8));
    // An untouched cell keeps the page colors and a blank.
    assert(grid.at(3, 1).glyph == ' ' && !grid.at(3, 1).hasBg);
}

@("ui.cells.clipDropsWritesOutsideTheViewport")
@safe unittest
{
    import sparkles.ui.style : Visual;

    // A 2-row clip on a 4×4 grid: a run crossing the right edge and rows
    // outside the clip never reach the cells; after popClip writes land again.
    auto grid = CellGrid(4, 4, RgbColor(0xff, 0xff, 0xff), RgbColor(0, 0, 0));
    const v = Visual(fg: RgbColor(1, 2, 3));

    grid.pushClip(Rect(0, 0, 2, 2));
    grid.textRun(Point(0, 0), "abcd", v); // only "ab" lands
    grid.textRun(Point(0, 2), "yy", v);   // fully below the clip
    grid.popClip();
    grid.textRun(Point(0, 3), "zz", v);   // unclipped again

    assert(grid.at(0, 0).glyph == 'a' && grid.at(1, 0).glyph == 'b');
    assert(grid.at(2, 0).glyph == ' ' && grid.at(3, 0).glyph == ' ');
    assert(grid.at(0, 2).glyph == ' '); // clipped row untouched
    assert(grid.at(0, 3).glyph == 'z'); // popClip restored writes
}

@("ui.cells.translucentFillBlends")
@safe unittest
{
    auto grid = CellGrid(2, 1, RgbColor(0, 0, 0), RgbColor(0, 0, 0));
    // A 50% white fill over black → mid grey.
    grid.fillRect(Rect(0, 0, 1, 1), Visual(bg: RgbColor(255, 255, 255), bgAlpha: 128, hasBg: true));
    const b = grid.at(0, 0).bg;
    assert(b.r >= 126 && b.r <= 128);
}

/// A scrim dims the glyph as well as the ground (`MDL9`); a tint of the
/// same alpha leaves it as it was.
@("ui.cells.scrimDimsTheGlyphToo")
@safe unittest
{
    auto grid = CellGrid(2, 1, RgbColor(0xf0, 0xf0, 0xf0), RgbColor(0x30, 0x30, 0x30));
    grid.fillRect(Rect(0, 0, 1, 1),
        Visual(bg: RgbColor(0, 0, 0), bgAlpha: 0x99, hasBg: true, scrim: true));
    grid.fillRect(Rect(1, 0, 1, 1), Visual(bg: RgbColor(0, 0, 0), bgAlpha: 0x99, hasBg: true));
    assert(grid.at(0, 0).fg.r < 0x80, "under the scrim the glyph recedes");
    assert(grid.at(1, 0).fg.r == 0xf0, "a tint leaves it");
}

/// An opaque scrim erases what it covers: the glyph, its link and lines, and
/// both halves of a wide glyph it covers only half of (`MDL9`).
@("ui.cells.opaqueScrimErases")
@safe unittest
{
    auto grid = CellGrid(3, 1, RgbColor(0xf0, 0xf0, 0xf0), RgbColor(0x30, 0x30, 0x30));
    grid.at(0, 0).glyph = '界';
    grid.at(1, 0).continuation = true;
    grid.at(2, 0).glyph = 'x';
    grid.at(2, 0).linkId = 1;
    grid.at(2, 0).strikethrough = true;
    grid.fillRect(Rect(1, 0, 2, 1),
        Visual(bg: RgbColor(0, 0, 0), bgAlpha: 0xFF, hasBg: true, scrim: true));
    assert(grid.at(0, 0).glyph == ' ' && !grid.at(1, 0).continuation,
        "half covered, the wide glyph goes whole");
    assert(grid.at(0, 0).bg == RgbColor(0x30, 0x30, 0x30) || !grid.at(0, 0).hasBg,
        "the uncovered half keeps its ground");
    assert(grid.at(2, 0).glyph == ' ' && grid.at(2, 0).linkId == 0
        && !grid.at(2, 0).strikethrough, "no link or line is left to emit");
}

/// A run of linked cells is wrapped in one OSC 8 pair, closed before the row
/// ends; without a URI table the channel emits nothing at all.
@("ui.cells.writeAnsiWrapsLinkedRuns")
@safe unittest
{
    import std.algorithm.searching : canFind, count;
    import sparkles.base.buffer : SharedBuffer;

    auto grid = CellGrid(4, 1, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
    foreach (x; 1 .. 3)
    {
        grid.glyph(Point(x, 0), 'a' + x, Visual(fg: RgbColor(0, 0, 255),
            linkId: 1));
    }

    const(char)[][] links = ["http://x"];
    SharedBuffer!(char, 512) buf;
    grid.writeAnsi(buf, ColorDepth.trueColor, BgEmit.spans, links);
    assert(buf[].canFind("\x1b]8;;http://x\x1b\\"), buf[]);
    assert(buf[].count("\x1b]8;;") == 2, "one open + one close for the run");

    SharedBuffer!(char, 512) plain;
    grid.writeAnsi(plain);
    assert(!plain[].canFind("\x1b]8;;"), "inert without a table");
}

@("ui.cells.wavyLineIsUndercurl")
@safe unittest
{
    auto grid = CellGrid(5, 1, RgbColor(0, 0, 0), RgbColor(0, 0, 0));
    grid.line(Point(1, 0), Point(4, 0), Visual(fg: RgbColor(0xd4, 0x56, 0x56)), LineStyle.wavy);
    assert(!grid.at(0, 0).underline);
    foreach (x; 1 .. 4)
        assert(grid.at(x, 0).underline && grid.at(x, 0).curly
            && grid.at(x, 0).underColor == RgbColor(0xd4, 0x56, 0x56));
}

@("ui.cells.diffOnlyEmitsChangedCells")
@safe unittest
{
    import std.algorithm.searching : canFind;

    const fg = RgbColor(0xcc, 0xcc, 0xcc);
    const bg = RgbColor(0, 0, 0);
    auto a = CellGrid(3, 1, fg, bg);
    auto b = CellGrid(3, 1, fg, bg);

    // b differs from a in one cell only.
    b.textRun(Point(1, 0), "X", Visual(fg: RgbColor(255, 0, 0)));

    import sparkles.base.buffer : SharedBuffer;

    SharedBuffer!(char, 256) w;
    b.diff(w, a);
    const s = w[];
    // Cursor moved to row 1, col 2 (1-based) for the single changed cell.
    assert(s.canFind("\x1b[1;2H"));
    assert(s.canFind("X"));
    // The unchanged cols 1 and 3 are not addressed.
    assert(!s.canFind("\x1b[1;1H") && !s.canFind("\x1b[1;3H"));
}

@("ui.cells.borderStylesAreDistinguishable")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.style : BorderStyle, BoxBorder, Visual;
    import sparkles.ui.geometry : Insets;

    // Three styles, three pictures. They all drew `─`/`│` before, so a catalog
    // of them was one box repeated and a dotted hover underline was a solid
    // one — a degradation the cell grid never actually needed to make.
    dchar topEdgeOf(BorderStyle style)
    {
        auto g = CellGrid(4, 3, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
        g.fillRect(Rect(0, 0, 4, 3), Visual(
            border: BoxBorder(width: Insets.all(1), style: style,
                color: RgbColor(255, 255, 255))));
        return g.at(1, 0).glyph;
    }

    assert(topEdgeOf(BorderStyle.solid) == '─');
    assert(topEdgeOf(BorderStyle.dashed) == '╌');
    assert(topEdgeOf(BorderStyle.dotted) == '┈');

    // …and the two dashed styles differ from each other, not merely from solid.
    assert(topEdgeOf(BorderStyle.dashed) != topEdgeOf(BorderStyle.dotted));

    // Corners stay solid whatever the style: there is no dashed corner glyph,
    // and a gap where two runs meet reads as a broken box, not a dashed one.
    auto g = CellGrid(4, 3, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
    g.fillRect(Rect(0, 0, 4, 3), Visual(
        border: BoxBorder(width: Insets.all(1), style: BorderStyle.dotted,
            color: RgbColor(255, 255, 255))));
    assert(g.at(0, 0).glyph == '┌' && g.at(3, 2).glyph == '┘');
    assert(g.at(0, 1).glyph == '┊', "the sides carry the style");

    // A double border is the one style with corners of its own — and no
    // rounded form, so a radius is dropped rather than mixing charsets.
    auto d = CellGrid(4, 3, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
    d.fillRect(Rect(0, 0, 4, 3), Visual(
        border: BoxBorder(width: Insets.all(1), style: BorderStyle.double_,
            color: RgbColor(255, 255, 255)),
        borderRadius: 4));
    assert(d.at(0, 0).glyph == '╔' && d.at(3, 2).glyph == '╝');
    assert(d.at(1, 0).glyph == '═' && d.at(0, 1).glyph == '║');
}

@("ui.cells.aPixelTargetsFrameIsNotDrawnInCells")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.style : BorderStyle, BoxBorder, Visual;
    import sparkles.ui.geometry : Insets;

    // A glyph frame's ring and a label's outline are a pixel target's: in
    // cells the frame is its glyphs, and the outline's row is the label's own.
    const border = BoxBorder(width: Insets.all(1), style: BorderStyle.solid,
        color: RgbColor(255, 255, 255));
    auto g = CellGrid(4, 3, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
    g.fillRect(Rect(0, 0, 4, 3), Visual(border: border, insideGlyphFrame: true,
        bg: RgbColor(9, 9, 9), hasBg: true));
    assert(g.at(0, 0).glyph == ' ' && g.at(1, 0).glyph == ' ' && !g.at(1, 1).hasBg,
        "no border glyphs, no fill");
    g.fillRect(Rect(0, 1, 4, 1), Visual(border: border, pixelsOnly: true,
        bg: RgbColor(9, 9, 9), hasBg: true));
    assert(g.at(0, 1).glyph == ' ' && g.at(1, 1).hasBg && g.at(1, 1).bg == RgbColor(9, 9, 9),
        "the outline's fill, as whole cells, and no border");
    g.fillRect(Rect(0, 2, 4, 1), Visual(cellsOnly: true, bg: RgbColor(7, 7, 7), hasBg: true));
    assert(g.at(1, 2).bg == RgbColor(7, 7, 7), "a cell target's own: drawn");
}

@("ui.cells.aSingleSideAccentSurvivesIntoTheTerminal")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.style : BorderStyle, BoxBorder, Visual;
    import sparkles.ui.geometry : Insets;

    // The left accent bar an error line wears. It used to drop entirely — the
    // window drew it and the terminal showed nothing, which is a divergence a
    // reader can only interpret as a bug. A left accent renders in the
    // quote-bar vocabulary the markdown goldens pin: `│`, heavy `┃` at 2+.
    const red = RgbColor(0xd4, 0x56, 0x56);
    auto g = CellGrid(6, 2, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
    g.fillRect(Rect(0, 0, 6, 2), Visual(
        border: BoxBorder(width: Insets(0, 0, 0, 3), style: BorderStyle.solid,
            color: red)));

    foreach (y; 0 .. 2)
    {
        assert(g.at(0, y).glyph == '┃', "a wide left accent is the heavy bar");
        assert(g.at(0, y).fg == red);
    }
    // It stays in its own column: an accent that bled into the content would
    // be worse than one that dropped.
    assert(g.at(1, 0).glyph == ' ');

    // A one-px left accent is the light bar.
    auto thin = CellGrid(6, 1, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
    thin.fillRect(Rect(0, 0, 6, 1), Visual(
        border: BoxBorder(width: Insets(0, 0, 0, 1), style: BorderStyle.solid,
            color: red)));
    assert(thin.at(0, 0).glyph == '│');

    // A right accent hugs the right edge as a weighted eighth-block.
    auto right = CellGrid(6, 1, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
    right.fillRect(Rect(0, 0, 6, 1), Visual(
        border: BoxBorder(width: Insets(0, 3, 0, 0), style: BorderStyle.solid,
            color: red)));
    assert(right.at(5, 0).glyph == '▐' && right.at(0, 0).glyph == ' ');
}

@("ui.cells.accentGlyphWeightsAreOrdered")
@safe pure nothrow @nogc unittest
{
    // Wider is heavier, monotonically — a 3 px accent must not render lighter
    // than a 1 px one, which is the kind of thing a lookup table gets wrong.
    assert(accentGlyph(1, true) == '▏');
    assert(accentGlyph(2, true) == '▎');
    assert(accentGlyph(3, true) == '▌');
    assert(accentGlyph(99, true) == '▌', "the heaviest weight saturates");

    assert(accentGlyph(1, false) == '▕');
    assert(accentGlyph(9, false) == '▐');

    // A left accent is never a right-aligned block, whatever its width: the
    // bar has to sit against the edge it names.
    foreach (px; 0 .. 8)
        assert(accentGlyph(px, true) != accentGlyph(px, false));
}

@("ui.cells.asciiStrokeCoversEveryChromeGlyph")
@safe pure nothrow @nogc unittest
{
    import sparkles.ui.style : BorderStyle;

    // Every glyph the chrome tables hand out folds to ASCII — the property a
    // `baseline` frame rests on. Driven from the tables themselves, so a new
    // style or weight cannot slip a non-ASCII stroke past the fold.
    static foreach (s; [BorderStyle.none, BorderStyle.solid, BorderStyle.dashed,
            BorderStyle.dotted, BorderStyle.double_])
    {
        // Dotted keeps a texture of its own; the rest are plain strokes.
        assert(asciiStroke(dashedHorizontal(s)) == (s == BorderStyle.dotted ? '.' : '-'));
        assert(asciiStroke(dashedVertical(s)) == (s == BorderStyle.dotted ? ':' : '|'));
        foreach (rounded; [false, true])
            foreach (c; boxCorners(s, rounded))
                assert(asciiStroke(c) == '+');
    }
    foreach (px; 0 .. 8)
        foreach (left; [false, true])
            assert(asciiStroke(accentGlyph(px, left)) == '|');
    assert(asciiStroke('┴') == '+', "the popup's arrow notch");
    assert(asciiStroke('█') == '#' && asciiStroke('━') == '-');
    // Text is not chrome: ASCII and non-chrome glyphs pass through.
    assert(asciiStroke('a') == 'a' && asciiStroke('✓') == '✓');
}

@("ui.cells.completeClusterReplacementRespectsClip")
unittest
{
    import std.array : appender;
    import std.algorithm.searching : canFind;
    import sparkles.base.text.grapheme : visibleWidth;
    auto grid = CellGrid(3, 1, RgbColor(255, 255, 255), RgbColor(0, 0, 0));
    grid.textRun(Point(0, 0), "界z", Visual.init);
    grid.pushClip(Rect(1, 0, 2, 1));
    grid.textRun(Point(1, 0), "x", Visual.init);
    grid.popClip();
    auto ansi = appender!string();
    grid.writeAnsi(ansi);
    assert(ansi.data.canFind("界") && !ansi.data.canFind("x"));
    grid.textRun(Point(1, 0), "x", Visual.init);
    ansi = appender!string();
    grid.writeAnsi(ansi);
    assert(!ansi.data.canFind("界") && ansi.data.canFind("x"));
    assert(visibleWidth(ansi.data) == 3);
}

/// A clip pushed inside another writes only where both allow, and popping
/// it restores the outer one.
@("ui.cells.nestedClipsIntersect")
@safe unittest
{
    auto grid = CellGrid(20, 2, RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0, 0, 0));
    grid.pushClip(Rect(0, 0, 10, 2));
    grid.pushClip(Rect(5, 0, 10, 2));
    grid.textRun(Point(0, 0), "01234567890123456789", Visual.init);
    assert(grid.at(4, 0).glyph == ' ' && grid.at(5, 0).glyph == '5');
    assert(grid.at(9, 0).glyph == '9' && grid.at(10, 0).glyph == ' ');
    grid.popClip();
    grid.textRun(Point(0, 1), "01234567890123456789", Visual.init);
    assert(grid.at(0, 1).glyph == '0' && grid.at(9, 1).glyph == '9');
    assert(grid.at(10, 1).glyph == ' ');
}

@("ui.cells.zeroWidthPrefixSurvivesSeparateRuns")
unittest
{
    import std.array : appender;
    import std.algorithm.searching : canFind;
    import sparkles.base.text.grapheme : visibleWidth;
    auto grid = CellGrid(1, 1, RgbColor(255, 255, 255), RgbColor(0, 0, 0));
    grid.textRun(Point(0, 0), "\u0301", Visual.init);
    grid.textRun(Point(0, 0), "x", Visual.init);
    auto ansi = appender!string();
    grid.writeAnsi(ansi);
    assert(ansi.data.canFind("\u0301x") && visibleWidth(ansi.data) == 1);
}
