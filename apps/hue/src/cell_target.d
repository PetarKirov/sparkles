/**
Where hue's cell-positioned painting lands (hue plan `H1`).

The workspace, its viewer and its explorer paint in cells: display lists for
nearly everything, and a handful of direct cell writes for the rest. Those
writes used to name the terminal's `Grid`, so the component could paint
nowhere else. They now go through a cell target: the grid's own writes
(`clearTo`, `fillRect`, `putText`), a display list at an origin (`ops`), and
the operations that used to read a cell back, each named for what it
means rather than how a grid does it:

$(UL
    $(LI `tintBg`: the background of one cell, for a selection, a search
        match or the inspector's extent;)
    $(LI `tintSpan`: the same, of a stretch of a line that need not start or
        end at a cell, as prose in a proportional face does not;)
    $(LI `ruleCell`: one cell of a vertical rule that stays readable over
        text, a `│` where the cell is blank and the rule's colour on the glyph
        where it is not;)
    $(LI `blit`: another pane's cells copied in, for the picker's preview.)
)

$(LREF GridTarget) performs exactly the writes these replaced, so a terminal
frame is byte-identical through it. A window arm's target implements the same
names on its canvas.
*/
module cell_target;

import sparkles.base.term_color : RgbColor;
import sparkles.ui.canvas : DrawOp, popShiftOp, pushShiftOp, RuleEdge;
import sparkles.ui.geometry : Point, Rect;
import sparkles.ui.frame_list : FrameList;
import sparkles.ui.layout : DelegateMeasure;
import sparkles.ui.paragraph_state : CellSpan;
import sparkles.ui.style : Slot;
import sparkles.ui_tui : CellStyle, Color, Grid, paintGrid;

/// True when `T` carries every operation hue's cell painting uses.
enum isCellTarget(T) = is(typeof((ref T t, ref Grid src) {
    ushort c = t.cols, r = t.rows;
    t.clearTo(CellStyle.init);
    t.fillRect(ushort(0), ushort(0), ushort(1), ushort(1), CellStyle.init);
    cast(void) t.putText(ushort(0), ushort(0), "x", CellStyle.init);
    t.ops(RgbColor.init, (const(DrawOp)[]).init, 0, 0, Rect.init);
    t.tintBg(0, 0, Color.init);
    t.tintSpan(CellSpan.init, Rect.init, Color.init);
    t.ruleCell(0, 0, CellStyle.init);
    t.vrule(0, 0, 1, CellStyle.init);
    t.blit(src, 0, 0, Rect.init);
}));

/// The terminal's target: a cell grid, written in place.
struct GridTarget
{
    Grid* grid; ///

    ushort cols() const @safe pure nothrow @nogc => grid.cols; ///
    ushort rows() const @safe pure nothrow @nogc => grid.rows; ///

    /// Every cell set to `st`.
    void clearTo(in CellStyle st) @safe nothrow => grid.clearTo(st);

    /// A rectangle of cells set to `st`.
    void fillRect(ushort x, ushort y, ushort w, ushort h, in CellStyle st) @safe pure nothrow @nogc
        => grid.fillRect(x, y, w, h, st);

    /// Text from `(x, y)`; answers the column after it.
    ushort putText(ushort x, ushort y, scope const(char)[] text, in CellStyle st) @safe
        => grid.putText(x, y, text, st);

    /// A display list painted at `(originX, originY)`, clipped to `clip` in
    /// canvas-local cells when it is not empty.
    void ops(in RgbColor pageBg, in DrawOp[] list, int originX = 0, int originY = 0,
        Rect clip = Rect.init) @system
        => paintGrid(*grid, pageBg, list, originX, originY, clip);

    /// The background of the cell at `(x, y)`. A grid keeps no frame list,
    /// so the slot naming what the tint means is for a window's target.
    void tintBg(int x, int y, Color bg, Slot = Slot.inherit) @safe pure nothrow @nogc
    {
        (*grid)[cast(ushort) x, cast(ushort) y].style.bg = bg;
    }

    /// The background of the cells of `clip` that `span` touches.
    void tintSpan(in CellSpan span, in Rect clip, Color bg, Slot slot = Slot.inherit) @safe pure nothrow @nogc
    {
        const r = span.cells.intersection(clip);
        foreach (y; r.y .. r.y + r.height)
            foreach (x; r.x .. r.x + r.width)
                tintBg(x, y, bg, slot);
    }

    /// One cell of a vertical rule: `│` in `st` where the cell is blank,
    /// `st`'s foreground on the glyph already there where it is not.
    void ruleCell(int x, int y, in CellStyle st) @safe
    {
        auto at = &(*grid)[cast(ushort) x, cast(ushort) y];
        if (at.grapheme == " ")
            grid.putText(cast(ushort) x, cast(ushort) y, "│", st);
        else
            at.style.fg = st.fg;
    }

    /// A divider down `h` cells from `(x, y)`: a `│` in each.
    void vrule(int x, int y, int h, in CellStyle st) @safe
    {
        foreach (row; y .. y + h)
            grid.putText(cast(ushort) x, cast(ushort) row, "│", st);
    }

    /// `src`'s cells copied in at `(dx, dy)`, keeping only the cells that land
    /// inside `bounds` (target cells).
    void blit(ref Grid src, int dx, int dy, in Rect bounds) @safe pure nothrow @nogc
    {
        foreach (y; 0 .. src.rows)
        {
            const ty = dy + y;
            if (ty < bounds.y || ty >= bounds.y + bounds.height)
                continue;
            foreach (x; 0 .. src.cols)
            {
                const tx = dx + x;
                if (tx < bounds.x || tx >= bounds.x + bounds.width)
                    continue;
                (*grid)[cast(ushort) tx, cast(ushort) ty] = src[cast(ushort) x, cast(ushort) y];
            }
        }
    }
}

static assert(isCellTarget!GridTarget);

@("cell_target.GridTarget.readBackOperations")
@system unittest
{
    Grid g;
    g.resize(4, 2);
    auto t = GridTarget(&g);
    CellStyle st;
    st.fg = Color.fromRgb(RgbColor(1, 2, 3));
    t.putText(1, 0, "a", CellStyle.init);

    // A rule draws into blank cells and recolours the glyph it crosses.
    t.ruleCell(0, 0, st);
    t.ruleCell(1, 0, st);
    assert(g[0, 0].grapheme == "│" && g[0, 0].style.fg == st.fg);
    assert(g[1, 0].grapheme == "a" && g[1, 0].style.fg == st.fg);

    // A tint touches the background only.
    t.tintBg(1, 0, st.fg);
    assert(g[1, 0].grapheme == "a" && g[1, 0].style.bg == st.fg);

    // A blit keeps to its bounds.
    Grid src;
    src.resize(2, 2);
    src.putText(0, 0, "xy", CellStyle.init);
    t.blit(src, 3, 1, Rect(0, 0, 4, 2));
    assert(g[3, 1].grapheme == "x");
    assert(g[2, 1].grapheme == " ");
}

/**
`src`'s cells as display-list operations appended to `buf`, at the grid's own
origin: background runs coalesced into one fill each, glyphs into one text run
per word in its own style, so a window paints a terminal pane's cells as text
(which the CRT's hover can find) rather than as a picture of it. A colour that
is not RGB falls back to `fg` or `bg`.
*/
void appendGridOps(B)(ref B buf, ref Grid src, RgbColor fg, RgbColor bg)
{
    import sparkles.base.buffer : UniqueBuffer;
    import sparkles.base.term_style : TextAttr, UnderlineStyle;
    import sparkles.base.text.utf : decodeToken, UtfMode, UtfStatus;
    import sparkles.ui.geometry : Rect;
    import sparkles.ui.style : Slot, Visual;
    import sparkles.ui_tui : Cell;

    alias TColor = typeof(Cell.init.style.fg());
    static RgbColor cellColor(in TColor value, RgbColor fallback) @safe pure nothrow @nogc
        => value.kind == TColor.Kind.rgb ? value.rgb : fallback;

    foreach (y; 0 .. src.rows)
    {
        // Coalesce equal-background runs into one fill each.
        int runStart;
        RgbColor runBg;
        bool haveRun;
        void flush(int endX)
        {
            if (haveRun)
                buf.fillRect(Rect(runStart, y, endX - runStart, 1),
                    Slot.inherit, Visual(bg: runBg, hasBg: true));
            haveRun = false;
        }

        foreach (x; 0 .. src.cols)
        {
            const cell = src[cast(ushort) x, cast(ushort) y];
            const cbg = cellColor(cell.style.bg, bg);
            if (!haveRun || cbg != runBg)
            {
                flush(x);
                runStart = x;
                runBg = cbg;
                haveRun = true;
            }
        }
        flush(src.cols);

        // Glyphs, coalesced into runs: a word is one operation, so the text
        // under the pointer is a word rather than a letter, and the spaces
        // between words belong to the run they sit inside. Only a one-cell,
        // one-codepoint glyph joins a run — the canvas draws a run one
        // codepoint per column — and anything else (a wide glyph, a combining
        // sequence) keeps an operation of its own.
        UniqueBuffer!(char, 256) run;
        int runX = -1;     // the run's first cell, or -1 when none is open
        int inkEnd;        // one past its last non-space cell
        size_t inkLength;  // its text up to that cell
        Visual runV;
        void flushRun()
        {
            if (runX >= 0)
                buf.textRun(Rect(runX, y, inkEnd - runX, 1),
                    run[][0 .. inkLength], Slot.inherit, runV);
            runX = -1;
            run.clear();
        }

        foreach (x; 0 .. src.cols)
        {
            const cell = src[cast(ushort) x, cast(ushort) y];
            if (cell.width == 0) // a wide glyph's continuation cell
                continue;
            const g = cell.grapheme;
            const attrs = cell.style.attrs;
            const v = Visual(fg: cellColor(cell.style.fg, fg),
                styleBits: cast(ushort)(attrs.bits
                    & (TextAttr.bold.bits | TextAttr.italic.bits
                        | TextAttr.strikethrough.bits)),
                underline: cell.style.underline);
            if (g.length == 0 || g == " ")
            {
                // A space draws nothing unless it is underlined or struck
                // through, and then only in its own style.
                const plain = !(runV.styleBits & TextAttr.strikethrough.bits)
                    && runV.underline == UnderlineStyle.none;
                if (runX >= 0 && (plain || v == runV))
                    run ~= ' ';
                else
                    flushRun();
                continue;
            }
            bool singleScalar;
            if (cell.width == 1)
            {
                const decoded = decodeToken(g, UtfMode.strict);
                singleScalar = decoded.result.status == UtfStatus.ok
                    && decoded.result.consumed == g.length;
            }
            if (!singleScalar)
            {
                flushRun();
                buf.textRun(Rect(x, y, cell.width, 1), g, Slot.inherit, v);
                continue;
            }
            if (runX < 0 || v != runV)
            {
                flushRun();
                runX = x;
                runV = v;
            }
            run ~= g;
            inkEnd = x + 1;
            inkLength = run.length;
        }
        flushRun();
    }
}

/**
A window's target: the host's canvas, in cells (hue plan `H2`).

The grid's writes become fills and text runs; a display list is replayed at
its origin with the grid canvas's clip convention (the clip is relative to the
origin). The read-back operations are what a canvas can do instead of reading
a cell: `tintBg` lays a translucent band over what is drawn, `ruleCell` draws
the rule's glyph over it, and `blit` paints the pane's cells as operations
(`appendGridOps`).
*/
struct CanvasTarget(C)
    if (is(C == P*, P))
{
    import sparkles.ui.canvas : fillRectOp, popClipOp, pushClipOp, ruleOp, textRunOp;
    import sparkles.ui.cmd_buffer : CmdBuffer;
    import sparkles.ui.geometry : Point;
    import sparkles.ui.interp.immediate : paint;
    import sparkles.ui.style : Visual;

    C canvas;         /// the host's canvas, by pointer
    ushort cols_;     /// the surface, in cells
    ushort rows_;     /// ditto
    RgbColor pageFg;  /// what a colour that is not RGB falls back to
    RgbColor pageBg;  /// ditto
    /// How much of a tinted cell's background shows over its text.
    ubyte tintAlpha = 0x60;
    /// How the host measures text in the faces it draws (`GLY10`), so a
    /// widget that wraps prose wraps it where the window's face runs out,
    /// not where its cells would; unset, a run is as wide as its cells.
    DelegateMeasure measure;
    /// A cell's size in device pixels, where the canvas draws in them.
    int cellW, cellH;
    /**
    Where the frame's operations are recorded as they are painted, when set
    (`EFX23`): what the CRT's reactions are harvested from. The cells paint
    exactly as they do without it; the record is what each write was, in
    absolute cells, under the slot that says what it is — the selection,
    the divider, the thumb — with the panes as groups ($(LREF beginGroup)).
    Call $(LREF flush) before reading it.
    */
    FrameList* frame;

    ushort cols() const @safe pure nothrow @nogc => cols_; ///
    ushort rows() const @safe pure nothrow @nogc => rows_; ///

    /// The whole surface filled with `st`'s background.
    void clearTo(in CellStyle st) => fillRect(0, 0, cols_, rows_, st);

    /// A rectangle of cells filled with `st`'s background.
    void fillRect(ushort x, ushort y, ushort w, ushort h, in CellStyle st)
    {
        const v = Visual(bg: bgOf(st), hasBg: true);
        canvas.fillRect(Rect(x, y, w, h), v);
        record(fillRectOp(Rect(x, y, w, h), Slot.inherit, v));
    }

    /// Text from `(x, y)` in `st`; answers the column after it.
    ushort putText(ushort x, ushort y, scope const(char)[] text, in CellStyle st)
    {
        import sparkles.base.term_style : TextAttr;

        canvas.textRun(Point(x, y), text, Visual(fg: fgOf(st), bg: bgOf(st),
            hasBg: true, styleBits: cast(ushort)(st.attrs.bits
                & (TextAttr.bold.bits | TextAttr.italic.bits
                    | TextAttr.strikethrough.bits))));
        static if (__traits(compiles, canvas.measure(text).width))
            const end = cast(ushort)(x + canvas.measure(text).width);
        else
        {
            import std.utf : count;

            const end = cast(ushort)(x + text.count);
        }
        // Where text was drawn is what the record keeps, not the text: the
        // cells it came from are the next frame's.
        record(textRunOp(Rect(x, y, end - x, 1), null));
        return end;
    }

    /// A display list painted at `(originX, originY)`, clipped to `clip` in
    /// origin-relative cells when it is not empty.
    void ops(in RgbColor, in DrawOp[] list, int originX = 0, int originY = 0,
        Rect clip = Rect.init)
    {
        const clipAt = Rect(clip.x + originX, clip.y + originY, clip.width, clip.height);
        if (!clip.empty)
        {
            canvas.pushClip(clipAt);
            record(pushClipOp(clipAt));
        }
        foreach (ref const src; list)
        {
            DrawOp op = src;
            op.translate(originX, originY);
            paint(*canvas, (() @trusted => (&op)[0 .. 1])());
            record(op);
        }
        if (!clip.empty)
        {
            canvas.popClip();
            record(popClipOp());
        }
    }

    /// What follows paints inside `r`, in cells, until `popClip`.
    void pushClip(in Rect r)
    {
        canvas.pushClip(r);
        record(pushClipOp(r));
    }

    /// ditto
    void popClip()
    {
        record(popClipOp());
        canvas.popClip();
    }

    /// What follows paints moved by a fraction of a cell (`LAY7`) until
    /// `popShift`: a document scrolled between rows (`SCV14`).
    void pushShift(float dx, float dy)
    {
        canvas.pushShift(dx, dy);
        record(pushShiftOp(dx, dy));
    }

    /// ditto
    void popShift()
    {
        record(popShiftOp());
        canvas.popShift();
    }

    /// A translucent band of `bg` over the cell at `(x, y)`; `slot` says
    /// what it marks (`Slot.selection`), for the frame's record.
    void tintBg(int x, int y, Color bg, Slot slot = Slot.inherit)
    {
        canvas.fillRect(Rect(x, y, 1, 1), Visual(bg: rgbOf(bg, pageBg),
            bgAlpha: tintAlpha, hasBg: true));
        if (frame is null)
            return;
        // A band is painted a cell at a time; the record keeps it as the
        // runs it makes along each row. It hides nothing under it.
        if (tint.width > 0 && tintSlot == slot && tint.y == y && tint.x + tint.width == x)
            tint = Rect(tint.x, tint.y, tint.width + 1, 1);
        else
        {
            flush();
            tint = Rect(x, y, 1, 1);
            tintSlot = slot;
        }
    }

    /**
    A translucent band of `bg` over what of `span` lies in `clip`, to the pixel
    on a canvas that draws in them (`cellW`, `cellH`); else over its cells.
    */
    void tintSpan(in CellSpan span, in Rect clip, Color bg, Slot slot = Slot.inherit)
    {
        const cells = span.cells.intersection(clip);
        static if (__traits(compiles, canvas.fillPx(0, 0, 1, 1, translucent(RgbColor.init, 0))))
            if (cellW > 0 && cellH > 0)
            {
                static int px(float v, int cell) => cast(int)(v * cell + (v < 0 ? -0.5f : 0.5f));
                const box = Rect(px(span.x, cellW), px(span.y, cellH), px(span.x + span.width, cellW)
                    - px(span.x, cellW), px(span.y + span.height, cellH) - px(span.y, cellH))
                    .intersection(Rect(clip.x * cellW, clip.y * cellH, clip.width * cellW, clip.height * cellH));
                if (box.empty)
                    return;
                canvas.fillPx(box.x, box.y, box.width, box.height, translucent(rgbOf(bg, pageBg), tintAlpha));
                return record(fillRectOp(cells, slot));
            }
        foreach (y; cells.y .. cells.y + cells.height)
            foreach (x; cells.x .. cells.x + cells.width)
                tintBg(x, y, bg, slot);
    }

    private static auto translucent(RgbColor c, ubyte alpha) @safe pure nothrow @nogc
    {
        import sparkles.shaders : v4;

        return v4(c.r / 255.0f, c.g / 255.0f, c.b / 255.0f, alpha / 255.0f);
    }

    /// The rule's glyph over the cell at `(x, y)`.
    void ruleCell(int x, int y, in CellStyle st)
        => canvas.textRun(Point(x, y), "│", Visual(fg: fgOf(st)));

    /// A hairline under `w` cells from `(x, y)`, in `fg` at `alpha`: the
    /// emphasis a window draws under the token the pointer is on. A grid
    /// has no line finer than a cell, so only this target has it.
    void strokeUnder(int x, int y, int w, in RgbColor fg, ubyte alpha)
    {
        static if (__traits(compiles, canvas.rule(Rect.init, RuleEdge.bottom, Visual.init)))
            canvas.rule(Rect(x, y, w, 1), RuleEdge.bottom, Visual(fg: fg, fgAlpha: alpha));
    }

    /// A divider down `h` cells from `(x, y)`: the hairline a window
    /// draws where the canvas has one, else a `│` in each cell.
    void vrule(int x, int y, int h, in CellStyle st)
    {
        static if (__traits(compiles, canvas.rule(Rect.init, RuleEdge.centerX, Visual.init)))
            canvas.rule(Rect(x, y, 1, h), RuleEdge.centerX, Visual(fg: fgOf(st)));
        else
            foreach (row; y .. y + h)
                canvas.textRun(Point(x, row), "│", Visual(fg: fgOf(st)));
        record(ruleOp(Rect(x, y, 1, h), RuleEdge.centerX, Slot.border));
    }

    /// `src`'s cells painted at `(dx, dy)`, keeping to `bounds` (surface cells).
    void blit(ref Grid src, int dx, int dy, in Rect bounds)
    {
        CmdBuffer buf;
        appendGridOps(buf, src, pageFg, pageBg);
        ops(pageBg, buf[], dx, dy,
            Rect(bounds.x - dx, bounds.y - dy, bounds.width, bounds.height));
    }

    /// Opens a region of the frame's record — a pane, a modal — `focused`
    /// when it holds the input focus; $(LREF endGroup) closes it.
    void beginGroup(bool focused)
    {
        if (frame is null)
            return;
        flush();
        frame.beginGroup(focused);
    }

    /// ditto
    void endGroup()
    {
        if (frame is null)
            return;
        flush();
        frame.endGroup();
    }

    /// Records the band being gathered: the record is whole after this.
    void flush()
    {
        if (frame is null || tint.width == 0)
            return;
        const band = tint;
        tint = Rect.init;
        record(fillRectOp(band, tintSlot));
    }

    private Rect tint;
    private Slot tintSlot;

    private void record(in DrawOp op)
    {
        if (frame is null)
            return;
        flush(); // a band gathered so far was painted before this
        NoCanvas none;
        frame.emit(none, op);
    }

    private RgbColor fgOf(in CellStyle st) const => rgbOf(st.fg, pageFg);
    private RgbColor bgOf(in CellStyle st) const => rgbOf(st.bg, pageBg);

    private static RgbColor rgbOf(in Color c, RgbColor fallback) @safe pure nothrow @nogc
        => c.kind == Color.Kind.rgb ? c.rgb : fallback;
}

// The canvas a frame's record paints through: it draws nothing, so the
// record follows the cells without painting them twice.
private struct NoCanvas
{
    import sparkles.ui.canvas : LineStyle;
    import sparkles.ui.geometry : Size;
    import sparkles.ui.style : Visual;

    void fillRect(in Rect, in Visual) {}
    void textRun(in Point, scope const(char)[], in Visual) {}
    void glyph(in Point, dchar, in Visual) {}
    void line(in Point, in Point, in Visual, LineStyle) {}
    Size measure(scope const(char)[]) => Size.init;
}

@("cell_target.CanvasTarget.originClipAndBlit")
@system unittest
{
    import sparkles.ui.canvas : fillRectOp, OpKind, RecordingCanvas;
    import sparkles.ui.style : Slot, Visual;

    RecordingCanvas rec;
    auto t = CanvasTarget!(RecordingCanvas*)(&rec, 10, 4,
        RgbColor(200, 200, 200), RgbColor(10, 10, 10));
    static assert(isCellTarget!(typeof(t)));

    // A display list lands at its origin, and its clip is origin-relative,
    // as it is on the grid.
    t.ops(RgbColor.init, [fillRectOp(Rect(0, 0, 2, 1), Slot.inherit,
        Visual(hasBg: true))], 3, 1, Rect(0, 0, 1, 1));
    assert(rec.ops.length == 3);
    assert(rec.ops[0].kind == OpKind.pushClip && rec.ops[0].rect == Rect(3, 1, 1, 1));
    assert(rec.ops[1].kind == OpKind.fillRect && rec.ops[1].rect == Rect(3, 1, 2, 1));
    assert(rec.ops[2].kind == OpKind.popClip);

    // A tint is translucent, so the text under it still shows.
    rec.ops = null;
    t.tintBg(2, 2, Color.fromRgb(RgbColor(1, 2, 3)));
    assert(rec.ops.length == 1 && rec.ops[0].kind == OpKind.fillRect
        && rec.ops[0].rect == Rect(2, 2, 1, 1));

    // A pane's cells become text, clipped to the surface the bounds name.
    Grid src;
    src.resize(3, 1);
    src.putText(0, 0, "abc", CellStyle.init);
    rec.ops = null;
    t.blit(src, 8, 3, Rect(0, 0, 10, 4));
    assert(rec.ops[0].kind == OpKind.pushClip && rec.ops[0].rect == Rect(0, 0, 10, 4));
    bool sawText;
    foreach (ref op; rec.ops)
        if (op.kind == OpKind.textRun)
        {
            assert(op.text == "abc" && op.rect.origin == Point(8, 3));
            sawText = true;
        }
    assert(sawText);
}

@("cell_target.CanvasTarget.recordsTheFrameForTheCrt")
@system unittest
{
    import sparkles.ui.canvas : OpKind, RecordingCanvas;
    import sparkles.ui.frame_list : firstOfSlot, focusedExtent, textAt;
    import sparkles.ui.geometry : Point;

    // `EFX23`: the target paints as before and records each write in
    // absolute cells, a selection tinted cell by cell kept as one band.
    RecordingCanvas rec;
    FrameList frame;
    auto t = CanvasTarget!(RecordingCanvas*)(&rec, 20, 6,
        RgbColor(200, 200, 200), RgbColor(10, 10, 10));
    t.frame = &frame;

    CellStyle st;
    t.beginGroup(false);
    t.putText(1, 1, "tree", st);
    t.endGroup();
    t.vrule(6, 0, 6, st);
    t.beginGroup(true);
    t.fillRect(7, 0, 13, 6, st);
    t.putText(8, 2, "hello", st);
    foreach (x; 9 .. 12)
        t.tintBg(x, 2, Color.fromRgb(RgbColor(0, 0, 200)), Slot.selection);
    t.endGroup();
    t.flush();

    Rect r;
    assert(focusedExtent(frame, r) && r == Rect(7, 0, 13, 6), "the focused pane");
    assert(firstOfSlot(frame.ops, Slot.selection, r) && r == Rect(9, 2, 3, 1),
        "the cell-by-cell tint is one band");
    assert(firstOfSlot(frame.ops, Slot.border, r) && r == Rect(6, 0, 1, 6), "the divider");
    assert(textAt(frame.ops, Point(10, 2), r) && r == Rect(8, 2, 5, 1),
        "the run under a cell, not hidden by the band over it");
    assert(!textAt(frame.ops, Point(2, 4), r));
    // Without a record, nothing is kept.
    auto plain = CanvasTarget!(RecordingCanvas*)(&rec, 20, 6,
        RgbColor(200, 200, 200), RgbColor(10, 10, 10));
    plain.tintBg(1, 1, Color.fromRgb(RgbColor(0, 0, 200)), Slot.selection);
    plain.flush();
}
