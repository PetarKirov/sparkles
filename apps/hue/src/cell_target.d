/**
Where hue's cell-positioned painting lands (hue plan `H1`).

The workspace, its viewer and its explorer paint in cells: display lists for
nearly everything, and a handful of direct cell writes for the rest. Those
writes used to name the terminal's `Grid`, so the component could paint
nowhere else. They now go through a cell target: the grid's own writes
(`clearTo`, `fillRect`, `putText`), a display list at an origin (`ops`), and
the three operations that used to read a cell back, each named for what it
means rather than how a grid does it:

$(UL
    $(LI `tintBg`: the background of one cell, for a selection, a search
        match or the inspector's extent;)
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
import sparkles.ui.canvas : DrawOp;
import sparkles.ui.geometry : Rect;
import sparkles.ui_tui : CellStyle, Color, Grid, paintGrid;

/// True when `T` carries every operation hue's cell painting uses.
enum isCellTarget(T) = is(typeof((ref T t, ref Grid src) {
    ushort c = t.cols, r = t.rows;
    t.clearTo(CellStyle.init);
    t.fillRect(ushort(0), ushort(0), ushort(1), ushort(1), CellStyle.init);
    cast(void) t.putText(ushort(0), ushort(0), "x", CellStyle.init);
    t.ops(RgbColor.init, (const(DrawOp)[]).init, 0, 0, Rect.init);
    t.tintBg(0, 0, Color.init);
    t.ruleCell(0, 0, CellStyle.init);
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

    /// The background of the cell at `(x, y)`.
    void tintBg(int x, int y, Color bg) @safe pure nothrow @nogc
    {
        (*grid)[cast(ushort) x, cast(ushort) y].style.bg = bg;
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
