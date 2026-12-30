/**
The glyphs a paragraph was measured with, kept so that a painter draws those
and never shapes a line again.

$(LREF ParagraphGlyphs.prepareInline) prepares a paragraph and keeps every
glyph its measurement shaped; $(LREF placedGlyphs) places the ones of a run
$(REF lineRuns, sparkles,text_layout,paint) reports: in visual order, with the
item's letter spacing, and for a soft-hyphen break the hyphen's own glyphs.

A run shaped again on its own can come out another width than it was measured
at (a mark cut from its base, a kerned pair). Drawn from here it cannot.
*/
module sparkles.text_layout.glyphs;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.base.text.grapheme : byGraphemeCluster;
import sparkles.font.cluster_shaping : ClusterGlyph;

import sparkles.text_layout.errors : LayoutResult;
import sparkles.text_layout.font : FaceId, Font, TextEngine;
import sparkles.text_layout.paint : LineRun;
import sparkles.text_layout.prepare : InlineItem, noFace, Prepared, PrepareOptions, SegmentKind;

/// A glyph measurement shaped, in pixels.
struct MeasuredGlyph
{
    /// Where its source starts in the prepared text (in a hyphen's, 0).
    uint at;
    /// Its id in its face.
    uint glyph;
    /// How far it moves the pen.
    float advance = 0;
    /// Its shaped offset from the pen: right, and up.
    float xOffset = 0, yOffset = 0;
}

/// A glyph to draw.
struct PlacedGlyph
{
    /// Its id in the run's face.
    uint glyph;
    /// Its origin from the line's left edge, and up from the baseline, in
    /// pixels.
    float x = 0, y = 0;
    /// Where its source starts in the prepared text; for a hyphen, where the
    /// line breaks.
    uint at;
}

/**
The glyphs of one $(REF Prepared, sparkles,text_layout,prepare), by source
byte. Reuse one with its paragraph: preparing again reuses the storage.
*/
struct ParagraphGlyphs
{
    private UniqueBuffer!MeasuredGlyph text_;
    // The hyphens' glyphs, and each item's range of them (empty for an item
    // no line can break at a soft hyphen in).
    private UniqueBuffer!MeasuredGlyph hyphen_;
    private UniqueBuffer!(uint[2]) hyphenOf_;
    private ulong revision_;

    @disable this(this);

    /**
    $(REF prepareInline, sparkles,text_layout,prepare), keeping the glyphs it
    measures with. A sink the engine already has does not see this
    paragraph. On an error `this` belongs to no paragraph.
    */
    LayoutResult!size_t prepareInline(ref TextEngine engine, ref Prepared p, scope const(InlineItem)[] items,
        in PrepareOptions options = PrepareOptions.init) @safe nothrow @nogc
    {
        import sparkles.text_layout.prepare : prepareItems = prepareInline;

        clear();
        auto previous = engine.glyphCapture;
        // The engine holds `this` for this call only: put back before returning.
        () @trusted { engine.glyphCapture = &take; }();
        auto r = prepareItems(engine, p, items, options);
        engine.glyphCapture = previous;
        if (r.hasError)
        {
            clear();
            return r;
        }
        order();
        shapeHyphens(engine, p);
        revision_ = p.revision;
        return r;
    }

    /// ditto, one item of `text` in `font`.
    LayoutResult!size_t prepare(ref TextEngine engine, ref Prepared p, scope const(char)[] text, in Font font,
        in PrepareOptions options = PrepareOptions.init) @safe nothrow @nogc
    {
        const InlineItem[1] items = [InlineItem.of(text, font)];
        // The items live for the call, and nothing keeps them past it.
        return () @trusted { return prepareInline(engine, p, items[], options); }();
    }

    // A hyphen is measured apart from the text, so shaped apart: once for
    // each item a line may break at a soft hyphen in.
    private void shapeHyphens(ref TextEngine engine, ref const Prepared p) @safe nothrow @nogc
    {
        foreach (s; 0 .. p.length)
        {
            if (p.kinds[s] != SegmentKind.softHyphen)
                continue;
            const item = p.itemOf(s);
            if (item < hyphenOf_.length)
                continue; // (segments come in item order)
            const info = &p.itemInfo[item];
            while (hyphenOf_.length < item)
                hyphenOf_ ~= uint[2].init;
            const from = cast(uint) hyphen_.length;
            const id = info.font.stack.faces[info.hyphenFace];
            const scale = engine.scale(id, info.font.size);
            engine.face(id).glyphs("-", false, (in ClusterGlyph g) { hyphen_ ~= measured(g.cluster, scale, g); });
            const uint[2] range = [from, cast(uint) hyphen_.length];
            hyphenOf_ ~= range;
        }
    }

    @safe pure nothrow @nogc:

    /// Whether these are the glyphs of `p` as it is prepared now.
    bool of(ref const Prepared p) const => revision_ != 0 && revision_ == p.revision;

    /// Every glyph of the text, by source byte; a cluster's own in the
    /// order the shaper gave them.
    const(MeasuredGlyph)[] all() const return => text_[];

    /// The glyphs whose source starts in `[from, to)`.
    const(MeasuredGlyph)[] between(uint from, uint to) const return
        => text_[][lowerBound(from) .. lowerBound(to)];

    /// The glyphs of the hyphen a line shows when it breaks at a soft
    /// hyphen of item `item`.
    const(MeasuredGlyph)[] hyphen(size_t item) const return
        => item < hyphenOf_.length ? hyphen_[][hyphenOf_[item][0] .. hyphenOf_[item][1]] : null;

    /// Bytes of storage held.
    size_t bytes() const
        => (text_.capacity + hyphen_.capacity) * MeasuredGlyph.sizeof + hyphenOf_.capacity * (uint[2]).sizeof;

    /// Forgets the paragraph, keeping the storage.
    void clear()
    {
        text_.clear(releaseStorage: false);
        hyphen_.clear(releaseStorage: false);
        hyphenOf_.clear(releaseStorage: false);
        revision_ = 0;
    }

    private size_t lowerBound(uint at) const
    {
        const g = text_[];
        size_t lo, hi = g.length;
        while (lo < hi)
        {
            const mid = lo + (hi - lo) / 2;
            if (g[mid].at < at)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo;
    }

    private void take(uint at, FaceId, float scale, in ClusterGlyph g)
    {
        text_ ~= measured(at, scale, g);
    }

    // By source byte, stably. Measurement goes through the text in order, so
    // only a right-to-left shaping call's glyphs (at most
    // `maxClusterGlyphs`) are out of place: an insertion sort is linear.
    private void order()
    {
        auto g = text_[];
        foreach (i; 1 .. g.length)
        {
            if (g[i - 1].at <= g[i].at)
                continue;
            const moved = g[i];
            size_t j = i;
            for (; j && g[j - 1].at > moved.at; --j)
                g[j] = g[j - 1];
            g[j] = moved;
        }
    }
}

private MeasuredGlyph measured(uint at, float scale, in ClusterGlyph g) @safe pure nothrow @nogc
    => MeasuredGlyph(at, g.glyph, cast(float) (g.advance * scale), cast(float) (g.xOffset * scale),
        cast(float) (g.yOffset * scale));

/**
Calls `onGlyph(PlacedGlyph)` for each glyph of `run`, a run `lineRuns` reports
for a line of `p`, left to right. White space and boxes have none.

They advance as far as the run is wide, except for a space separator (U+3000)
hanging at the line's end, which takes only the room layout gives it.
*/
void placedGlyphs(alias onGlyph)(ref const ParagraphGlyphs glyphs, ref const Prepared p, LineRun run)
in (glyphs.of(p), "the glyphs of another paragraph, or of an earlier preparation")
{
    if (run.box || run.face == noFace || !run.text.length)
        return;
    const spacing = p.itemInfo[run.item].font.letterSpacing;
    const own = run.hyphen ? glyphs.hyphen(run.item)
        : glyphs.between(run.start, cast(uint) (run.start + run.text.length));
    const base = run.hyphen ? 0 : run.start;

    // A cluster's glyphs, `own[a .. b]`, whose source ends at byte `end`.
    float pen = run.x;
    void cluster(size_t a, size_t b, size_t end)
    {
        float gap = 0;
        if (spacing != 0)
            foreach (_; byGraphemeCluster(run.text[own[a].at - base .. end - base]))
                gap += spacing;
        // Letter spacing follows its cluster in reading order.
        if (run.rtl)
            pen += gap;
        foreach (ref g; own[a .. b])
        {
            onGlyph(PlacedGlyph(g.glyph, pen + g.xOffset, g.yOffset, run.hyphen ? run.start : g.at));
            pen += g.advance;
        }
        if (!run.rtl)
            pen += gap;
    }

    const last = base + run.text.length;
    if (!run.rtl)
        for (size_t a, b; a < own.length; a = b)
        {
            for (b = a + 1; b < own.length && own[b].at == own[a].at; ++b) {}
            cluster(a, b, b < own.length ? own[b].at : last);
        }
    else
        for (size_t b = own.length, a; b; b = a)
        {
            for (a = b - 1; a && own[a - 1].at == own[b - 1].at; --a) {}
            cluster(a, b, b < own.length ? own[b].at : last);
        }
}

version (unittest)
{
    import sparkles.text_layout.font : fixedSetup;
    import sparkles.text_layout.layout : Cursor, LineRange, nextLine;
    import sparkles.text_layout.paint : lineRuns, PaintOptions;
}

/// A line's glyphs at their places, the hyphen of a soft-hyphen break among
/// them.
@("text_layout.glyphs.placedGlyphs")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px a scalar
    Prepared p;
    ParagraphGlyphs g;
    assert(g.prepare(e, p, "a bc\u00ADde", f).hasValue && g.of(p));
    LineRange line;
    assert(nextLine(p, 26, Cursor.init, line) && line.hyphenated);
    dchar[8] shown;
    float[8] xs;
    size_t n;
    cast(void) lineRuns!((LineRun r) {
        placedGlyphs!((PlacedGlyph q) { shown[n] = q.glyph; xs[n++] = q.x; })(g, p, r);
    })(p, line);
    assert(shown[0 .. n] == "abc-"d);
    assert(xs[0 .. 4] == [0, 10, 15, 20]);
}

@("text_layout.glyphs.rightToLeftWithSpacing")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    f.letterSpacing = 2;
    Prepared p;
    ParagraphGlyphs g;
    // Three Hebrew letters: the last read is drawn first, each letter's
    // spacing on its left, where the next one is read.
    assert(g.prepare(e, p, "אבג", f).hasValue);
    LineRange line;
    assert(nextLine(p, 100, Cursor.init, line) && line.width == 21);
    uint[3] at;
    float[3] xs;
    size_t n;
    cast(void) lineRuns!((LineRun r) {
        placedGlyphs!((PlacedGlyph q) { at[n] = q.at; xs[n++] = q.x; })(g, p, r);
    })(p, line);
    assert(at == [4, 2, 0] && xs == [2, 9, 16]);
}

/// Glyphs belong to one preparation of one paragraph.
@("text_layout.glyphs.of")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p, q;
    ParagraphGlyphs g;
    assert(!g.of(p));
    assert(g.prepare(e, p, "one", f).hasValue && g.of(p) && !g.of(q));
    assert(e.glyphCapture is null);
    import sparkles.text_layout.prepare : prepare;

    assert(prepare(e, p, "two", f).hasValue && !g.of(p));
}
