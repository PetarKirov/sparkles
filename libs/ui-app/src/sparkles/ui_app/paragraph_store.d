/**
The host's paragraph store (`STX1`–`STX12`, `STX29`,
`docs/specs/ui/shaped-text.md`): prose set in proportional faces by
`sparkles:text-layout`, kept across frames.

Widgets are built again every frame and own nothing that outlives one, so the
prepared paragraphs live here, found by what they hold: the same text in the
same fonts is shaped once, whichever node names it and however wide. A frame
names a paragraph by $(REF ParagraphId, sparkles,ui,paragraph), which goes
stale when its slot is given to another.
*/
module sparkles.ui_app.paragraph_store;

version (UiAppGuiVulkan):

import std.math.traits : isNaN;
import std.typecons : Nullable;

import sparkles.base.buffer : HeapBuffer;
import sparkles.base.text.wrap : WhitespaceMode;
import sparkles.text_layout;
import sparkles.ui.canvas : FaceAxis, GlyphFace, GlyphLine, GlyphRecord;
import sparkles.ui.geometry : Rect;
import sparkles.ui.paragraph : ParagraphCluster, ParagraphId, Paragraphs;
import sparkles.ui.style : FontRole, TextStyle, TypeStep, uiStepOf;
import sparkles.ui.widget : Align, Widget, WidgetKind, WidgetTree;
import sparkles.ui.wrap : TextSpan, TextWrap;

/// What a role sets text in.
struct RoleFont
{
    Font font;            /// the face stack at its size, in pixels
    float lineHeight = 0; /// from one baseline to the next, in pixels
}

/**
One host's paragraphs. Not shared between threads: the engine it shapes with
is this thread's.

The host sets `fontOf` and `cell`, and calls $(LREF frameEnded) once a frame
has been recorded by its canvas. Between two of those calls no paragraph is
freed or replaced (`STX5`).
*/
final class ParagraphStore : Paragraphs
{
    /// The bytes it keeps for paragraphs no current frame names: twice hue's
    /// popup corpus and a 100 KiB document together (`STX29`, §8).
    enum size_t defaultBudget = 8 * 1024 * 1024;

    TextEngine engine;             /// the faces, opened by the host
    size_t budget = defaultBudget; /// ditto, as this application sets it

    private
    {
        Nullable!RoleFont delegate(in TextStyle) @safe fontOf_;
        FontStack delegate(in FontStack, scope const(char)[] text) @safe covering_;
        int cellW_ = 1, cellH_ = 1;
        Entry*[] slots_;
        uint[] free_;
        // Keyed by the whole key, so equal hashes are told apart by their bytes.
        uint[immutable(ubyte)[]] byKey_;
        HeapBuffer!ubyte key_; // the key being looked up
        InlineItem[] items_;
        ParagraphId[] ids_;
        ulong frame_ = 1;
        size_t bytes_;
        size_t prepared_;
        Ellipsis*[] ellipses_;
        HeapBuffer!GlyphRecord run_; // the run being handed out
    }

    // Of the last paragraph prepared by any store of this thread: an id a
    // host's earlier store gave out, for other fonts, names nothing in the next.
    private static uint lastGeneration;

    // A paragraph broken at one width.
    private static struct Broken
    {
        int cells;
        ulong asked; // the frame that last asked for it
        HeapBuffer!LineRange lines;
    }

    // "…" in a font, for the line a box too low for its paragraph ends at.
    private static struct Ellipsis
    {
        Font font;
        Prepared prepared;
        ParagraphGlyphs glyphs;
    }

    private static struct Entry
    {
        immutable(ubyte)[] key;
        uint generation;
        ulong named; // the frame that last named it
        size_t bytes;
        Prepared prepared;
        ParagraphGlyphs glyphs;
        float lineHeight = 0;
        float baseline = 0; // below each line's top, the same for every font on it
        float hang = 0; // pixels every line but the first starts in by
        int hangCells; // ditto in cells, where the widget says it
        TextWrap wrap;
        Ellipsis* ellipsis; // in its first item's font
        // One per width asked for: its scratch layout's and the one shown, and
        // any more a frame asks for, which it may still read.
        Broken*[] broken;
    }

@safe:

    /**
    `fontOf` gives the font prose of a style is set in, or null for a style
    this host leaves to the cells; `covering`, that font's stack with the
    fallbacks `text` needs, asked once a paragraph is prepared. A change of
    what either answers is told by $(LREF reset).
    */
    this(Nullable!RoleFont delegate(in TextStyle) @safe fontOf,
        FontStack delegate(in FontStack, scope const(char)[] text) @safe covering = null)
    {
        fontOf_ = fontOf;
        covering_ = covering;
    }

    /// The size of a cell, in the fonts' pixels.
    void cell(int width, int height) pure nothrow
    in (width > 0 && height > 0)
    {
        if (width == cellW_ && height == cellH_)
            return;
        cellW_ = width;
        cellH_ = height;
        // Widths are kept in cells: broken again at the new ones.
        foreach (e; slots_)
            if (e !is null)
            {
                if (e.hangCells)
                    e.hang = e.hangCells * float(cellW_);
                foreach (b; e.broken)
                    b.asked = 0;
            }
    }

    /// Forgets every paragraph: the fonts changed. Ids handed out are stale.
    void reset()
    {
        foreach (i, e; slots_)
            if (e !is null)
                release(cast(uint) i);
        ellipses_ = null;
    }

    /**
    The frame's paint has been recorded: paragraphs it did not name go, least
    recently named first, until the rest fit the budget.
    */
    void frameEnded()
    {
        import std.algorithm : sort;

        if (bytes_ > budget)
        {
            uint[] dropped;
            foreach (i, e; slots_)
                if (e !is null && e.named != frame_)
                    dropped ~= cast(uint) i;
            dropped.sort!((a, b) => slots_[a].named < slots_[b].named);
            foreach (i; dropped)
            {
                if (bytes_ <= budget)
                    break;
                release(i);
            }
        }
        ++frame_;
    }

    /// Paragraphs prepared since the store was made.
    size_t preparations() const pure nothrow @nogc => prepared_;
    /// Bytes its paragraphs hold, lines and glyphs included.
    size_t bytes() const pure nothrow @nogc => bytes_;
    /// Paragraphs it holds.
    size_t length() const pure nothrow @nogc => slots_.length - free_.length;

    /// Whether `id` still names a paragraph here.
    bool holds(ParagraphId id) const pure nothrow @nogc
        => id && id.slot < slots_.length && slots_[id.slot] !is null
            && slots_[id.slot].generation == id.generation;

    // ── Paragraphs ──────────────────────────────────────────────────────

    const(ParagraphId)[] prepare(in WidgetTree tree)
    {
        ids_.length = tree.nodes.length;
        foreach (i, ref n; tree.nodes)
            ids_[i] = prepareNode(n);
        return ids_;
    }

    int naturalCells(ParagraphId id)
    {
        auto e = entry(id);
        const hang = countLines(e.prepared, float.infinity) > 1 ? e.hang : 0;
        return cellsUp(naturalWidth(e.prepared) + hang, cellW_);
    }

    /// The narrowest width no word overflows.
    int minCells(ParagraphId id)
    {
        auto e = entry(id);
        return cellsUp(e.prepared.minContent + e.hang, cellW_);
    }

    int rows(ParagraphId id, int cells)
        => cellsUp(lines(id, cells).length * entry(id).lineHeight, cellH_);

    /// The paragraph's lines at `cells`, the ones both its height and its
    /// paint are taken from (`STX6`, `STX9`). Valid until the frame ends.
    const(LineRange)[] lines(ParagraphId id, int cells)
    {
        auto e = entry(id);
        Broken* at;
        foreach (b; e.broken)
        {
            if (b.asked && b.cells == cells)
            {
                b.asked = frame_;
                return b.lines[];
            }
            // One no line of which this frame has read.
            if (b.asked < frame_ && (at is null || b.asked < at.asked))
                at = b;
        }
        if (at is null || e.broken.length < 2)
            e.broken ~= at = new Broken;
        const before = at.lines.capacity * LineRange.sizeof;
        at.cells = cells;
        at.asked = frame_;
        breakLines(e, room(cells, 0), at.lines);
        // As many lines as greedy breaking, in the least width that holds
        // them (CSS `text-wrap: balance`).
        if (const count = e.wrap == TextWrap.balanced ? at.lines.length : 0)
        {
            float low = 0, high = room(cells, 0);
            while (high - low > 0.5f && count > 1)
            {
                const middle = (low + high) / 2;
                breakLines(e, middle, at.lines);
                if (at.lines.length > count)
                    low = middle;
                else
                    high = middle;
            }
            breakLines(e, high, at.lines);
        }
        const grown = at.lines.capacity * LineRange.sizeof - before;
        e.bytes += grown;
        bytes_ += grown;
        return at.lines[];
    }

    void eachRun(ParagraphId id, int cells, int rows, Align align_,
        scope void delegate(size_t item, in GlyphLine run) @safe sink)
    {
        auto e = entry(id);
        eachLine(id, cells, rows, align_, (size_t _, ref const LineRange line, float left, float top, float cut) {
            size_t item = e.prepared.itemOf(line.start.segment < e.prepared.length ? line.start.segment : 0);
            drawLine(e.prepared, e.glyphs, line, left, top, e, (size_t i, in GlyphLine run) {
                item = i;
                sink(i, run);
            });
            if (cut.isNaN)
                return;
            LineRange dots;
            if (nextLine(e.ellipsis.prepared, float.infinity, Cursor.init, dots))
                drawLine(e.ellipsis.prepared, e.ellipsis.glyphs, dots, cut, top, e,
                    (size_t _, in GlyphLine run) { sink(item, run); });
        });
    }

    // `line` of `p`, its runs handed out placed as a line of `e`'s is.
    private void drawLine(ref const Prepared p, ref const ParagraphGlyphs glyphs, ref const LineRange line,
        float left, float top, const(Entry)* e, scope void delegate(size_t item, in GlyphLine run) @safe sink)
    {
        cast(void) lineRuns!((LineRun r) {
            if (r.box || !r.text.length)
                return;
            const font = p.itemInfo[r.item].font;
            run_.clear(releaseStorage: false);
            placedGlyphs!((PlacedGlyph g) {
                run_ ~= GlyphRecord(g.glyph, g.x - r.x, g.y, g.at);
            })(glyphs, p, r);
            // White space has no glyph, but its run's background and
            // underline are drawn: the face of the item it is in.
            const face = &engine.face(font.stack.faces[r.face == noFace ? 0 : r.face]);
            FaceAxis[maxFaceCoordinates] axes;
            foreach (k, c; face.coordinates)
                axes[k] = FaceAxis(c.tag.value, c.value);
            () @trusted {
                sink(r.item, GlyphLine(
                    GlyphFace(face.bytes, axes[0 .. face.coordinates.length], face.index,
                        cast(int)(font.size * 64 + 0.5f)),
                    run_[], r.text, left + r.x, r.width,
                    top + e.baseline, top, e.lineHeight,
                    cellsOf(left + r.x, top, r.width, e.lineHeight)));
            }();
        })(p, line, PaintOptions(keepSpaces: true));
    }

    void eachCluster(ParagraphId id, int cells, int rows, Align align_,
        scope void delegate(in ParagraphCluster cluster) @safe sink)
    {
        if (!holds(id))
            return;
        auto e = entry(id);
        eachLine(id, cells, rows, align_, (size_t i, ref const LineRange line, float left, float top, float _) {
            cast(void) caretClusters!((CaretCluster c) {
                const from = e.prepared.sourceOf(c.item, c.start, c.end);
                sink(ParagraphCluster(c.item, from[0], from[1], cast(uint) i, (left + c.x) / cellW_,
                    c.width / cellW_, top / cellH_, e.lineHeight / cellH_, c.rtl));
            })(e.prepared, line);
        });
    }

    void eachMark(ParagraphId id, int cells, int rows, Align align_, size_t item, size_t from, size_t to,
        scope void delegate(in GlyphLine box) @safe sink)
    {
        GlyphLine box;
        uint line;
        void done()
        {
            if (box.width > 0)
                sink(box);
            box = GlyphLine.init;
        }
        eachCluster(id, cells, rows, align_, (in ParagraphCluster c) {
            if (c.item != item || c.from >= to || c.to <= from || c.line != line)
                done();
            line = c.line;
            if (c.item != item || c.from >= to || c.to <= from)
                return;
            const x = c.x * cellW_, width = c.width * cellW_, top = c.top * cellH_, height = c.height * cellH_;
            if (box.height <= 0)
                box = GlyphLine(x: x, top: top, height: height, baseline: top);
            box.width = x + width - box.x;
            box.cells = cellsOf(box.x, top, box.width, height);
        });
        done();
    }

    bool keep(ParagraphId id)
    {
        if (!holds(id))
            return false;
        slots_[id.slot].named = frame_;
        return true;
    }

    // The lines the first `rows` rows hold whole (one at least), each with its
    // left edge as aligned and its top, in pixels. When that leaves some out,
    // the last is laid out again with room for an ellipsis, whose left edge
    // is `cut` (`STX17`); it is NaN for every other line.
    private void eachLine(ParagraphId id, int cells, int rows, Align align_,
        scope void delegate(size_t i, ref const LineRange line, float left, float top, float cut) @safe visit)
    {
        auto e = entry(id);
        const all = lines(id, cells);
        if (rows <= 0)
            return;
        const height = all.length * e.lineHeight;
        const box = rows * float(cellH_);
        const fit = height <= box ? all.length : box < 2 * e.lineHeight ? 1 : cast(size_t)(box / e.lineHeight);
        // What rounding its height up to whole rows left goes half above, half
        // below, to the pixel: a title stands in the middle of its band.
        const above = fit < all.length ? 0 : cast(int) ((cellsUp(height, cellH_) * float(cellH_) - height) / 2);
        foreach (i; 0 .. fit)
        {
            LineRange line = all[i];
            // A right-to-left paragraph starts at the right.
            const mirrored = (e.prepared.baseLevelAt(line.start.segment) & 1) != 0;
            const hang = i ? e.hang : 0;
            const width = room(cells, hang);
            float dots = 0;
            if (i + 1 == fit && fit < all.length)
            {
                LineRange cut;
                const wide = e.ellipsis.prepared.naturalWidth;
                if (nextLine(e.prepared, width > wide ? width - wide : 0, line.start, cut) && cut.width + wide <= width)
                {
                    line = cut;
                    dots = wide;
                }
            }
            const slack = width - line.width - dots;
            const share = align_ == Align.center ? 0.5f : (align_ == Align.end) != mirrored ? 1 : 0;
            const left = (mirrored ? 0 : hang) + (slack > 0 ? slack * share : 0);
            visit(i, line, left + (mirrored ? dots : 0), above + i * e.lineHeight,
                !dots ? float.nan : mirrored ? left : left + line.width);
        }
    }

    // The ellipsis in `font`, prepared the first time a paragraph is set in it.
    private Ellipsis* ellipsisIn(Font font)
    {
        foreach (e; ellipses_)
            if (e.font == font)
                return e;
        auto e = new Ellipsis;
        e.font = font;
        if (e.glyphs.prepare(engine, e.prepared, "…", font).hasError)
            return null;
        ellipses_ ~= e;
        return e;
    }

    /// What the paragraph was prepared into, for a painter. Stale ids fail.
    ref const(Prepared) prepared(ParagraphId id) => entry(id).prepared;
    /// ditto
    ref const(ParagraphGlyphs) glyphs(ParagraphId id) => entry(id).glyphs;
    /// From one of its baselines to the next, in pixels.
    float lineHeight(ParagraphId id) => entry(id).lineHeight;
    /// The cells its lines after the first start in by.
    float hangIndent(ParagraphId id) => entry(id).hang;

    private Rect cellsOf(float x, float y, float width, float height) const pure nothrow @nogc
    {
        const left = cast(int)(x / cellW_), top = cast(int)(y / cellH_);
        const right = cellsUp(x + width, cellW_), bottom = cellsUp(y + height, cellH_);
        return Rect(left, top, right > left ? right - left : 1, bottom > top ? bottom - top : 1);
    }

    // `e`'s lines where the first has `width` pixels.
    private void breakLines(Entry* e, float width, ref HeapBuffer!LineRange into)
    {
        into.clear(releaseStorage: false);
        const hang = e.hang;
        LineRange line;
        for (Cursor from; nextLine(e.prepared, from == Cursor.init ? width : width > hang ? width - hang : 0, from, line);
            from = line.end)
            into ~= line;
    }

    // ── the store ───────────────────────────────────────────────────────

    private float room(int cells, float hang) const pure nothrow @nogc
        => cells * float(cellW_) > hang ? cells * float(cellW_) - hang : 0;

    private Entry* entry(ParagraphId id)
    {
        assert(holds(id), "a stale paragraph id");
        return slots_[id.slot];
    }

    // The node's paragraph, prepared unless it is held; `init` for a node
    // laid out in cells.
    private ParagraphId prepareNode(in Widget n)
    {
        if (n.wrap == TextWrap.none || n.whitespace == WhitespaceMode.trimAroundBreak || (n.kind != WidgetKind.text && n.kind != WidgetKind.rich))
            return ParagraphId.init;
        items_.length = 0;
        () @trusted { items_.assumeSafeAppend(); }();
        key_.clear(releaseStorage: false);
        float lineHeight = 0;
        bool prose;
        // Code has no size of its own: it is read at the prose's around it, and
        // so is what names no role there (a list's marker, an icon).
        int around = uiStepOf(n.textStyle.fontRole, n.textStyle.typeStep, n.textStyle.fontScale);
        foreach (ref const s; n.spans)
            if (around < 0 && s.textStyle.fontRole == FontRole.body)
                around = uiStepOf(s.textStyle.fontRole, s.textStyle.typeStep, s.textStyle.fontScale);
        bool add(const(char)[] text, TextStyle style, bool nowrap)
        {
            if (uiStepOf(style.fontRole, style.typeStep, style.fontScale) < 0)
            {
                style.fontRole = FontRole.code;
                style.typeStep = around < 0 ? TypeStep.body : cast(TypeStep) around;
            }
            const f = fontOf_(style);
            if (f.isNull)
                return false;
            RoleFont r = f.get;
            // The size it is drawn at is the size it is measured at.
            r.font.size = cast(int)(r.font.size * 64 + 0.5f) / 64.0f;
            prose = prose || style.fontRole == FontRole.body;
            lineHeight = r.lineHeight > lineHeight ? r.lineHeight : lineHeight;
            // Read while this call lasts: the engine keeps none of it.
            items_ ~= InlineItem(() @trusted { return cast(const(char)[]) text; }(), r.font, nowrap: nowrap);
            put(r.font.stack.length);
            foreach (face; r.font.stack.faces)
                put(face.value);
            put(cast(uint)(r.font.size * 64 + 0.5f));
            put(r.font.letterSpacing);
            put(nowrap);
            put(text.length);
            key_ ~= cast(const(ubyte)[]) text;
            return true;
        }
        if (n.kind == WidgetKind.text)
        {
            if (!add(n.text, n.textStyle, false))
                return ParagraphId.init;
        }
        else
            foreach (ref const s; n.spans)
            {
                import sparkles.ui.layout : spanStyle;

                // Already broken by its author: a table's or a source row's.
                if (s.wrapPlan !is null || !add(s.text, spanStyle(s, n.textStyle), s.noBreak))
                    return ParagraphId.init;
            }
        if (!prose)
            return ParagraphId.init;
        // As the cells wrap it: a newline breaks whatever the mode, and plain
        // text collapses its spaces.
        const kept = n.kind == WidgetKind.rich && n.whitespace == WhitespaceMode.preserve;
        const options = PrepareOptions(whiteSpace: kept ? WhiteSpace.preWrap : WhiteSpace.preLine);
        const hang = n.kind == WidgetKind.rich && n.hangIndent > 0 ? n.hangIndent : 0;
        put(options.whiteSpace);
        const byLeader = hangsByLeader(n, hang);
        put(hang);
        put(byLeader);
        put(n.wrap);
        put(lineHeight);

        if (auto held = () @trusted { return cast(immutable(ubyte)[]) key_[]; }() in byKey_)
        {
            auto e = slots_[*held];
            e.named = frame_;
            return ParagraphId(*held, e.generation);
        }
        if (covering_ !is null)
            foreach (ref it; items_)
                it.font.stack = covering_(it.font.stack, it.text);
        auto e = new Entry;
        e.ellipsis = ellipsisIn(items_[0].font);
        ++prepared_;
        if (e.ellipsis is null || e.glyphs.prepareInline(engine, e.prepared, items_, options).hasError)
            return ParagraphId.init; // the cells show what the engine refuses
        () @trusted { e.prepared.compact(); }(); // nothing views it yet
        e.key = key_[].idup;
        e.generation = ++lastGeneration;
        e.named = frame_;
        e.lineHeight = lineHeight;
        e.baseline = baseline(engine.ascent(items_[0].font), engine.descent(items_[0].font), lineHeight);
        e.hang = byLeader ? leaderWidth(e.prepared) : hang * float(cellW_);
        e.hangCells = byLeader ? 0 : hang;
        e.wrap = n.wrap;
        e.bytes = Entry.sizeof + e.key.length + e.prepared.bytes + e.glyphs.bytes;
        bytes_ += e.bytes;
        uint slot;
        if (free_.length)
        {
            slot = free_[$ - 1];
            free_.length -= 1;
            slots_[slot] = e;
        }
        else
        {
            slot = cast(uint) slots_.length;
            slots_ ~= e;
        }
        byKey_[e.key] = slot;
        return ParagraphId(slot, e.generation);
    }

    // What the lines after the first hang by. A widget says it in cells; one
    // that hangs by its leader (a list's marker, an icon) hangs by the
    // leader's own width here, so its lines start under its text.
    private static bool hangsByLeader(in Widget n, int cells) pure nothrow @nogc
    {
        import sparkles.base.text.grapheme : visibleWidth;

        return cells && n.spans.length >= 2 && n.spans[0].noBreak && n.spans[0].srcStart == size_t.max
            && visibleWidth(n.spans[0].text) == cells;
    }

    private static float leaderWidth(ref const Prepared p) pure nothrow @nogc
    {
        float width = 0;
        foreach (k; 0 .. p.length)
            if (p.starts[k] < p.itemInfo[0].end)
                width += p.widths[k];
        return width;
    }

    private void put(T)(T v)
    if (__traits(isScalar, T))
    {
        key_ ~= () @trusted { return (cast(const(ubyte)*) &v)[0 .. T.sizeof]; }();
    }

    private void release(uint slot)
    {
        auto e = slots_[slot];
        bytes_ -= e.bytes;
        byKey_.remove(e.key);
        slots_[slot] = null;
        free_ ~= slot;
        // Its blocks go now, not when the collector finds it.
        () @trusted { destroy(*e); }();
    }
}

/**
The cells `px` takes, rounded up (`STX8`): to 1/64 px first, where a value
within 1/4096 of a step is that step, so a width scaled from units does not
spill into another cell for its last bit.
*/
int cellsUp(float px, int cell) @safe pure nothrow @nogc
{
    import std.math : ceil;

    if (!(px > 0))
        return 0;
    const steps = cast(long) ceil(double(px) * 64 - 1.0 / 4096);
    const per = long(cell) * 64;
    return cast(int) ((steps + per - 1) / per);
}

///
@("ui_app.paragraph_store.cellsUp")
@safe pure nothrow @nogc unittest
{
    assert(cellsUp(0, 10) == 0 && cellsUp(30, 10) == 3 && cellsUp(30.1f, 10) == 4);
    assert(cellsUp(30.000001f, 10) == 3, "float noise");
}

version (unittest)
{
    import sparkles.ui.geometry : Constraints, Rect;
    import sparkles.ui.layout : DelegateMeasure, layout;
    import sparkles.ui.widget : Builder;

    // A store of one fixed-advance face: docs at 10 px, 5 px a letter, on
    // lines 15 px apart, over cells of 8×16.
    private ParagraphStore testStore() @safe
    {
        RoleFont docs;
        auto s = new ParagraphStore((in TextStyle st) => st.fontRole == FontRole.body
            ? Nullable!RoleFont(docs) : Nullable!RoleFont.init);
        docs = RoleFont(Font(FontStack(s.engine.fixedFace(500).value), 10), 15);
        s.cell(8, 16);
        return s;
    }

    private WidgetTree page(const(char)[][] texts...) @safe
    {
        auto b = Builder();
        uint[] ids;
        foreach (t; texts)
            ids ~= b.add(Widget(kind: WidgetKind.text, text: t.idup, wrap: TextWrap.greedy,
                textStyle: TextStyle(fontRole: FontRole.body)));
        return b.finish(b.container(WidgetKind.column, ids));
    }
}

@("ui.paragraph.store.preparesOncePerKey")
@safe unittest
{
    auto s = testStore();
    DelegateMeasure m;
    m.paragraphs = s;
    foreach (cells; 4 .. 60)
    {
        cast(void) layout(page("one paragraph of some words", "and another", "and another"), Constraints(cells, 99), m);
        s.frameEnded();
    }
    assert(s.preparations == 2 && s.length == 2, "each text once, at every width");
}

@("ui.paragraph.store.clustersAreWhereTheyArePainted")
@safe unittest
{
    auto s = testStore();
    // 5 px a letter over cells of 8: "one  two" is one line, "three" the next.
    const id = s.prepare(page("one  two three"))[0];
    ParagraphCluster[] all;
    s.eachCluster(id, 6, 9, Align.start, (in ParagraphCluster c) { all ~= c; });
    assert(all.length == 12, "seven, the space they broke at hangs, then five");
    assert(all[1].from == 1 && all[1].to == 2 && all[1].x == 5 / 8f && all[1].width == 5 / 8f);
    assert(all[4].from == 5 && all[4].x == 20 / 8f, "past the space that collapsed");
    const last = all[$ - 1];
    assert(last.line == 1 && last.from == 13 && last.top == 16 / 16f && last.height == 15 / 16f);

    // Shown again without a layout, it is kept; gone, it says so.
    s.frameEnded();
    assert(s.keep(id));
    s.budget = 0;
    s.frameEnded();
    assert(s.holds(id), "named this frame");
    s.frameEnded();
    assert(!s.keep(id));
    s.eachCluster(id, 6, 9, Align.start, (in ParagraphCluster) { assert(false); });
}

@("ui.paragraph.store.staleHandleReadsNothing")
@safe unittest
{
    auto s = testStore();
    const id = s.prepare(page("words"))[0];
    assert(s.holds(id) && s.rows(id, 10) == 1);
    s.reset();
    assert(!s.holds(id) && s.length == 0 && s.bytes == 0);
    const next = s.prepare(page("others"))[0];
    assert(next.slot == id.slot && !s.holds(id) && s.holds(next), "its slot is another's");
}

@("ui.paragraph.store.evictsLeastRecentlyUsedPastBudget")
@safe unittest
{
    auto s = testStore();
    const a = s.prepare(page("first"))[0];
    s.frameEnded();
    const b = s.prepare(page("second"))[0];
    s.frameEnded();
    assert(s.holds(a) && s.holds(b), "within the budget nothing goes");
    s.budget = s.bytes;
    const c = s.prepare(page("third"))[0];
    s.frameEnded();
    assert(!s.holds(a) && s.holds(b) && s.holds(c), "the oldest, and no more than it takes");
    s.budget = 0;
    cast(void) s.prepare(page("third"));
    s.frameEnded();
    assert(s.holds(c) && s.length == 1, "never one the frame names");
}

@("ui.paragraph.measure.widthsAndRows")
@safe unittest
{
    auto s = testStore();
    // 27 letters at 5 px: 135 px on one line, 17 cells; the longest word 45.
    const id = s.prepare(page("one paragraph of some words"))[0];
    assert(s.naturalCells(id) == 17 && s.minCells(id) == 6);
    assert(s.rows(id, 17) == 1 && s.rows(id, 16) == 2);
    int before = int.max;
    foreach (cells; 1 .. 40)
    {
        const rows = s.rows(id, cells);
        assert(rows <= before, "never taller for being wider");
        before = rows;
    }
    foreach_reverse (cells; 1 .. 40)
        assert(s.rows(id, cells) >= before, "the same on the way back");
}

@("ui.paragraph.measure.spansHangAndRefuse")
@safe unittest
{
    auto s = testStore();
    Widget rich(TextSpan[] spans, int hang = 0)
        => Widget(kind: WidgetKind.rich, spans: spans, wrap: TextWrap.greedy, hangIndent: hang,
            textStyle: TextStyle(fontRole: FontRole.body));
    ParagraphId only(Widget w)
    {
        auto b = Builder();
        return s.prepare(b.finish(b.add(w)))[0];
    }
    // Two spans, one paragraph: "aaa bbbccc" breaks once, at the space.
    const joined = only(rich([TextSpan("aaa bbb"), TextSpan("ccc")]));
    assert(s.naturalCells(joined) == 7 && s.lines(joined, 5).length == 2);
    // Lines past the first have two cells less.
    auto text = [TextSpan("aaaa bbbb cccc dddd")];
    assert(s.lines(only(rich(text)), 6).length == 2 && s.lines(only(rich(text, 2)), 6).length == 3);
    // Under its marker's text, where it hangs by the marker's own width: 10 px
    // for two letters, not two cells.
    auto item = [TextSpan("* ", noBreak: true), TextSpan("aaaa bbbb")];
    assert(s.hangIndent(only(rich(item, 2))) == 10 && s.hangIndent(only(rich(item, 3))) == 24);
    // The same text with a source is no marker: a paragraph of its own.
    auto authored = item.dup;
    authored[0].srcStart = 0;
    authored[0].srcEnd = 2;
    assert(s.hangIndent(only(rich(authored, 2))) == 16 && s.hangIndent(only(rich(item, 2))) == 10);
    // Wider cells, wider indents; a marker's own width stays.
    const plain = only(rich(text, 2)), marked = only(rich(item, 2));
    s.cell(12, 16);
    assert(s.hangIndent(plain) == 24 && s.hangIndent(marked) == 10);
    s.cell(8, 16);
    // A span in a style the host has no face for leaves the node to the cells.
    assert(!only(rich([TextSpan("a"), TextSpan("b", textStyle: TextStyle(fontRole: FontRole.code))])));
}

@("ui.paragraph.paint.lastLineOfALowBoxEndsInAnEllipsis")
@safe unittest
{
    auto s = testStore();
    // 5 px a letter, 6 cells of 8: "one two", "three", "four", 15 px each.
    const id = s.prepare(page("one two three four"))[0];
    assert(s.rows(id, 6) == 3);
    static struct Drawn
    {
        string text;
        float right = 0, bottom = 0;
    }
    Drawn[] at(int rows, int cells = 6)
    {
        Drawn[] all;
        s.eachRun(id, cells, rows, Align.start, (size_t item, in GlyphLine run) {
            if (all.length && all[$ - 1].bottom == run.top + run.height)
                all[$ - 1].text ~= run.text;
            else
                all ~= Drawn(run.text.idup);
            all[$ - 1].right = run.x + run.width;
            all[$ - 1].bottom = run.top + run.height;
        });
        return all;
    }
    assert(at(3).length == 3 && at(3)[$ - 1].text == "four");
    // Two rows hold two lines, one row one, and the ellipsis is inside the box.
    foreach (rows; 1 .. 3)
        foreach (cells; 2 .. 7)
            foreach (l; at(rows, cells))
                assert(l.right <= cells * 8 && l.bottom <= rows * 16);
    const cut = at(2);
    assert(cut.length == 2 && cut[1].text == "three…");
    assert(at(1).length == 1 && at(1)[0].text == "one two…", at(1)[0].text);
    assert(at(0).length == 0);
}

@("ui.paragraph.paint.drawsWhatWasMeasured")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.canvas : OpKind, RecordingCanvas;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.interp.immediate : paint;
    import sparkles.ui.style : Palette;

    auto s = testStore();
    DelegateMeasure m;
    m.paragraphs = s;
    enum text = "one paragraph of some words";
    foreach (cells; 6 .. 20)
    {
        const tree = page(text);
        auto frames = layout(tree, Constraints(cells, 99), m);
        auto ops = buildDisplayList(tree, frames, Palette.init, RgbColor.init, RgbColor.init, m);
        // Painted after the store has let go of what it laid out.
        s.budget = 0;
        s.frameEnded();
        s.frameEnded();
        assert(s.length == 0);
        RecordingCanvas canvas;
        canvas.paint(ops);
        const rect = frames[0].rect;
        string shown;
        float right = 0, top = -1;
        foreach (ref op; canvas.ops)
        {
            if (op.kind != OpKind.glyphRun)
                continue;
            const line = op.glyphLine;
            assert(op.rect == rect && line.glyphs.length == line.text.length);
            if (line.top != top)
            {
                assert(top < 0 ? line.top * 2 <= 16 : line.top == top + 15, "one line after another");
                top = line.top;
                right = 0;
            }
            assert(line.x >= right, "left to right");
            right = line.x + line.width;
            assert(right <= rect.width * 8 && line.top + line.height <= rect.height * 16, "inside its rect");
            foreach (i, ref g; line.glyphs)
                assert(g.x == i * 5 && text[g.at] == line.text[i], "each letter where it was measured");
            shown ~= line.text;
        }
        assert(shown == "oneparagraphofsomewords", shown);
    }
}

version (unittest)
    private WidgetTree rich(TextSpan[] spans, TextWrap wrap = TextWrap.greedy,
        WhitespaceMode whitespace = WhitespaceMode.collapse) @safe
    {
        auto b = Builder();
        return b.finish(b.add(Widget(kind: WidgetKind.rich, spans: spans, wrap: wrap, whitespace: whitespace,
            textStyle: TextStyle(fontRole: FontRole.body))));
    }

@("ui.paragraph.store.anotherStoresHandleReadsNothing")
@safe unittest
{
    const old = testStore().prepare(page("words"))[0];
    auto next = testStore();
    const id = next.prepare(page("other words entirely"))[0];
    assert(old.slot == id.slot && !next.holds(old) && next.holds(id), "rebound fonts make a new store");
}

@("ui.paragraph.store.linesOutliveEveryWidthOfAFrame")
@safe unittest
{
    auto s = testStore();
    const id = s.prepare(page("one paragraph of some words that takes a few lines"))[0];
    const held = s.lines(id, 6);
    const copy = held.dup;
    foreach (cells; 7 .. 30)
        cast(void) s.lines(id, cells);
    assert(held == copy, "still what the frame read");
    s.frameEnded();
    const bytes = s.bytes;
    foreach (cells; 31 .. 50)
    {
        cast(void) s.lines(id, cells);
        s.frameEnded();
    }
    assert(s.bytes == bytes, "the next frames break into the lines already there");
}

/// Wrapped as the cells wrap it, whatever its faces.
@("ui.paragraph.store.wrapsByTheCellsPolicy")
@safe unittest
{
    auto s = testStore();
    // 5 px a letter over 8 px cells: a cell path of the same letters has
    // these texts and these lines.
    assert(s.prepared(s.prepare(page("a  b\nc"))[0]).text == "a b\nc");
    assert(s.prepared(s.prepare(rich([TextSpan("a "), TextSpan(" b\n c")]))[0]).text == "a b\nc");
    assert(s.prepared(s.prepare(rich([TextSpan("a "), TextSpan(" b")], whitespace: WhitespaceMode.preserve))[0]).text
        == "a  b");
    assert(!s.prepare(rich([TextSpan("a")], whitespace: WhitespaceMode.trimAroundBreak))[0], "left to the cells");

    // A held span keeps its spaces and its word, and no break falls in it.
    const id = s.prepare(rich([TextSpan("Ship "), TextSpan("to @maya ", noBreak: true), TextSpan("'s note")]))[0];
    assert(s.prepared(id).text == "Ship to @maya 's note");
    assert(s.lines(id, 6).length == 3 && s.lines(id, 6)[1].width == 40);

    // Balanced: as many lines as greedy, none much shorter than another.
    enum words = "aaa bbb ccc ddd eee f";
    const greedy = s.lines(s.prepare(page(words))[0], 13);
    auto even = rich([TextSpan(words)], TextWrap.balanced);
    const balanced = s.lines(s.prepare(even)[0], 13);
    assert(greedy.length == 2 && balanced.length == 2);
    assert(greedy[1].width < 10 && balanced[1].width > 40);
}

/// An effect on a paragraph itself covers it and nothing after it (`EFX5`).
@("ui.paragraph.store.effectClosesAfterIt")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.effect : Builtin;
    import sparkles.ui.style : Palette;

    auto s = testStore();
    DelegateMeasure m;
    m.paragraphs = s;
    auto tree = page("one two");
    tree.nodes[tree.root].effect = Builtin.dim;
    auto frames = layout(tree, Constraints(40, 99), m);
    OpKind[] kinds;
    foreach (ref op; buildDisplayList(tree, frames, Palette.init, RgbColor.init, RgbColor.init, m))
        kinds ~= op.kind;
    assert(kinds.length > 2 && kinds[0] == OpKind.pushEffect && kinds[$ - 1] == OpKind.popEffect);
}

/// A phrase's background and underline run on under its spaces; spaces with
/// neither draw nothing.
@("ui.paragraph.store.decoratesItsSpaces")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.base.term_style : UnderlineStyle;
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.style : Palette, Slot;

    auto s = testStore();
    DelegateMeasure m;
    m.paragraphs = s;
    float drawn(TextSpan span)
    {
        const tree = rich([TextSpan("a "), span]);
        auto frames = layout(tree, Constraints(40, 99), m);
        float right = 0, sum = 0;
        foreach (ref op; buildDisplayList(tree, frames, Palette.init, RgbColor.init, RgbColor.init, m))
            if (op.kind == OpKind.glyphRun)
                sum += op.glyphLine.width;
        return sum;
    }
    const link = TextStyle(fontRole: FontRole.body, underline: UnderlineStyle.single);
    assert(drawn(TextSpan("read more", textStyle: link)) == 5 + 45);
    assert(drawn(TextSpan("read more", textStyle: TextStyle(fontRole: FontRole.body))) == 5 + 40);
}
