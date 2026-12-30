/**
A paragraph's lines committed, and cut into the parts pages show.

A $(LREF Composition) keeps the lines a host chose for one prepared paragraph
(filled line by line, or taken from the optimal breaker) under an identity.
$(LREF Composition.fragment) hands out runs of whole lines, each with the
$(LREF FragmentToken) the next page continues from. A page edge starts no
paragraph: a fragment's lines keep the bidi levels, hyphens and positions they
had, and no text is shaped again.

$(LREF Composition.recompose) is the other request: the lines before a token
stay, and those after it are filled again, at new widths, from the paragraph
as it was prepared.

Tokens name the composition they came from. One of another composition, or of
the paragraph prepared again, fails with `staleToken`. Which lines may be
parted (widows, orphans, keeps, footnotes) is the host's to decide.
*/
module sparkles.text_layout.fragments;

import sparkles.text_layout.alternatives : costPolicy;
import sparkles.text_layout.errors : LayoutErrorKind, LayoutResult, layoutErr, layoutOk;
import sparkles.text_layout.justify : JustifyOptions, OptimalLine;
import sparkles.text_layout.layout : Cursor, LineRange, nextLine;
import sparkles.text_layout.prepare : Prepared, SegmentKind;
import sparkles.text_layout.run_cache : Vec;

/// Where a composition continues: before one of its lines, or at its end.
struct FragmentToken
{
    /// The paragraph's `Prepared.revision`.
    ulong paragraph;
    /// The composition's `identity`, which covers its geometry and policy.
    ulong composition;
    /// The line to continue with.
    uint line;
}

/// Whole lines of a composition.
struct Fragment
{
    /// The lines.
    const(LineRange)[] lines;
    /// The first one's index in the composition.
    uint firstLine;
    /// How far down the paragraph the first line starts, and the lines'
    /// height together, in pixels.
    float blockStart = 0, blockExtent = 0;
    /// The prepared text the lines consume, spaces and soft hyphens at their
    /// ends included: fragments in order cover the text without a gap.
    uint sourceStart, sourceEnd;
    /// It holds the paragraph's first line; its last.
    bool startsParagraph, endsParagraph;
    /// Where the next fragment starts.
    FragmentToken next;
}

/// A paragraph's committed lines. Move-only; composing again reuses the storage.
struct Composition
{
    private Vec!LineRange lines_;
    private float lineHeight_ = 0;
    private ulong paragraph_, geometry_, policy_, identity_;
    private uint textLength_;
    private Vec!uint sourceEnd_; // per line: the end of the text it consumes

    @disable this(this);

    @safe nothrow @nogc:

    /**
    Fills `p`'s lines one at a time, each as wide as `widths` says, the last
    width repeating. `geometry` names the widths.
    */
    LayoutResult!size_t fill(ref const Prepared p, scope const(float)[] widths, float lineHeight,
        ulong geometry = 0)
    {
        const domain = check(widths, lineHeight);
        if (domain.hasError)
            return domain;
        lines_.clear(releaseStorage: false);
        extend(p, Cursor.init, widths);
        seal(p, lineHeight, geometry, 0);
        return layoutOk(lines_.length);
    }

    /// Takes the lines the optimal breaker set `p` in, at `cost`.
    LayoutResult!size_t take(ref const Prepared p, scope const(OptimalLine)[] lines, float lineHeight,
        ulong geometry = 0, in JustifyOptions cost = JustifyOptions.init)
    {
        // The lines must cover the paragraph, in order.
        Cursor at;
        foreach (i, ref const l; lines)
        {
            if (l.range.start < at || l.range.end <= l.range.start || l.range.end.segment > p.length
                || !onlySpaces(p, at, l.range.start))
                return layoutErr!size_t(LayoutErrorKind.invalidArgument, i);
            at = l.range.end;
        }
        if (at != Cursor(cast(uint) p.length, 0) || !(lineHeight >= 0 && lineHeight < float.infinity))
            return layoutErr!size_t(LayoutErrorKind.invalidArgument, lines.length);
        lines_.clear(releaseStorage: false);
        foreach (ref const l; lines)
            lines_ ~= l.range;
        seal(p, lineHeight, geometry, costPolicy(cost));
        return layoutOk(lines_.length);
    }

    /**
    Fills the lines from `from` on again, at `widths` (the first is the line
    `from` names), keeping those before it. Tokens of the composition as it
    was are stale afterwards.

    The lines after `from` are found from the paragraph's own break
    opportunities, not from the ones shown before; the lines kept are not
    weighed again, so what the optimal breaker set continues line by line.
    */
    LayoutResult!size_t recompose(ref const Prepared p, FragmentToken from, scope const(float)[] widths,
        ulong geometry)
    {
        if (!holds(from) || p.revision != paragraph_)
            return layoutErr!size_t(LayoutErrorKind.staleToken, from.line);
        const domain = check(widths, lineHeight_);
        if (domain.hasError)
            return domain;
        const at = from.line ? lines_[from.line - 1].end : Cursor.init;
        lines_.length = from.line;
        extend(p, at, widths);
        // The kept lines were set in the geometry before: the identity covers both.
        seal(p, lineHeight_, geometry, policy_);
        return layoutOk(lines_.length);
    }

    // Whether a line may start at `to` after one that ends at `from`: what
    // lies between them is white space a wrap leaves out.
    private static bool onlySpaces(ref const Prepared p, Cursor from, Cursor to) pure
    {
        if (from == to)
            return true;
        if (from.cluster || to.cluster)
            return false;
        foreach (k; from.segment .. to.segment)
            if (p.kinds[k] != SegmentKind.space)
                return false;
        return true;
    }

    private static LayoutResult!size_t check(scope const(float)[] widths, float lineHeight) pure
    {
        if (!widths.length || !(lineHeight >= 0 && lineHeight < float.infinity))
            return layoutErr!size_t(LayoutErrorKind.invalidArgument);
        foreach (i, w; widths)
            if (!(w >= 0 && w < float.infinity))
                return layoutErr!size_t(LayoutErrorKind.invalidArgument, i);
        return layoutOk!size_t(0);
    }

    private void extend(ref const Prepared p, Cursor at, scope const(float)[] widths)
    {
        LineRange line;
        for (size_t i; nextLine(p, widths[i < widths.length ? i : $ - 1], at, line); ++i)
        {
            lines_ ~= line;
            at = line.end;
        }
    }

    private void seal(ref const Prepared p, float lineHeight, ulong geometry, ulong policy)
    {
        lineHeight_ = lineHeight;
        paragraph_ = p.revision;
        geometry_ = geometry;
        policy_ = policy;
        textLength_ = cast(uint) p.text.length;
        sourceEnd_.clear(releaseStorage: false);
        ulong h = 0xcbf2_9ce4_8422_2325;
        void mix(ulong v) { h = (h ^ v) * 0x100_0000_01b3; h ^= h >> 29; }
        mix(paragraph_);
        mix(geometry);
        mix(policy);
        mix(() @trusted { return *cast(const(uint)*) &lineHeight; }());
        foreach (i; 0 .. lines_.length)
        {
            const l = lines_[i];
            mix(ulong(l.start.segment) << 32 | l.start.cluster);
            mix(ulong(l.end.segment) << 32 | l.end.cluster);
            sourceEnd_ ~= l.end.segment >= p.length || i + 1 == lines_.length ? textLength_
                : l.end.cluster ? p.clusterStart(l.end.segment, l.end.cluster) : p.starts[l.end.segment];
        }
        identity_ = h ? h : 1; // 0 is no composition
    }

    pure:

    /// The lines.
    const(LineRange)[] lines() const return => lines_[];
    /// Which lines these are, of which paragraph, in which geometry and
    /// policy: equal for equal ones, 0 before anything is composed.
    ulong identity() const => identity_;
    /// The host's name for the widths.
    ulong geometry() const => geometry_;
    /// The breaker's `costPolicy`; 0 for lines filled one at a time.
    ulong policy() const => policy_;
    /// Every line's height, in pixels.
    float lineHeight() const => lineHeight_;
    /// The lines' heights together, in pixels.
    float blockExtent() const => lines_.length * lineHeight_;

    /// The token of the first line.
    FragmentToken begin() const => FragmentToken(paragraph_, identity_, 0);

    /// Whether `t` came from this composition.
    bool holds(FragmentToken t) const
        => identity_ != 0 && t.paragraph == paragraph_ && t.composition == identity_ && t.line <= lines_.length;

    /**
    The token of the line that starts at `at` (or whose predecessor ends
    there). Anywhere inside a line fails with `notLineBoundary`.
    */
    LayoutResult!FragmentToken tokenAt(Cursor at) const
    {
        size_t lo, hi = lines_.length;
        while (lo < hi) // the first line that starts at or after `at`
        {
            const mid = lo + (hi - lo) / 2;
            if (lines_[mid].start < at)
                lo = mid + 1;
            else
                hi = mid;
        }
        const starts = lo < lines_.length && lines_[lo].start == at;
        // Between an end and the next start lie only the spaces that hang.
        const between = lo == lines_.length ? lo && lines_[lo - 1].end == at
            : lo ? lines_[lo - 1].end <= at : at == Cursor.init;
        if (identity_ != 0 && (starts || between))
            return layoutOk(FragmentToken(paragraph_, identity_, cast(uint) lo));
        return layoutErr!FragmentToken(LayoutErrorKind.notLineBoundary, at.segment);
    }

    /**
    `count` lines from `from` (fewer at the end). Fails with `staleToken`
    for a token this composition did not give.
    */
    LayoutResult!Fragment fragment(FragmentToken from, size_t count = size_t.max) const return
    {
        if (!holds(from))
            return layoutErr!Fragment(LayoutErrorKind.staleToken, from.line);
        const left = lines_.length - from.line;
        const to = cast(uint) (from.line + (count < left ? count : left));
        Fragment f;
        f.lines = lines_[][from.line .. to];
        f.firstLine = from.line;
        f.blockStart = from.line * lineHeight_;
        f.blockExtent = f.lines.length * lineHeight_;
        f.sourceStart = from.line ? sourceEnd_[from.line - 1] : 0;
        f.sourceEnd = to ? sourceEnd_[to - 1] : 0;
        f.startsParagraph = from.line == 0;
        f.endsParagraph = to == lines_.length;
        f.next = FragmentToken(paragraph_, identity_, to);
        return layoutOk(f);
    }
}

/// A paragraph over two pages.
@("text_layout.fragments.twoPages")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.font : fixedSetup, Font, TextEngine;
    import sparkles.text_layout.layout : lineText;
    import sparkles.text_layout.prepare : prepare;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px a scalar
    Prepared p;
    assert(prepare(e, p, "aa bb cc dd ee", f).hasValue);
    Composition c;
    const float[1] widths = [25];
    assert(c.fill(p, widths[], 10).value == 3);
    const first = c.fragment(c.begin, 2).value;
    assert(first.lines.length == 2 && first.blockExtent == 20 && !first.endsParagraph);
    const rest = c.fragment(first.next).value;
    assert(rest.endsParagraph && rest.blockStart == 20 && lineText(p, rest.lines[0]) == "ee");
    assert(first.sourceEnd == rest.sourceStart && rest.sourceEnd == p.text.length);
}
