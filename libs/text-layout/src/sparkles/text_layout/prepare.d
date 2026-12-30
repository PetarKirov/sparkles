/**
Paragraph preparation: the one-time pass that later layouts only do
arithmetic over.

`prepare` (one font) and `prepareInline` (styled items and fixed-width
boxes laid out as one paragraph) normalize white space as CSS `white-space:
normal` or `pre-wrap` does, find the line-break opportunities of UAX #14
(base's `lineOpportunities`), cut the text into $(I segments) — the units a
line is filled with — and measure each in its font. A segment holding
several grapheme clusters keeps each cluster's cumulative advance, so a word
wider than its line breaks between clusters (`overflow-wrap: break-word`)
without being measured again. Each segment is drawn as $(I pieces): maximal
runs in one face of the font's fallback stack and at one bidi embedding
level, the level resolved by UAX #9 (base's `resolveBidiParagraph`) whenever
the text holds right-to-left scalars.

The result lands in parallel arrays of a caller-owned $(LREF Prepared),
which keeps its storage between calls: re-preparing an edited paragraph into
the same value allocates nothing once its arrays are large enough. A failed
call leaves `dst` empty, never partly filled. Everything is `nothrow @nogc`.
*/
module sparkles.text_layout.prepare;

import core.atomic : atomicOp;
import core.bitop : bsf;
import core.stdc.string : memcpy;
import std.math.rounding : floor;
import std.meta : AliasSeq;

import sparkles.base.text.bidi : BidiDirection, bidiRemovedLevel, BidiWorkspace, resolveBidiParagraph;
import sparkles.base.text.grapheme : byGraphemeCluster, graphemeClusterStarts;
import sparkles.base.text.line_break : lineOpportunities;
import sparkles.base.text.unicode_algorithm : UnicodeBoundaryKind, UnicodeStatus;
import sparkles.base.text.unicode_tables : BidiClass, bidiClass, GeneralCategory, generalCategory, LineBreakClass,
    lineBreakClass, Script, script;
import sparkles.base.text.utf : decodePrefix, decodeToken, UtfMode, UtfReason, UtfStatus, UtfToken, UtfTokenKind;

import sparkles.font.cluster_shaping : ClusterGlyph;

import sparkles.text_layout.errors : LayoutErrorKind, LayoutResult, layoutErr, layoutOk;
import sparkles.text_layout.font : ClusterSlot, FaceId, FaceRole, Font, HyphenationId, ignorable, scriptGroup,
    TextEngine, WordListId;
import sparkles.text_layout.hyphenate : hyphenateWords;
import sparkles.text_layout.run_cache : ClusterFlag, RunOutcome, Vec;
import sparkles.text_layout.tailoring : breakAnywhere, LineBreak, loosenPairs, substituteIdeographs;
import sparkles.text_layout.word_list : breakWords;

/// CSS `white-space`, as far as paragraph layout needs it.
enum WhiteSpace : ubyte
{
    /// Runs of spaces, tabs and newlines collapse to one space.
    normal,
    /// Spaces, tabs and newlines are kept: newlines break, tabs advance to stops.
    preWrap,
    /// Runs of spaces and tabs collapse to one space, none beside a newline,
    /// and newlines break.
    preLine,
}

/// CSS `word-break`.
enum WordBreak : ubyte
{
    normal,
    /// No break between letters (ideographs included); only at spaces and
    /// punctuation, and between the words of `PrepareOptions.words`.
    keepAll,
}

/// Paragraph-wide options.
struct PrepareOptions
{
    WhiteSpace whiteSpace;
    WordBreak wordBreak;
    /// The paragraph direction; `automatic` takes it from the first strong scalar.
    BidiDirection direction = BidiDirection.automatic;
    /// Tab stops every `tabSize` spaces of the first item's font (`pre-wrap`):
    /// a finite number, not negative (0: a tab takes no room).
    float tabSize = 8;
    /**
    Resolve UAX #9 levels, so `lineRuns` puts mixed-direction lines in
    visual order and each run is measured shaped in its resolved direction.
    A caller that only measures (counts lines, sizes boxes) can turn it
    off, skipping the resolution: every piece is then level 0, and every
    run is measured shaped left to right. Widths, and so breaks, then
    differ from a resolved paragraph's wherever a run's shaping depends on
    its direction: a bracket in a right-to-left run is measured as itself,
    not as the mirrored glyph drawn, and a face whose glyphs or kerning
    differ by direction gives other advances. A paragraph not asked to be
    right to left, holding no right-to-left scalar, is unaffected.
    */
    bool resolveBidi = true;
    /// How strictly lines keep to East Asian line-break rules (CSS `line-break`).
    LineBreak lineBreak;
    /// The text is Chinese or Japanese: what `LineBreak.normal` and `loose`
    /// allow in those languages alone.
    bool chineseOrJapanese;
    /// The words of the scripts written without spaces (Thai, Lao, Khmer,
    /// Myanmar), which lines break between; none: they break only where a
    /// word too long for a line does.
    WordListId words;
    /// The patterns words are hyphenated by (CSS `hyphens: auto`); none: a
    /// word breaks only at its soft hyphens.
    HyphenationId hyphenation;
}

/**
One item of an inline paragraph: text in a font, or, with `box` set, an
object `boxWidth` pixels wide (an image, a custom emoji, a formula).
*/
struct InlineItem
{
    const(char)[] text;
    Font font;
    /**
    Laid out whole, as CSS `display: inline-block`: no break inside; a
    line may break on either side. A forced break inside it (a `pre-wrap`
    newline, a vertical tab, U+0085, U+2028, U+2029, U+001C to U+001E)
    still ends its line, whether or not bidi levels are resolved: each ends
    a paragraph, which no line spans. It is a `hardBreak` segment of its
    own, taking no room and showing nothing, and the item is laid out whole
    between its forced breaks.
    */
    bool atomic;
    /// Padding and borders around the item, charged on every line the item
    /// reaches (`box-decoration-break: clone`).
    float extraWidth = 0;
    /// An object rather than text.
    bool box;
    /// The object's width (its margin box), for a `box` item.
    float boxWidth = 0;
    /// No line breaks inside it but where a forced break stands, nor between
    /// it and an item beside it held together too (CSS `white-space: nowrap`).
    /// Its white space and the breaks at its edges are the text's own, which
    /// `atomic` changes. One too long for a line is split as a long word is.
    bool nowrap;
    /// The patterns this item's words are hyphenated by, its language
    /// differing from the paragraph's: `PrepareOptions.hyphenation` when
    /// unset, none when `HyphenationId.off`. Words are hyphenated in neither
    /// an `atomic` nor a `nowrap` item, nor one that goes on in another item.
    HyphenationId hyphenation;

    @safe pure nothrow @nogc:

    /// A text item.
    static InlineItem of(const(char)[] text, Font font, bool atomic = false, float extraWidth = 0)
        => InlineItem(text, font, atomic, extraWidth);

    /// An object `width` pixels wide; `font` sets the spaces around it.
    static InlineItem object(float width, Font font)
        => InlineItem(null, font, true, 0, true, width);
}

/// What a segment is, which decides how a line treats it.
enum SegmentKind : ubyte
{
    text,
    /// A collapsible space: hangs past the end of a line, dropped at a line's start.
    space,
    /// A `pre-wrap` space run: kept, but hangs where the line wraps.
    preservedSpace,
    /// A `pre-wrap` tab: advances to the next tab stop.
    tab,
    /// U+00AD, or, of no bytes, a place the paragraph's patterns let a word
    /// break: invisible, unless a line breaks after it, then a hyphen.
    softHyphen,
    /// U+200B: invisible, a break opportunity.
    zeroWidthBreak,
    /// A forced break, which ends its line and shows nothing: a `pre-wrap`
    /// newline, or in either mode a vertical tab, U+0085, U+2028, U+2029 or
    /// a bidi paragraph separator, U+001C to U+001E.
    hardBreak,
    /// An inline object.
    box,
}

/// Bits of `Prepared.flags`.
enum SegmentFlag : ubyte
{
    /// A line may end after this segment.
    breakAfter = 1,
    /// A line must end after this segment.
    mandatory = 2,
    /// The segment holds more than one grapheme cluster, and may be split between them.
    splittable = 4,
    /// The segment is drawn as one piece spanning all of it, kept as its face
    /// and level only (most segments are: a word in one face, or a space).
    onePiece = 8,
    /// A splittable segment some cluster of which moves the pen back (letter
    /// spacing tighter than the glyphs, or a negative advance the face
    /// supplies): a longer prefix of it can be narrower than a shorter one.
    pullsBack = 16,
    /// A text segment of U+3000 IDEOGRAPHIC SPACE or another space separator a
    /// line may break after: at a line's end it hangs (CSS Text 3 §4.1.3),
    /// as a `pre-wrap` space does; anywhere else it is shown.
    hangs = 32,
    /// A text segment that shows nothing: every scalar in it is one shaping
    /// hides (a bidi control, a joiner, a variation selector). It may
    /// advance (letter spacing, a face that gives it a width), but a line
    /// holding nothing else would show nothing.
    hidden = 64,
}

/// Where a piece draws nothing (white space, controls).
enum ubyte noFace = ubyte.max;

/// A run inside a segment in one face and at one bidi level.
struct Piece
{
    /// Byte range in `Prepared.text`.
    uint start, end;
    /// The piece's first grapheme cluster within its segment.
    uint firstCluster;
    /// Offset from the segment's start, and advance, in pixels.
    float x = 0, width = 0;
    /// Position in the item font's stack; `noFace` for white space and boxes.
    ubyte face = noFace;
    /// UAX #9 embedding level.
    ubyte level;
}

/// What a paragraph knows about one of its items.
struct ItemInfo
{
    Font font;
    /// Padding charged on each line the item reaches.
    float extraWidth = 0;
    /// The item's byte range in `Prepared.text`.
    uint start, end;
    /// The advances of a hyphen and of a space in the item's font.
    float hyphenWidth = 0, spaceWidth = 0;
    bool box, atomic;
    /// Position in the item font's stack of the face the hyphen is measured,
    /// and so drawn, in.
    ubyte hyphenFace;
    // The length of the text it was given.
    package uint sourceLength;
}

// Bytes of `Prepared.text` from `at` on that stand for the bytes of their
// item's own text from `source` on, one for one, up to the next run.
package struct SourceRun
{
    uint at, source;
}

/**
A prepared paragraph: parallel arrays layout walks without allocating.
Move-only; reuse one value across `prepare` calls to reuse its storage.

The arrays share one block, sized to what the paragraph holds: preparing
into a new value allocates once, and into a value whose block is large
enough, not at all.

The slices its accessors and `lineText` return are views into that
storage, bounded by the value's lifetime, and valid until it is next
prepared, cleared or compacted. `clear` keeps the storage, so a view kept
past it reads stale bytes, never freed ones. `compact` frees and moves it,
which no `@safe` code can rule out a view still pointing into, so it is
`@system`: its caller attests that no view is held.
*/
struct Prepared
{
    // Every array, each at an 8-byte aligned offset into `block_`, and the
    // views of them (`point` sets them; nothing else writes them).
    private Vec!ulong block_;
    package const(char)[] text_;
    package const(uint)[] starts_;
    package const(float)[] widths_;
    package const(SegmentKind)[] kinds_;
    package const(ubyte)[] flags_;
    package const(ushort)[] items_;
    package const(uint)[] clusterIndex_;
    package const(uint)[] clusterEnds_;
    package const(uint)[] endSegments_, endStarts_;
    package const(uint)[] pieceSegments_, pieceStarts_;
    package const(float)[] clusterAdvances_;
    package const(ulong)[] joined_, seams_;
    package const(Piece)[] pieces_;
    package const(ubyte)[] segFaces_, segLevels_;
    package const(ItemInfo)[] itemInfo_;
    package const(uint)[] levelSegments_;
    package const(ubyte)[] levelChanges_;
    package const(Chunk)[] chunks_;
    package const(uint)[] chunkSegment_;
    package const(uint)[] chunkOf_;
    package const(SourceRun)[] sourceRuns_;
    package float tabStop_ = 0;
    package float tabMinAdvance_ = 0;
    package ubyte baseLevel_;
    package bool hasBidi_;
    package bool multiItem_;
    // Some chunk cannot start a line as a chunk: it starts with a collapsible
    // space (after an atomic item), which never starts a line, or shows
    // nothing (a zero-width space), which ends none.
    package bool irregularChunks_;
    package bool unshaped_;
    package PrepareOptions options_;
    package ulong revision_;
    // The widest unbreakable run (CSS min-content), found while preparing.
    package float minContent_ = 0;

    @disable this(this);

    // Points every view at its column: `offsets[c]` bytes into `block_`,
    // `lengths[c]` elements long.
    private void point(in ColumnOffsets offsets, in size_t[columnCount] lengths) @safe pure nothrow @nogc
    {
        auto raw = (() @trusted => cast(const(ubyte)[]) block_[])();
        static foreach (i, name; columnNames)
        {{
            const bytes = raw[offsets[i] .. offsets[i] + lengths[i] * ColumnTypes[i].sizeof];
            // The views live as long as the block they point into, which
            // this value owns: only `point` (after every change to the
            // block) and `clear` write them.
            () @trusted { mixin(name, "_ = cast(const(ColumnTypes[i])[]) bytes;"); }();
        }}
    }

    // Where each view starts in `block_` (bytes) and its length.
    private void where(out ColumnOffsets offsets, out size_t[columnCount] lengths) const @safe pure nothrow @nogc
    {
        const base = (() @trusted => cast(size_t) block_[].ptr)();
        static foreach (i, name; columnNames)
        {{
            const view = mixin(name, "_");
            lengths[i] = view.length;
            offsets[i] = view.length ? (() @trusted => cast(size_t) view.ptr)() - base : 0;
        }}
    }

    @safe pure nothrow @nogc:

    /// The normalized text; every byte range below is into it.
    const(char)[] text() const return => text_;

    /**
    The bytes of the text item `item` was given (`InlineItem.text`) that the
    bytes `from .. to` of `text` show, a part of that item's: white space that
    collapsed into one space is not in it past its first byte.
    */
    uint[2] sourceOf(size_t item, uint from, uint to) const
    in (item < itemInfo_.length && itemInfo_[item].start <= from && from <= to && to <= itemInfo_[item].end)
    {
        uint at(uint byte_)
        {
            // The last run that starts at or before it: an empty item's
            // starts where the next one's does.
            size_t lo = 0, hi = sourceRuns_.length;
            while (lo < hi)
            {
                const mid = (lo + hi) / 2;
                if (sourceRuns_[mid].at <= byte_)
                    lo = mid + 1;
                else
                    hi = mid;
            }
            return lo && sourceRuns_[lo - 1].at >= itemInfo_[item].start
                ? sourceRuns_[lo - 1].source + (byte_ - sourceRuns_[lo - 1].at) : 0;
        }
        // A scalar cut off at the item's end shows as U+FFFD, which is longer.
        uint within(uint byte_)
            => byte_ < itemInfo_[item].sourceLength ? byte_ : itemInfo_[item].sourceLength;
        if (from < to)
            return [within(at(from)), within(at(to - 1) + 1)];
        if (from < itemInfo_[item].end)
            return [within(at(from)), within(at(from))];
        const end = from > itemInfo_[item].start ? within(at(from - 1) + 1) : 0;
        return [end, end];
    }
    /// Segment count.
    size_t length() const => widths_.length;
    /// Per segment: start byte; one more entry for the text's end.
    const(uint)[] starts() const return => starts_;
    /// Per segment: advance in pixels (tabs, breaks and soft hyphens: 0).
    const(float)[] widths() const return => widths_;
    /// Per segment: what it is.
    const(SegmentKind)[] kinds() const return => kinds_;
    /// Per segment: `SegmentFlag` bits.
    const(ubyte)[] flags() const return => flags_;
    /// Per item: its font, padding and range.
    const(ItemInfo)[] itemInfo() const return => itemInfo_;
    /// The paragraph's base level: 0 left-to-right, 1 right-to-left. In
    /// `pre-wrap`, where each newline starts a bidi paragraph, the first's.
    ubyte baseLevel() const => baseLevel_;

    /// The base level of the bidi paragraph segment `i` is in: a `pre-wrap`
    /// newline ends one, and the next finds its own direction.
    ubyte baseLevelAt(size_t i) const
    {
        const levelSegments = levelSegments_;
        size_t lo = 0, hi = levelSegments.length;
        while (lo < hi)
        {
            const mid = (lo + hi) / 2;
            if (levelSegments[mid] <= i)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo ? levelChanges_[lo - 1] : baseLevel_;
    }
    /// Whether any piece is right-to-left.
    bool hasBidi() const => hasBidi_;
    /**
    Whether some grapheme cluster shapes to more glyphs than any shaping call
    takes (`maxClusterGlyphs`: a letter under dozens of marks), and so was
    measured at half an em: the one degradation preparation accepts rather
    than fails, reported here. A painter draws such a cluster unshaped (the
    Vulkan painter counts a `Degradation.unshapedCluster`). A shaping
    failure, by contrast, fails `prepare`.
    */
    bool unshaped() const => unshaped_;
    /// The options the paragraph was prepared with.
    PrepareOptions options() const => options_;
    /// The tab stop interval, in pixels.
    float tabStop() const => tabStop_;
    /// The least a tab advances: half a space of the first item's font, as
    /// Chromium and WebKit take it (CSS Text 3 §4.2, and Firefox, take
    /// 0.5ch); 0 when tabs take no room.
    float tabMinAdvance() const => tabMinAdvance_;

    /**
    Where a tab whose pen is at `x` ends: the first tab stop past `x` (a stop
    less than 1/128 px ahead counts as reached), or the one after it when
    that one is less than `tabMinAdvance` ahead (by more than 1/128 px), or `x`
    when tabs take no room. Layout, `naturalWidth` and `lineRuns` all place
    tabs by it. The stop's index is a `double`, never narrowed: a tiny
    interval has stops past any integer's range.
    */
    float tabEnd(float x) const
    {
        const stop = tabStop_;
        if (!(stop > 0))
            return x;
        double end = (floor((double(x) + 1.0 / 128) / stop) + 1) * stop;
        // Within 1/128 px of the minimum counts as reaching it, as for the
        // stop itself: the pen sums to `x` in another order in `lineRuns`
        // than in layout, and must not pick another stop by rounding.
        if (end - x < tabMinAdvance_ - 1.0 / 128)
            end += stop;
        return cast(float) end;
    }

    /// Segment `i`'s text.
    const(char)[] segmentText(size_t i) const return => text_[starts_[i] .. starts_[i + 1]];
    /// The item segment `i` belongs to.
    size_t itemOf(size_t i) const => multiItem_ ? items_[i] : 0;
    /// How many pieces segment `i` is drawn as.
    size_t pieceCount(size_t i) const
    {
        if (flags_[i] & SegmentFlag.onePiece)
            return 1;
        const j = find(pieceSegments_, i);
        return j == size_t.max ? 0 : pieceStarts_[j + 1] - pieceStarts_[j];
    }

    /// Piece `k` of segment `i`, left to right in logical order.
    Piece piece(size_t i, size_t k) const
        => flags_[i] & SegmentFlag.onePiece
            ? Piece(starts_[i], starts_[i + 1], 0, 0, widths_[i], segFaces_[i], segLevels_[i])
            : pieces_[pieceStarts_[find(pieceSegments_, i)] + k];

    // Where `segment` is in a sparse index, or size_t.max.
    private static size_t find(const(uint)[] segments, size_t segment)
    {
        size_t lo = 0, hi = segments.length;
        while (lo < hi)
        {
            const mid = (lo + hi) / 2;
            if (segments[mid] < segment)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo < segments.length && segments[lo] == segment ? lo : size_t.max;
    }

    /// Grapheme clusters in segment `i`.
    uint clusterCount(size_t i) const
    {
        const clusterIndex = clusterIndex_;
        const n = clusterIndex[i + 1] - clusterIndex[i];
        return n ? n : 1;
    }

    /// The advance of segment `i`'s first `k` clusters, in pixels.
    float clusterPrefix(size_t i, uint k) const
    {
        if (k == 0)
            return 0;
        const clusterIndex = clusterIndex_;
        const first = clusterIndex[i];
        const n = clusterIndex[i + 1] - first;
        if (n == 0 || k >= n)
            return widths_[i];
        return clusterAdvances_[first + k - 1];
    }

    /**
    Whether a line may end between segment `i`'s clusters `k - 1` and `k`
    and its two sides be drawn as measured: true unless shaping joins the
    clusters (kerning, a ligature, cursive joining), when each side shaped
    alone would be another width. Always true at the segment's edges.
    */
    bool clusterBreakSafe(size_t i, uint k) const
    {
        const joined = joined_;
        if (!joined.length || k == 0)
            return true;
        const clusterIndex = clusterIndex_;
        const first = clusterIndex[i];
        if (k >= clusterIndex[i + 1] - first)
            return true;
        const g = first + k - 1;
        return g / 64 >= joined.length || !((joined[g / 64] >> (g % 64)) & 1);
    }

    /**
    The first cluster `k` of segment `i`, `from < k < to`, that measurement
    shaped in a call of its own from cluster `k - 1` (a call's cap, or the
    halves of a call whose glyphs overflowed it), or `to` when there is none.
    A run drawn across such a seam would be shaped as one call where it was
    measured as two, so `lineRuns` cuts runs at every one. A word at a time:
    no more than the clusters between `from` and the seam are looked at.
    */
    uint nextShapingSeam(size_t i, uint from, uint to) const
    in (from <= to)
    {
        const seams = seams_;
        if (!seams.length || to - from < 2)
            return to;
        const first = clusterIndex_[i];
        // The seam before cluster `k` is bit `first + k - 1`.
        size_t g = first + from;
        const end = first + to - 1;
        while (g < end && g / 64 < seams.length)
        {
            const word = seams[g / 64] >> (g % 64);
            if (word)
            {
                const at = g + bsf(word);
                return at < end ? cast(uint) (at - first + 1) : to;
            }
            g = (g / 64 + 1) * 64;
        }
        return to;
    }

    /// The byte where segment `i`'s cluster `k` starts.
    uint clusterStart(size_t i, uint k) const
    {
        if (k == 0)
            return starts_[i];
        const clusterIndex = clusterIndex_;
        const first = clusterIndex[i];
        const n = clusterIndex[i + 1] - first;
        if (n == 0 || k >= n)
            return starts_[i + 1];
        const j = find(endSegments_, i);
        return j == size_t.max ? starts_[i] + k : clusterEnds_[endStarts_[j] + k - 1];
    }

    /// Empties the paragraph, keeping its storage.
    void clear()
    {
        revision_ = 0;
        minContent_ = 0;
        tabStop_ = tabMinAdvance_ = 0;
        baseLevel_ = 0;
        hasBidi_ = multiItem_ = irregularChunks_ = unshaped_ = false;
        options_ = PrepareOptions.init;
        // `starts` and `clusterIndex` hold their end entry: 0.
        if (block_.length < 2)
            block_.length = 2;
        block_[0] = block_[1] = 0;
        ColumnOffsets offsets;
        size_t[columnCount] lengths;
        offsets[Column.clusterIndex] = 8;
        lengths[Column.starts] = lengths[Column.clusterIndex] = 1;
        point(offsets, lengths);
    }

    /// Bytes of storage the paragraph holds.
    size_t bytes() const => block_.capacity * ulong.sizeof;

    /**
    Gives back the storage the paragraph holds past what it uses (a block
    kept from a longer paragraph prepared into it before), at the cost of a
    reallocation: for a paragraph kept long after it was prepared, as every
    message of a long chat history is. Preparing into it again grows it as
    usual.

    `@system`: the block moves, and an empty one is freed, so every view
    taken from the paragraph dangles. Call it only while none is held.
    */
    void compact() @system
    {
        ColumnOffsets offsets;
        size_t[columnCount] lengths;
        where(offsets, lengths);
        size_t used;
        foreach (c; 0 .. columnCount)
            if (lengths[c])
                used = used > offsets[c] + lengths[c] * columnSizes[c] ? used
                    : offsets[c] + lengths[c] * columnSizes[c];
        block_.length = (used + 7) / 8;
        block_.shrinkToFit();
        point(offsets, lengths);
    }

    /**
    Names this value's content: every successful `prepare` gives it a
    revision no other preparation in the process has had, and `clear` sets it
    to 0, which names nothing. Equal nonzero revisions mean equal content, so
    work derived from a paragraph can be kept across calls by revision.
    */
    ulong revision() const => revision_;

    /// Whether lines can be filled chunk by chunk (see `Chunk`).
    bool chunked() const => chunks_.length != 0;

    /**
    The paragraph's min-content width (CSS Sizing 3 §5.1): its widest run
    between two break opportunities a line takes, as a line holding only
    that run reports it (where letter spacing pulls the pen back, the
    widest the pen reaches at a visible segment in it, which the line must
    fit). White space that hangs at a wrap does not count: collapsible
    spaces, `pre-wrap` spaces and tabs, and the glyph of a hanging space
    separator (U+3000 and its kind); an item's padding, a soft-hyphen
    break's hyphen and white space inside the run do. A segment that shows
    nothing (only scalars shaping hides) ends no line of its own: it is
    measured with the run after it, and after white space alone, with that
    white space, then shown. Found while preparing, so asking costs a load.
    Not `lineStats(p, 0).maxLineWidth`: at width 0 a word wider than its
    line breaks between clusters (`overflow-wrap: break-word`), which
    min-content does not consider.
    */
    float minContent() const => minContent_;

    // Marks the cluster `clusterAdvances_[g]` joined to the next, as a face
    // that kerns or ligates it would have (for tests: it copies the block).
    package void join(size_t g)
    {
        PreparedColumns b;
        static foreach (name; columnNames)
            mixin("b.", name, "_ ~= ", name, "_;");
        b.tabStop_ = tabStop_;
        b.tabMinAdvance_ = tabMinAdvance_;
        b.baseLevel_ = baseLevel_;
        b.hasBidi_ = hasBidi_;
        b.multiItem_ = multiItem_;
        b.irregularChunks_ = irregularChunks_;
        b.unshaped_ = unshaped_;
        b.options_ = options_;
        b.join(g);
        const taken = take(b);
        assert(taken, "the paragraph fit a block before");
    }

    // Forgets which segment starts which chunk, so lines take the general
    // path (the tests' comparison of the two).
    package void dropChunkIndex() { chunkOf_ = null; }

    // Takes what `b` built: every array copied into the one block, grown
    // (to exactly what it needs) only when too small. False, taking
    // nothing, when the block would be larger than an address space holds.
    package bool take(ref const PreparedColumns b)
    {
        ColumnOffsets offsets;
        size_t[columnCount] lengths;
        static foreach (i, name; columnNames)
            lengths[i] = mixin("b.", name, "_.length");
        const total = packColumns(lengths, offsets);
        if (total > size_t.max - 7)
            return false;
        const words = (cast(size_t) total + 7) / 8;
        if (block_.capacity < words)
        {
            // Give the old block back (without copying it), then size
            // the new one exactly.
            block_.clear();
            block_.shrinkToFit();
            block_.length = words;
            block_.shrinkToFit();
        }
        else if (block_.length < words)
            block_.length = words;
        auto raw = (() @trusted => cast(ubyte[]) block_[])();
        static foreach (i, name; columnNames)
        {{
            const from = (() @trusted => cast(const(ubyte)[]) mixin("b.", name, "_[]"))();
            auto to = raw[offsets[i] .. offsets[i] + from.length];
            // Disjoint (the builder's buffer and this block) and of equal
            // length: a plain copy, without the runtime's overlap check.
            if (from.length)
                () @trusted { memcpy(to.ptr, from.ptr, from.length); }();
        }}
        point(offsets, lengths);
        tabStop_ = b.tabStop_;
        tabMinAdvance_ = b.tabMinAdvance_;
        baseLevel_ = b.baseLevel_;
        hasBidi_ = b.hasBidi_;
        multiItem_ = b.multiItem_;
        irregularChunks_ = b.irregularChunks_;
        unshaped_ = b.unshaped_;
        options_ = b.options_;
        return true;
    }
}

// `Prepared`'s arrays, in the order its block holds them.
private enum Column : ubyte
{
    text, starts, widths, kinds, flags, items, clusterIndex, clusterEnds, endSegments, endStarts, pieceSegments,
    pieceStarts, clusterAdvances, joined, seams, pieces, segFaces, segLevels, itemInfo, levelSegments, levelChanges,
    chunks, chunkSegment, chunkOf, sourceRuns,
}

private enum columnCount = Column.max + 1;
private alias ColumnTypes = AliasSeq!(char, uint, float, SegmentKind, ubyte, ushort, uint, uint, uint, uint, uint,
    uint, float, ulong, ulong, Piece, ubyte, ubyte, ItemInfo, uint, ubyte, Chunk, uint, uint, SourceRun);
private alias columnNames = __traits(allMembers, Column);
private static immutable size_t[columnCount] columnSizes = () {
    size_t[columnCount] sizes;
    static foreach (i, T; ColumnTypes)
        sizes[i] = T.sizeof;
    return sizes;
}();

static assert(ColumnTypes.length == columnCount);

// Byte offsets into a block, which may be larger than 4 GiB.
private alias ColumnOffsets = size_t[columnCount];

// Lays out columns `lengths` elements long in one block, in `Column` order,
// each at an 8-byte aligned offset: each one's byte offset, and the block's
// size in bytes.
private ulong packColumns(in size_t[columnCount] lengths, out ColumnOffsets offsets) @safe pure nothrow @nogc
{
    ulong total;
    static foreach (i; 0 .. columnCount)
    {
        total = (total + 7) & ~ulong(7);
        offsets[i] = cast(size_t) total; // `total` fits while the block does
        total += ulong(lengths[i]) * columnSizes[i];
    }
    return total;
}

// A paragraph of 100 million "a "s is 200 million segments: its later
// columns start past 4 GiB, where a 32-bit offset wraps back into the
// earlier ones (and copying a column there overwrites them).
@("text_layout.prepare.packColumnsPast4GiB")
@safe pure nothrow @nogc unittest
{
    // (A 32-bit address space cannot hold the block: `take` refuses it.)
    static if (size_t.sizeof < 8)
        return;
    enum size_t segments = 200_000_000;
    size_t[columnCount] lengths;
    lengths[Column.text] = segments;
    lengths[Column.starts] = lengths[Column.clusterIndex] = segments + 1;
    lengths[Column.widths] = lengths[Column.kinds] = lengths[Column.flags] = segments;
    lengths[Column.segFaces] = lengths[Column.segLevels] = segments;
    lengths[Column.chunks] = lengths[Column.chunkOf] = segments / 2;
    lengths[Column.chunkSegment] = segments / 2 + 1;
    ColumnOffsets offsets;
    const total = packColumns(lengths, offsets);
    ulong end;
    foreach (i; 0 .. columnCount)
    {
        assert(offsets[i] >= end && offsets[i] % 8 == 0, "columns overlap");
        end = offsets[i] + ulong(lengths[i]) * columnSizes[i];
    }
    assert(total == end && total > uint.max);
}

/*
A paragraph as preparation builds it: `Prepared`'s arrays, each in a
buffer of its own, which `TextEngine` keeps from paragraph to paragraph so
building allocates nothing once they are large enough. `Prepared.take`
then copies them into the paragraph's one block.
*/
package struct PreparedColumns
{
    Vec!char text_;
    Vec!uint starts_;
    Vec!float widths_;
    Vec!SegmentKind kinds_;
    Vec!ubyte flags_;
    Vec!ushort items_;
    Vec!uint clusterIndex_;
    Vec!uint clusterEnds_; // only segments with a cluster of several bytes
    // Sparse indexes, sorted by segment: the segments whose cluster ends are
    // stored (`clusterEnds_` from `endStarts_[j]`), and those drawn as several
    // pieces (`pieces_[pieceStarts_[j] .. pieceStarts_[j + 1]]`). Everywhere
    // else a cluster is one byte, and a segment one piece or none.
    Vec!uint endSegments_, endStarts_;
    Vec!uint pieceSegments_, pieceStarts_;
    Vec!float clusterAdvances_;
    // A bit per `clusterAdvances_` entry, set for a cluster shaping joins to
    // the next (a kerned pair, a ligature), which a line never ends between;
    // empty while none is.
    Vec!ulong joined_;
    // A bit per `clusterAdvances_` entry, set for a cluster a shaping call
    // ended after within its piece (a call's cap, or the halves of a call
    // whose glyphs overflowed), where paint cuts runs; empty while none is.
    Vec!ulong seams_;
    Vec!Piece pieces_; // only segments without `onePiece`
    Vec!ubyte segFaces_, segLevels_; // per segment, for `onePiece`
    Vec!ItemInfo itemInfo_;
    // Where a pre-wrap paragraph's base level differs from the one before:
    // the segment it starts at, and its level (`baseLevel_` before the first).
    Vec!uint levelSegments_;
    Vec!ubyte levelChanges_;
    // The fast path's units: one per break opportunity, when every segment
    // is plain text, a collapsible space or a zero-width break (no padding,
    // hyphens, tabs or forced breaks). `chunkOf_[segment]` is the chunk a
    // segment starts, or `noChunk`.
    Vec!Chunk chunks_;
    Vec!uint chunkSegment_;
    Vec!uint chunkOf_;
    Vec!SourceRun sourceRuns_;
    float tabStop_ = 0;
    float tabMinAdvance_ = 0;
    ubyte baseLevel_;
    bool hasBidi_;
    bool multiItem_;
    bool irregularChunks_;
    bool unshaped_;
    PrepareOptions options_;

    @disable this(this);

    @safe pure nothrow @nogc:

    // Segment count.
    size_t length() const => widths_.length;

    // Marks the cluster `clusterAdvances_[g]` joined to the next.
    void join(size_t g) { setBit(joined_, g); }

    // Marks a shaping call's end after the cluster `clusterAdvances_[g]`.
    void seam(size_t g) { setBit(seams_, g); }

    // Records cluster `g`'s measured `ClusterFlag`s, but for the last of its
    // piece (`last`), which nothing follows within it.
    void flagCluster(size_t g, ubyte flags, bool last)
    {
        pragma(inline, true);
        if (flags && !last)
        {
            if (flags & ClusterFlag.joinsNext)
                join(g);
            if (flags & ClusterFlag.callEnd)
                seam(g);
        }
    }

    private static void setBit(ref Vec!ulong bits, size_t g)
    {
        if (g / 64 >= bits.length)
        {
            const old = bits.length;
            bits.length = g / 64 + 1;
            bits[][old .. $] = 0;
        }
        bits[g / 64] |= 1UL << (g % 64);
    }

    // Empties every array, keeping its storage.
    void empty()
    {
        static foreach (name; columnNames)
            mixin(name, "_.clear(releaseStorage: false);");
        tabStop_ = tabMinAdvance_ = 0;
        baseLevel_ = 0;
        hasBidi_ = multiItem_ = irregularChunks_ = unshaped_ = false;
        options_ = PrepareOptions.init;
    }
}

/// Prepares `text` in `font` into `dst`: the segment count, or why not.
LayoutResult!size_t prepare(ref TextEngine engine, ref Prepared dst, scope const(char)[] text, in Font font,
    in PrepareOptions options = PrepareOptions.init) @safe nothrow @nogc
{
    InlineItem[1] one = [InlineItem.of(text, font)];
    // `prepareInline` borrows the items only for the call.
    auto r = () @trusted { return prepareInline(engine, dst, one[], options); }();
    dst.multiItem_ = false;
    if (r.hasValue)
        dst.revision_ = nextRevision();
    return r;
}

/**
Prepares `items` as one paragraph into `dst`: the segment count, or why not.
In `white-space: normal` the spaces between items collapse as between
words, and an atomic item's own leading and trailing spaces are dropped.
*/
LayoutResult!size_t prepareInline(ref TextEngine engine, ref Prepared dst, scope const(InlineItem)[] items,
    in PrepareOptions options = PrepareOptions.init) @safe nothrow @nogc
{
    auto built = &engine.scratch.build;
    built.empty();
    engine.scratch.paraStarts.clear(releaseStorage: false);
    engine.scratch.failedFace = FaceId.init;
    engine.scratch.unshaped = false;
    // (Checked here, not in `prepareImpl`: each check there costs its loops
    // their inlining.) A tab interval is finite and not negative.
    auto r = !(options.tabSize >= 0 && options.tabSize < float.infinity)
        ? layoutErr!size_t(LayoutErrorKind.invalidArgument)
        : prepareImpl(engine, *built, items, options);
    if (r.hasValue && !(built.tabStop_ < float.infinity))
        r = layoutErr!size_t(LayoutErrorKind.invalidArgument);
    // A run the engine failed fails the paragraph; a cluster measured
    // unshaped is reported.
    if (r.hasValue && engine.scratch.failedFace.valid)
        r = engine.shapingFailure!size_t(engine.scratch.failedFace);
    built.unshaped_ = engine.scratch.unshaped;
    if (r.hasValue && !dst.take(*built))
        r = layoutErr!size_t(LayoutErrorKind.textTooLong, built.text_.length);
    if (r.hasError)
        dst.clear();
    else
    {
        dst.revision_ = nextRevision();
        dst.minContent_ = minContentOf(dst);
    }
    return r;
}

/*
The widest run between two break opportunities (`Prepared.minContent`), as
`nextLine` fills a line holding it, at a width it fits: a line must fit each
visible segment as the pen reaches it (its widest such prefix counts, wider
than the run where a later advance pulls the pen back); an item's padding
counts once per line it reaches, before a hanging separator's glyph too. A
line ends at a break once it shows something (a soft hyphen's adding its
hyphen), the white space before the break hanging.

Before anything is shown a line ends at no break of its own accord: white
space, or a segment of scalars shaping hides, alone shows nothing, and is
taken whatever its width. After a line that showed something, the white
space up to the next hidden or visible segment hangs on it, and a line
starts at the last break before that segment. From there, and from the
paragraph's start or a forced break, the line runs on, a hidden segment
showing everything before it; a later break starts a line too where this
line recorded it (it holds white space: `pre-wrap` spaces, tabs, a hanging
separator) or where the line before may have taken the hidden segment. The
widest such start is kept as a running maximum, so the pass stays linear. At
the visible segment, a line holding white space ends at its recorded break
where the segment does not fit; one holding none takes the segment, and the
run goes on from the widest such start.
*/
private float minContentOf(ref const Prepared p) @safe pure nothrow @nogc
{
    // The widest line from some start: its width, and the item it reached.
    static struct Reach
    {
        float w = -float.infinity;
        size_t lastItem = size_t.max;

        bool any() const => w > -float.infinity;
        void widen(in Reach r)
        {
            if (r.w > w)
                this = r;
        }
    }
    float best = 0;
    void note(float width)
    {
        if (width > best)
            best = width;
    }
    // A line showing something: its width, what it shows, its last item.
    float w = 0, shown = 0;
    size_t lastItem = size_t.max;
    bool content;
    // Before anything shows: the widest starts holding no white space
    // (`bare`), and holding some, with no break since (`open`: the break
    // is not recorded, a soft hyphen's never is) or with one (`closed`). `tail`: just after a break
    // that ended a line showing something, whose white space hangs on it,
    // so a line starts at the last break before the first segment it
    // cannot take. `afterShown`: that line may also take what follows, a
    // hidden segment, and end at any later break (a soft hyphen's with its
    // hyphen, `prevShown` its width before it).
    Reach bare, open, closed, fr = Reach(0);
    bool frAtStart = true, tail, afterShown;
    float prevW = 0, prevShown = 0;
    size_t prevItem = size_t.max;
    void restart(bool afterContent)
    {
        if (afterContent)
        {
            prevW = w;
            prevShown = shown;
            prevItem = lastItem;
        }
        content = false;
        tail = afterShown = afterContent;
        bare = open = closed = Reach.init;
        fr = Reach(0);
        frAtStart = true;
    }
    foreach (i; 0 .. p.length)
    {
        const k = p.kinds_[i];
        const f = p.flags_[i];
        const item = p.itemOf(i);
        const width = p.widths_[i];
        const extra = p.itemInfo_[item].extraWidth;
        const hidden = k == SegmentKind.text && (f & SegmentFlag.hidden) != 0;
        const hangs = (f & SegmentFlag.hangs) != 0;
        if (content)
        {
            // The run of a line showing something, to its next break.
            final switch (k)
            {
            case SegmentKind.space:
            case SegmentKind.preservedSpace:
                w += width;
                break;
            case SegmentKind.tab:
                w = p.tabEnd(w);
                break;
            case SegmentKind.text:
            case SegmentKind.box:
                if (item != lastItem && extra != 0)
                    note(shown = w += extra);
                lastItem = item;
                w += width;
                if (!hangs)
                    note(shown = w);
                break;
            case SegmentKind.softHyphen:
                if (f & SegmentFlag.breakAfter)
                {
                    note(shown + p.itemInfo_[item].hyphenWidth);
                    restart(true);
                }
                continue;
            case SegmentKind.zeroWidthBreak:
            case SegmentKind.hardBreak:
                break;
            }
            if (f & SegmentFlag.mandatory || k == SegmentKind.hardBreak)
                restart(false);
            else if (f & SegmentFlag.breakAfter)
                restart(true);
            continue;
        }
        // Nothing shown yet. `fr`: a line starting at the last break, kept
        // apart from `bare` until it takes a text or a box, as it takes the
        // item's padding anew; `frAtStart` while nothing is in it, when it
        // skips collapsible spaces.
        Reach through(Reach r)
        {
            if (r.any)
            {
                r.w += (item != r.lastItem ? extra : 0) + width;
                r.lastItem = item;
            }
            return r;
        }
        // The widest start through segment `i`.
        Reach next()
        {
            Reach r = through(bare);
            r.widen(through(fr));
            fr = Reach.init;
            return r;
        }
        // The widest start, before segment `i`.
        Reach start()
        {
            Reach r = bare;
            r.widen(fr);
            fr = Reach.init;
            return r;
        }
        final switch (k)
        {
        case SegmentKind.space:
            // Collapsible spaces never start a line.
            bare.w += width;
            if (!frAtStart)
                fr.w += width;
            open.w += width;
            closed.w += width;
            prevW += width;
            break;
        case SegmentKind.preservedSpace:
        case SegmentKind.tab:
            open.widen(start());
            bare = Reach.init;
            if (k == SegmentKind.tab)
            {
                if (open.any)
                    open.w = p.tabEnd(open.w);
                if (closed.any)
                    closed.w = p.tabEnd(closed.w);
                prevW = p.tabEnd(prevW);
            }
            else
            {
                open.w += width;
                closed.w += width;
                prevW += width;
            }
            break;
        case SegmentKind.text:
        case SegmentKind.box:
            if (hangs)
            {
                // Its padding shows; its glyph hangs. Padding must fit:
                // the line before takes it or a line starts here.
                open.widen(start());
                bare = Reach.init;
                closed = through(closed);
                if (open.any && item != open.lastItem && extra != 0)
                {
                    note(open.w += extra);
                    tail = false;
                }
                open.lastItem = item;
                open.w += width;
                if (item != prevItem)
                    prevShown = prevW += extra;
                prevItem = item;
                prevW += width;
                break;
            }
            if (hidden)
            {
                // Shows nothing, and shows everything before it.
                tail = false;
                bare = next();
                open = through(open);
                closed = through(closed);
                note(bare.w); // (a missing start is -infinity, never the widest)
                note(open.w);
                note(closed.w);
                prevW += (item != prevItem ? extra : 0) + width;
                prevItem = item;
                prevShown = prevW;
                break;
            }
            // The first visible segment: from the widest start holding no
            // white space, or failing one, from the white space.
            Reach from = next();
            from.widen(through(open));
            if (!from.any)
                from = through(closed);
            note(shown = w = from.w);
            lastItem = from.lastItem;
            content = true;
            if (f & SegmentFlag.mandatory)
                restart(false);
            else if (f & SegmentFlag.breakAfter)
                restart(true);
            continue;
        case SegmentKind.softHyphen:
            // No break before anything shown; the line before may end here.
            if (f & SegmentFlag.breakAfter && afterShown)
            {
                note(prevShown + p.itemInfo_[item].hyphenWidth);
                bare.widen(fr);
                fr = Reach(0);
                frAtStart = true;
            }
            else
                frAtStart = false;
            continue;
        case SegmentKind.zeroWidthBreak:
        case SegmentKind.hardBreak:
            frAtStart = false;
            break;
        }
        if (f & SegmentFlag.mandatory || k == SegmentKind.hardBreak)
            restart(false);
        else if (f & SegmentFlag.breakAfter)
        {
            if (tail)
                bare = open = closed = fr = Reach.init; // all before hangs on the line before
            closed.widen(open); // recorded now
            open = Reach.init;
            // A line may start here where this line recorded the break (it
            // holds white space), or where the line before may end.
            if (tail || closed.any || afterShown)
            {
                bare.widen(fr);
                fr = Reach(0);
                frAtStart = true;
            }
        }
    }
    return best;
}

private shared ulong lastRevision;

// A revision no preparation has had: one process-wide counter.
private ulong nextRevision() @safe nothrow @nogc => atomicOp!"+="(lastRevision, 1);

private LayoutResult!size_t prepareImpl(ref TextEngine engine, ref PreparedColumns p, scope const(InlineItem)[] items,
    in PrepareOptions options) @safe nothrow @nogc
{
    if (items.length > ushort.max)
        return layoutErr!size_t(LayoutErrorKind.tooManyItems, items.length);
    foreach (i, ref it; items)
    {
        if (!(it.font.size > 0 && it.font.size < float.infinity) || !(it.extraWidth >= 0)
            || it.box && !(it.boxWidth >= 0 && it.boxWidth < float.infinity)
            || !(it.font.letterSpacing > -float.infinity && it.font.letterSpacing < float.infinity))
            return layoutErr!size_t(LayoutErrorKind.invalidArgument, i);
        if (!it.font.stack.length)
            return layoutErr!size_t(LayoutErrorKind.emptyStack, i);
        foreach (id; it.font.stack.faces)
            if (!engine.has(id))
                return layoutErr!size_t(LayoutErrorKind.unknownFace, i);
    }
    const languages = options.words != WordListId.init || options.hyphenation != HyphenationId.init
        || options.lineBreak != LineBreak.automatic || hyphenatesItem(items);
    if (languages)
        if (const at = unknownLanguage(engine, items, options))
            return layoutErr!size_t(LayoutErrorKind.unknownLanguage, at - 1);
    auto s = &engine.scratch;
    p.options_ = options;
    p.multiItem_ = items.length > 1;
    const pre = options.whiteSpace == WhiteSpace.preWrap;
    const newlines = options.whiteSpace != WhiteSpace.normal; // kept, and break

    // 1. Normalized text and item ranges.
    size_t total;
    foreach (ref it; items)
        total += it.box ? 3 : it.text.length;
    // (A malformed sequence closed at an item's end grows by up to two bytes.)
    if (items.length > 1)
        total += 2 * items.length;
    if (total >= uint.max)
        return layoutErr!size_t(LayoutErrorKind.textTooLong, total);
    p.text_.reserve(total);
    bool afterCr; // newlines kept, a text item ended in a CR: an LF starting the next is its pair
    foreach (i, ref it; items)
    {
        ItemInfo info;
        info.font = it.font;
        info.extraWidth = it.extraWidth;
        info.box = it.box;
        info.atomic = it.atomic;
        info.start = cast(uint) p.text_.length;
        info.sourceLength = it.box ? cast(uint) "￼".length : cast(uint) it.text.length;
        if (it.box)
        {
            p.text_ ~= "￼";
            p.sourceRuns_ ~= SourceRun(info.start, 0);
            afterCr = false;
        }
        else if (newlines)
        {
            const skipped = afterCr && it.text.length && it.text[0] == '\n';
            const t = it.text[skipped .. $];
            if (pre)
                appendPreWrap(p, t, skipped);
            else
                appendCollapsed!true(p, t, it.atomic, skipped);
            if (it.text.length)
                afterCr = t.length && t[$ - 1] == '\r';
        }
        else
            appendCollapsed!false(p, it.text, it.atomic, 0);
        // Items are decoded apart: one ending inside a sequence must not
        // borrow the next one's bytes to finish it.
        if (i + 1 < items.length)
            closeTruncated(p.text_, info.start);
        info.end = cast(uint) p.text_.length;
        // (A face that fails to shape them is noted, and fails the call.)
        info.hyphenWidth = engine.widthImpl(it.font, "-", s.failedFace);
        info.hyphenFace = engine.faceForCached(it.font, "-");
        info.spaceWidth = engine.widthImpl(it.font, " ", s.failedFace);
        p.itemInfo_ ~= info;
    }
    if (items.length)
        p.tabStop_ = options.tabSize * p.itemInfo_[0].spaceWidth;
    // A tab advances at least half a space (see `tabMinAdvance`).
    if (p.tabStop_ > 0)
        p.tabMinAdvance_ = 0.5f * p.itemInfo_[0].spaceWidth;
    const text = p.text_[];

    // 2. Tokens and UAX #14 opportunities.
    s.tokens.length = text.length;
    const dec = decodePrefix(text, s.tokens[], UtfMode.replacement);
    if (dec.written > text.length)
        return layoutErr!size_t(LayoutErrorKind.invalidArgument);
    s.tokens.length = dec.written;
    const n = s.tokens.length;
    const tokens = s.tokens[];
    s.bounds.length = n + 1;
    s.lineBreak.length = n;
    const lb = languages ? tailoredOpportunities(engine, options)
        : lineOpportunities(tokens, s.bounds[], s.lineBreak[]);
    if (lb.status != UnicodeStatus.ok)
        return layoutErr!size_t(lb.status);
    const bounds = s.bounds[];

    // The item of each token.
    s.tokenItem.length = n;
    if (items.length == 1)
        s.tokenItem[][] = 0;
    else
    {
        size_t it;
        foreach (k, ref t; tokens)
        {
            while (it + 1 < items.length && t.start >= p.itemInfo_[it].end)
                ++it;
            s.tokenItem[k] = cast(ushort) it;
        }
    }
    const tokenItem = s.tokenItem[];

    // 3. Bidi levels per token, by paragraph (every paragraph separator, a
    // pre-wrap newline or U+2029, ends one).
    s.levels.length = n;
    s.levels[][] = 0;
    p.baseLevel_ = options.direction == BidiDirection.rtl ? 1 : 0;
    bool anyRtl = options.direction == BidiDirection.rtl;
    if (options.resolveBidi)
    foreach (ref t; tokens)
    {
        // Resolution changes nothing unless some scalar is right to left (R,
        // AL, RLE, RLO or RLI) or an Arabic number (AN), which goes up two
        // levels and turns a neutral between two into R (`١-٢` is drawn
        // `٢-١`). Nothing below U+0590 is any of them.
        if (t.scalar < 0x590)
            continue;
        const c = bidiClass(t.scalar);
        if (c == BidiClass.R || c == BidiClass.AL || c == BidiClass.AN || c == BidiClass.RLE
            || c == BidiClass.RLO || c == BidiClass.RLI)
        {
            anyRtl = true;
            break;
        }
    }
    if (anyRtl && options.resolveBidi)
    {
        const r = resolveLevels(*s, options.direction, p);
        if (r != UnicodeStatus.ok)
            return layoutErr!size_t(r);
    }
    const levels = s.levels[];

    // 4. Segment boundaries, as token indices.
    const plainItems = items.length == 1 && !items[0].box && !items[0].atomic;
    SegmentKind kindOf(size_t k)
    {
        const c = tokens[k].scalar;
        // Nothing else between U+0021 and U+00AC is special but U+0085.
        if (plainItems && c > ' ' && c < 0xAD && c != 0x85)
            return SegmentKind.text;
        if (items[tokenItem[k]].box)
            return SegmentKind.box;
        // An atomic item is one segment of text, as an inline-block is laid
        // out whole: its white space neither hangs nor stretches, so it is
        // measured and drawn with the rest. Its first scalar must not decide
        // what the whole item is. A forced break is the exception: a
        // segment of its own, as anywhere (see `InlineItem.atomic`).
        if (items[tokenItem[k]].atomic)
            return c == '\n' && newlines || mandatorySeparator(c) ? SegmentKind.hardBreak : SegmentKind.text;
        if (c == ' ')
            return pre ? SegmentKind.preservedSpace : SegmentKind.space;
        if (c == '\t' && pre)
            return SegmentKind.tab;
        if (c == '\n' && newlines || mandatorySeparator(c))
            return SegmentKind.hardBreak;
        // `anywhere` hyphenates nothing (CSS Text 3 §5.3): a line may break
        // here as it may beside any cluster, and shows no hyphen.
        if (c == 0xAD)
            return options.lineBreak == LineBreak.anywhere ? SegmentKind.zeroWidthBreak : SegmentKind.softHyphen;
        if (c == 0x200B)
            return SegmentKind.zeroWidthBreak;
        return hangingSpace(c) ? hangingText : SegmentKind.text;
    }
    static bool single(SegmentKind k) => k == SegmentKind.tab || k == SegmentKind.hardBreak
        || k == SegmentKind.softHyphen || k == SegmentKind.zeroWidthBreak;
    bool letterish(size_t k)
    {
        const gc = generalCategory(tokens[k].scalar);
        return gc >= GeneralCategory.L && gc <= GeneralCategory.Lu
            || gc >= GeneralCategory.M && gc <= GeneralCategory.Mn
            || gc >= GeneralCategory.N && gc <= GeneralCategory.No;
    }
    bool keptAll(size_t k) => options.wordBreak == WordBreak.keepAll
        && options.lineBreak != LineBreak.anywhere
        && bounds[k].kind == UnicodeBoundaryKind.allowed && letterish(k - 1) && letterish(k)
        // Between words a dictionary parted, a line still breaks (CSS Text 3 §5.2).
        && !(options.words.valid && lineBreakClass(tokens[k - 1].scalar) == LineBreakClass.SA
            && lineBreakClass(tokens[k].scalar) == LineBreakClass.SA);

    s.segmentTokens.clear(releaseStorage: false);
    s.segmentTokens ~= 0u;
    SegmentKind kb = n ? kindOf(0) : SegmentKind.text;
    foreach (k; 1 .. n)
    {
        const ka = kb;
        kb = kindOf(k);
        const itA = tokenItem[k - 1], itB = tokenItem[k];
        bool cut;
        if (itA != itB)
            cut = true;
        else if (items[itA].atomic)
            cut = ka == SegmentKind.hardBreak || kb == SegmentKind.hardBreak;
        else
        {
            if (ka != kb || single(ka) || single(kb))
                cut = true;
            else if (bounds[k].kind != UnicodeBoundaryKind.prohibited)
                cut = !keptAll(k);
        }
        if (cut)
            s.segmentTokens ~= cast(uint) k;
    }
    if (n)
        s.segmentTokens ~= cast(uint) n;
    // A bidi paragraph starts a segment, so a segment has one base level.
    if (s.paraStarts.length)
        mergeCuts(s.segmentTokens, s.paraStarts[]);
    if (languages && n)
        placeHyphens(engine, items, options);
    const segTok = s.segmentTokens[];
    const segCount = n ? segTok.length - 1 : 0;
    // Bidi paragraphs start at the token after a separator, a segment's first.
    foreach (ref at; p.levelSegments_[])
    {
        size_t lo = 0, hi = segCount;
        while (lo < hi)
        {
            const mid = (lo + hi) / 2;
            if (segTok[mid] < at)
                lo = mid + 1;
            else
                hi = mid;
        }
        at = cast(uint) lo;
    }

    // 5. Segments, measured.
    // Sized once and written by index: the per-segment arrays.
    p.starts_.length = segCount + 1;
    p.clusterIndex_.length = segCount + 1;
    p.widths_.length = segCount;
    p.kinds_.length = segCount;
    p.flags_.length = segCount;
    if (p.multiItem_)
        p.items_.length = segCount;
    p.segFaces_.length = segCount;
    p.segLevels_.length = segCount;
    auto starts = p.starts_[];
    auto clusterIndex = p.clusterIndex_[];
    auto widths = p.widths_[];
    auto kinds = p.kinds_[];
    auto flags = p.flags_[];
    auto itemsOf = p.items_[];
    // No segment has more clusters than scalars. (Cluster ends, which
    // most segments do not keep, grow as needed.)
    p.clusterAdvances_.reserve(n);
    foreach (seg; 0 .. segCount)
    {
        const k0 = segTok[seg], k1 = segTok[seg + 1];
        const item = tokenItem[k0];
        const start = cast(uint) tokens[k0].start;
        const end = k1 < n ? cast(uint) tokens[k1].start : cast(uint) text.length;
        // A hanging space separator is text, flagged.
        const scanned = k0 == k1 ? SegmentKind.softHyphen : kindOf(k0);
        const hanging = scanned == hangingText;
        const kind = hanging ? SegmentKind.text : scanned;
        ubyte f;
        if (k1 < n)
        {
            const b = bounds[k1].kind;
            const itemEdge = tokenItem[k1] != item && (items[item].atomic || items[tokenItem[k1]].atomic);
            if (k0 == k1)
                f |= SegmentFlag.breakAfter; // a word's hyphen
            else if (b == UnicodeBoundaryKind.mandatory || kind == SegmentKind.hardBreak)
                f |= SegmentFlag.breakAfter | SegmentFlag.mandatory;
            else if (items[item].nowrap && items[tokenItem[k1]].nowrap)
            {
            }
            else if (itemEdge || b == UnicodeBoundaryKind.allowed && !keptAll(k1))
                f |= SegmentFlag.breakAfter;
        }
        else
            f |= SegmentFlag.breakAfter;
        starts[seg] = start;
        if (p.multiItem_)
            itemsOf[seg] = item;
        kinds[seg] = kind;
        clusterIndex[seg] = cast(uint) p.clusterAdvances_.length;
        const endBase = p.clusterEnds_.length, pieceBase = p.pieces_.length;

        const info = p.itemInfo_[item];
        float w = 0;
        // The segment's piece when it is drawn as one (`alone`), not yet
        // appended to `p.pieces_`.
        Piece only;
        bool alone;
        final switch (kind)
        {
        case SegmentKind.text:
            w = measureSegment(engine, p, info.font, start, end, k0, k1, only, alone);
            if (hanging)
                f |= SegmentFlag.hangs;
            {
                bool shows;
                foreach (ref t; tokens[k0 .. k1])
                    if (t.kind != UtfTokenKind.scalar || !ignorable(t.scalar))
                    {
                        shows = true;
                        break;
                    }
                if (!shows)
                    f |= SegmentFlag.hidden;
            }
            if (clusterIndex[seg] != p.clusterAdvances_.length && !items[item].atomic)
            {
                f |= SegmentFlag.splittable;
                const advances = p.clusterAdvances_[][clusterIndex[seg] .. $];
                float previous = 0;
                foreach (a; advances)
                {
                    if (a < previous)
                    {
                        f |= SegmentFlag.pullsBack;
                        break;
                    }
                    previous = a;
                }
                if (w < previous)
                    f |= SegmentFlag.pullsBack;
            }
            break;
        case SegmentKind.space:
        case SegmentKind.preservedSpace:
            w = info.spaceWidth * (end - start);
            only = Piece(start, end, 0, 0, w, noFace, levels[k0]);
            alone = true;
            break;
        case SegmentKind.tab:
            only = Piece(start, end, 0, 0, 0, noFace, levels[k0]);
            alone = true;
            break;
        case SegmentKind.box:
            w = items[item].boxWidth;
            only = Piece(start, end, 0, 0, w, noFace, levels[k0]);
            alone = true;
            break;
        case SegmentKind.softHyphen:
        case SegmentKind.zeroWidthBreak:
        case SegmentKind.hardBreak:
            break;
        }
        // One piece spanning the segment is kept as its face and level.
        ubyte face = noFace, level = levels[k0];
        if (alone)
        {
            if (only.start == start && only.end == end && only.firstCluster == 0 && only.x == 0 && only.width == w)
            {
                face = only.face;
                level = only.level;
                f |= SegmentFlag.onePiece;
            }
            else
                p.pieces_ ~= only;
        }
        if (p.pieces_.length > pieceBase)
        {
            p.pieceSegments_ ~= cast(uint) seg;
            p.pieceStarts_ ~= cast(uint) pieceBase;
        }
        // Cluster ends one byte apart are not kept.
        if (p.clusterEnds_.length > endBase)
        {
            bool bytes = true;
            foreach (q, e; p.clusterEnds_[endBase .. $])
                bytes &= e == start + q + 1;
            if (bytes)
                p.clusterEnds_.length = endBase;
            else
            {
                p.endSegments_ ~= cast(uint) seg;
                p.endStarts_ ~= cast(uint) endBase;
            }
        }
        p.segFaces_[seg] = face;
        p.segLevels_[seg] = level;
        widths[seg] = w;
        flags[seg] = f;
    }
    starts[segCount] = cast(uint) text.length;
    clusterIndex[segCount] = cast(uint) p.clusterAdvances_.length;
    if (p.pieceSegments_.length)
        p.pieceStarts_ ~= cast(uint) p.pieces_.length;
    buildChunks(p);
    p.hasBidi_ = p.baseLevel_ != 0;
    foreach (l; p.levelChanges_[])
        p.hasBidi_ |= (l & 1) != 0;
    foreach (ref pc; p.pieces_[])
        p.hasBidi_ |= (pc.level & 1) != 0;
    foreach (i, l; p.segLevels_[])
        p.hasBidi_ |= (p.flags_[i] & SegmentFlag.onePiece) && (l & 1) != 0;
    return layoutOk(cast(size_t) segCount);
}

/**
A run between two break opportunities, for the fast path: `content` is its
advance through its last visible segment, `trail` the collapsible spaces
(and hanging space separators) after that, which hang at a line's end.
*/
struct Chunk
{
    float content = 0, trail = 0;
}

/// `Prepared.chunkOf_` for a segment that starts no chunk.
package enum uint noChunk = uint.max;

private void buildChunks(ref PreparedColumns p) @safe pure nothrow @nogc
{
    const n = p.length;
    if (!n || p.options_.whiteSpace != WhiteSpace.normal)
        return;
    foreach (ref it; p.itemInfo_[])
        if (it.extraWidth != 0)
            return;
    foreach (i; 0 .. n)
    {
        const k = p.kinds_[i];
        // A segment that shows nothing ends no line on its own, which a
        // chunk of it alone would: the general path decides.
        if (!(k == SegmentKind.text || k == SegmentKind.space || k == SegmentKind.zeroWidthBreak
                || k == SegmentKind.box) || (p.flags_[i] & SegmentFlag.mandatory) && i + 1 < n
                || p.flags_[i] & SegmentFlag.hidden)
            return;
    }
    p.chunkOf_.length = n;
    p.chunks_.reserve(n);
    p.chunkSegment_.reserve(n + 1);
    p.chunkOf_[][] = noChunk;
    float content = 0, trail = 0;
    uint first = 0;
    bool shows; // the run holds something but hanging white space
    foreach (i; 0 .. n)
    {
        const k = p.kinds_[i];
        if (k == SegmentKind.space || p.flags_[i] & SegmentFlag.hangs)
            trail += p.widths_[i];
        else if (k != SegmentKind.zeroWidthBreak)
        {
            content += trail + p.widths_[i];
            trail = 0;
            shows = true;
        }
        if (p.flags_[i] & SegmentFlag.breakAfter)
        {
            // Hanging space separators after a collapsible space (a break
            // before them) hang with it: a line that fits up to them fits
            // past them, so the break before them is never the one taken.
            if (!shows && trail != 0 && p.chunks_.length && p.flags_[first] & SegmentFlag.hangs)
            {
                p.chunks_[$ - 1].trail += trail;
                trail = 0;
                first = cast(uint) i + 1;
                continue;
            }
            shows = false;
            p.irregularChunks_ |= p.kinds_[first] == SegmentKind.space || content == 0;
            p.chunkOf_[first] = cast(uint) p.chunks_.length;
            p.chunks_ ~= Chunk(content, trail);
            p.chunkSegment_ ~= first;
            content = trail = 0;
            first = cast(uint) i + 1;
        }
    }
    p.chunkSegment_ ~= cast(uint) n;
}

// Appends byte `c`, which stands at `source` in its item's text; `ahead` is how
// far that text runs ahead of what it became, from the last byte appended on.
private void appendByte(ref PreparedColumns p, char c, size_t source, ref ptrdiff_t ahead) @safe pure nothrow @nogc
{
    pragma(inline, true);
    const at = p.text_.length;
    if (cast(ptrdiff_t) (source - at) != ahead)
    {
        ahead = cast(ptrdiff_t) (source - at);
        p.sourceRuns_ ~= SourceRun(cast(uint) at, cast(uint) source);
    }
    p.text_ ~= c;
}

// Appends `s`, `offset` bytes into its item's text, with its white space
// collapsed, after what `p.text_` holds; with `newlines`, those are kept and
// take the white space beside them, but what an earlier item ended with: its
// range is settled, and at a line's end it hangs.
private void appendCollapsed(bool newlines)(ref PreparedColumns p, scope const(char)[] s, bool atomic, size_t offset)
{
    const from = p.text_.length;
    ptrdiff_t ahead = ptrdiff_t.min; // no byte yet
    static bool collapsible(char c)
        => c == ' ' || c == '\t' || c == '\f' || !newlines && (c == '\n' || c == '\r');

    if (atomic)
    {
        while (s.length && collapsible(s[0]))
        {
            s = s[1 .. $];
            ++offset;
        }
        while (s.length && collapsible(s[$ - 1]))
            s = s[0 .. $ - 1];
    }
    foreach (i, c; s)
    {
        if (newlines && (c == '\n' || c == '\r'))
        {
            if (c == '\r' && i + 1 < s.length && s[i + 1] == '\n')
                continue;
            if (p.text_.length > from && p.text_[$ - 1] == ' ')
            {
                p.text_.length = p.text_.length - 1;
                // Nor a run that no byte is left of.
                if (p.sourceRuns_.length && p.sourceRuns_[$ - 1].at == p.text_.length)
                {
                    p.sourceRuns_.length = p.sourceRuns_.length - 1;
                    ahead = ptrdiff_t.min;
                }
            }
            appendByte(p, '\n', offset + i, ahead);
        }
        else if (!collapsible(c))
            appendByte(p, c, offset + i, ahead);
        else if (p.text_.length && p.text_[$ - 1] != ' ' && (!newlines || p.text_[$ - 1] != '\n'))
            appendByte(p, ' ', offset + i, ahead); // never leading, never doubled
    }
}

private void appendPreWrap(ref PreparedColumns p, scope const(char)[] s, size_t offset) @safe pure nothrow @nogc
{
    ptrdiff_t ahead = ptrdiff_t.min;
    foreach (i, c; s)
    {
        if (c == '\r')
        {
            if (i + 1 < s.length && s[i + 1] == '\n')
                continue;
            appendByte(p, '\n', offset + i, ahead);
        }
        else
            appendByte(p, c == '\f' ? ' ' : c, offset + i, ahead);
    }
}

// Writes U+FFFD over the sequence `buf` ends with, past byte `from`, when it
// stops inside a scalar (a lead byte and too few continuation bytes, which
// decode to one U+FFFD on their own): the next item's bytes can then not
// finish it into a scalar of the wrong item.
private void closeTruncated(ref Vec!char buf, size_t from) @safe pure nothrow @nogc
{
    const n = buf.length;
    foreach (back; 1 .. 4)
    {
        if (back > n - from)
            return;
        const b = cast(ubyte) buf[n - back];
        if (b < 0x80)
            return;
        if (b < 0xC0)
            continue;
        // A lead byte: replaced only when the text ends inside its sequence.
        const d = decodeToken(buf[][n - back .. n], UtfMode.strict);
        if (d.result.status == UtfStatus.invalid && d.result.reason == UtfReason.truncated)
        {
            buf.length = n - back;
            buf ~= "\uFFFD";
        }
        return;
    }
}

@("text_layout.prepare.closeTruncated")
@safe pure nothrow @nogc unittest
{
    Vec!char b;
    static immutable string[2][4] closed = [["a\xC3", "a\uFFFD"], ["\xE2\x82", "\uFFFD"],
        ["\xF0\x9F\x98", "\uFFFD"], ["x\xE2", "x\uFFFD"]];
    foreach (ref c; closed)
    {
        b.clear(releaseStorage: false);
        b ~= c[0];
        closeTruncated(b, 0);
        assert(b[] == c[1], c[0]);
    }
    // Complete, or malformed beyond finishing: left as they are.
    foreach (s; ["a", "é", "\xA9", "\xE0\x80", "\xC3\x28", "€"])
    {
        b.clear(releaseStorage: false);
        b ~= s;
        closeTruncated(b, 0);
        assert(b[] == s, s);
    }
    b.clear(releaseStorage: false);
    b ~= "ab\xE2\x82";
    closeTruncated(b, 0);
    assert(b[] == "ab\uFFFD");
    b.clear(releaseStorage: false);
    b ~= "ab\xE2\x82";
    closeTruncated(b, 3); // not past `from`
    assert(b[] == "ab\xE2\x82");
}

// Cuts `text[start .. end]` into pieces by face and level, measures each,
// and records per-cluster cumulative advances when the segment holds more
// than one cluster. Returns the segment's advance in pixels.
// A segment drawn as one piece leaves it in `only` with `alone` set,
// rather than appending it to `p.pieces_`.
private float measureSegment(ref TextEngine engine, ref PreparedColumns p, in Font font, uint start, uint end, size_t k0,
    size_t k1, out Piece only, out bool alone) @safe nothrow @nogc
{
    auto s = &engine.scratch;
    const tokens = s.tokens[];
    const levels = s.levels[];
    if (end - start == k1 - k0 && asciiRun(engine, font, p.text_[start .. end], levels[k0 .. k1]))
    {
        // One piece in the primary face, a cluster per byte (see
        // `clusterSegment`), measured as the loop below measures it.
        float x = 0;
        const id = font.stack.faces[0];
        const scale = engine.scale(id, font.size);
        const r = engine.face(id).measure(p.text_[start .. end], (levels[k0] & 1) != 0);
        if (engine.glyphCapture !is null)
            captureGlyphs(engine, p, id, scale, (levels[k0] & 1) != 0, start, end);
        if (r.outcome != RunOutcome.shaped)
            noteOutcome(*s, id, r.outcome);
        const count = end - start;
        const w = cast(float) (r.advance * scale) + font.letterSpacing * count;
        if (count > 1)
        {
            const base = p.clusterAdvances_.length;
            p.clusterAdvances_.length = base + count;
            auto advances = p.clusterAdvances_[][base .. $];
            // Every cluster ends one byte after the last: no end is kept.
            if (r.clusterEnds.length == count)
                foreach (q; 0 .. count)
                {
                    p.flagCluster(base + q, r.clusterFlags[q], q + 1 == count);
                    advances[q] = x + cast(float) (r.clusterAdvances[q] * scale) + font.letterSpacing * (q + 1);
                }
            else
                foreach (q; 0 .. count)
                {
                    if (q + 1 < count)
                        p.join(base + q);
                    advances[q] = x + w * (q + 1) / count;
                }
        }
        only = Piece(start, end, 0, x, w, 0, levels[k0]);
        alone = true;
        return w;
    }
    s.clusters.clear(releaseStorage: false);
    clusterSegment(engine, p.text_[start .. end], font, start, tokens[k0 .. k1], levels[k0 .. k1]);
    const cs = s.clusters[];
    // A shaper takes one script a call: a segment holding two is measured a
    // script run at a time, out of line (the rare case kept from crowding
    // the common one's inlining).
    if (cs.length > 1 && clusterScripts(tokens[k0 .. k1], cs, s.clusterScripts))
        return measurePieces!true(engine, p, font, start, cs, s.clusterScripts[], only, alone);
    return measurePieces!false(engine, p, font, start, cs, null, only, alone);
}

// Measures `cs`, a segment's clusters from byte `start`, as pieces of one face
// and level each (see `measureSegment`). With `scripted`, a piece holding
// clusters of two script groups (`groups`) is measured a script run at a
// time.
private float measurePieces(bool scripted)(ref TextEngine engine, ref PreparedColumns p, in Font font, uint start,
    scope const(ClusterSlot)[] cs, scope const(ushort)[] groups, out Piece only, out bool alone) @safe nothrow @nogc
{
    pragma(inline, !scripted);
    const many = cs.length > 1;
    float x = 0;
    uint clusterNo;
    size_t i;
    while (i < cs.length)
    {
        size_t j = i + 1;
        while (j < cs.length && cs[j].face == cs[i].face && cs[j].level == cs[i].level)
            ++j;
        const pStart = i ? cs[i - 1].end : start;
        const pEnd = cs[j - 1].end;
        const id = font.stack.faces[cs[i].face];
        const scale = engine.scale(id, font.size);
        const rtl = (cs[i].level & 1) != 0;
        static if (scripted)
        {
            // Each script run of the piece in a call of its own, which ends
            // in a seam (`Prepared.nextShapingSeam`) where another follows,
            // so paint shapes them apart too. Common and inherited scalars
            // belong to the run they are in.
            float w = 0;
            for (size_t a = i, b; a < j; a = b)
            {
                ushort group = groups[a];
                for (b = a + 1; b < j; ++b)
                {
                    if (groups[b] && group && groups[b] != group)
                        break;
                    if (!group)
                        group = groups[b];
                }
                w += measureRun(engine, p, font, id, scale, rtl, a ? cs[a - 1].end : start, cs[a .. b], x + w, many);
                if (many && b < j)
                    p.seam(p.clusterAdvances_.length - 1);
            }
        }
        else
            const w = measureRun(engine, p, font, id, scale, rtl, pStart, cs[i .. j], x, many);
        const pc = Piece(pStart, pEnd, clusterNo, x, w, cs[i].face, cs[i].level);
        if (i == 0 && j == cs.length)
        {
            only = pc;
            alone = true;
        }
        else
            p.pieces_ ~= pc;
        x += w;
        clusterNo += cast(uint) (j - i);
        i = j;
    }
    return x;
}

// Hands `TextEngine.glyphCapture` the glyphs of the run just measured,
// `p.text_[from .. to]` in face `id`: the same shaping calls, offsets in
// the prepared text.
pragma(inline, false)
private void captureGlyphs(ref TextEngine engine, ref PreparedColumns p, FaceId id, float scale, bool rtl,
    uint from, uint to) @safe nothrow @nogc
{
    auto sink = engine.glyphCapture;
    engine.face(id).glyphs(p.text_[from .. to], rtl, (in ClusterGlyph g) {
        sink(from + g.cluster, id, scale, g);
    });
}

// Measures `run`, clusters from byte `from` in face `id` (`scale` pixels a
// design unit), as one shaping call: its advance in pixels. With `many`,
// records each cluster's end and advance from the pen at `x`.
private float measureRun(ref TextEngine engine, ref PreparedColumns p, in Font font, FaceId id, float scale, bool rtl,
    uint from, scope const(ClusterSlot)[] run, float x, bool many) @safe nothrow @nogc
{
    pragma(inline, true);
    const to = run[$ - 1].end;
    const r = engine.face(id).measure(p.text_[from .. to], rtl);
    if (r.outcome != RunOutcome.shaped)
        noteOutcome(engine.scratch, id, r.outcome);
    if (engine.glyphCapture !is null)
        captureGlyphs(engine, p, id, scale, rtl, from, to);
    const count = cast(uint) run.length;
    const w = cast(float) (r.advance * scale) + font.letterSpacing * count;
    if (many)
    {
        if (r.clusterEnds.length == count)
            foreach (q; 0 .. count)
            {
                p.flagCluster(p.clusterAdvances_.length, r.clusterFlags[q], q + 1 == count);
                p.clusterEnds_ ~= from + r.clusterEnds[q];
                p.clusterAdvances_ ~= x + cast(float) (r.clusterAdvances[q] * scale) + font.letterSpacing * (q + 1);
            }
        else if (count == 1)
        {
            p.clusterEnds_ ~= to;
            p.clusterAdvances_ ~= x + w;
        }
        else // the face clustered differently from base: spread evenly, never split
            foreach (q; 0 .. count)
            {
                if (q + 1 < count)
                    p.join(p.clusterAdvances_.length);
                p.clusterEnds_ ~= run[q].end;
                p.clusterAdvances_ ~= x + w * (q + 1) / count;
            }
    }
    return w;
}

// Records a run of face `id` measured other than `shaped`: the first face
// whose run failed, or that a cluster was measured unshaped. Out of line:
// the rare case.
pragma(inline, false)
private void noteOutcome(ref Scratch s, FaceId id, RunOutcome outcome) @safe pure nothrow @nogc
{
    if (outcome == RunOutcome.unshapedCluster)
        s.unshaped = true;
    else if (outcome == RunOutcome.failed && !s.failedFace.valid)
        s.failedFace = id;
}

// Whether `tokens`, a segment's scalars, hold two script groups
// (`scriptGroup`, 0 counting for none); then writes the group of each of
// `cs`, the segment's clusters, to `groups` (the first group of its scalars).
private bool clusterScripts(scope const(UtfToken)[] tokens, scope const(ClusterSlot)[] cs, ref Vec!ushort groups)
    @safe nothrow @nogc
{
    // Most segments hold one script: found without writing anything.
    ushort first;
    bool mixed;
    foreach (ref t; tokens)
    {
        const group = t.kind == UtfTokenKind.scalar ? scriptGroup(t.scalar) : 0;
        if (group && !first)
            first = group;
        if (group && group != first)
        {
            mixed = true;
            break;
        }
    }
    if (!mixed)
        return false;
    groups.length = cs.length;
    auto g = groups[];
    size_t t;
    foreach (q, ref c; cs)
    {
        ushort group;
        for (; t < tokens.length && tokens[t].start < c.end; ++t)
            if (!group && tokens[t].kind == UtfTokenKind.scalar)
                group = scriptGroup(tokens[t].scalar);
        g[q] = group;
    }
    return true;
}

// Whether `text`, scalars at `levels`, is plain ASCII (no CR or escape) in
// one level, every byte in `font`'s primary face: one cluster per byte, all
// in face 0 (see `clusterSegment`).
private bool asciiRun(ref TextEngine engine, in Font font, scope const(char)[] text, scope const(ubyte)[] levels)
    @safe nothrow @nogc
{
    const primary = &engine.face(font.stack.primary);
    if (primary.role == FaceRole.emoji)
        return false;
    bool plain = true;
    foreach (c; text)
        plain &= c < 0x80 && c != '\x1b' && c != '\r' && primary.coversAscii(c);
    foreach (l; levels)
        plain &= l == levels[0];
    return plain;
}

/*
Cuts `text`, a segment starting at byte `start` whose scalars are `tokens`
(their levels `levels`), into grapheme clusters, appending each one's end,
face and level to `engine.scratch.clusters`: what `byGraphemeCluster` and
`faceForCached` give cluster by cluster, from the tokens already decoded
(base's `graphemeClusterStarts`). A one-byte cluster the primary text face
maps is in that face without a lookup. A bidi control (`bidiControl`), which
shows nothing, picks no face: it takes the face of the cluster before it,
or after it when the segment starts with it, so it splits no run. A segment
holding an escape byte, which `byGraphemeCluster` reads as one unit, takes
`byGraphemeCluster` itself.
*/
private void clusterSegment(ref TextEngine engine, scope const(char)[] text, in Font font, uint start,
    scope const(UtfToken)[] tokens, scope const(ubyte)[] levels) @safe nothrow @nogc
in (tokens.length && levels.length == tokens.length)
{
    auto s = &engine.scratch;
    // The bidi controls the segment starts with, which take the face of the
    // first cluster after them.
    size_t leading;
    void put(ClusterSlot slot, bool control)
    {
        if (control)
            leading += s.clusters.length == leading;
        else if (leading)
        {
            foreach (ref c; s.clusters[][0 .. leading])
                c.face = slot.face;
            leading = 0;
        }
        s.clusters ~= slot;
    }
    bool escape;
    foreach (ref t; tokens)
        escape |= t.scalar == 0x1B;
    if (!escape)
    {
        const primary = &engine.face(font.stack.primary);
        const primaryText = primary.role != FaceRole.emoji;
        s.clusterStarts.length = tokens.length;
        const n = graphemeClusterStarts(tokens, s.clusterStarts[]);
        const firsts = s.clusterStarts[][0 .. n];
        foreach (i, first; firsts)
        {
            const from = tokens[first].start - start;
            const to = i + 1 < n ? tokens[firsts[i + 1]].start - start : text.length;
            const cluster = text[from .. to];
            const control = bidiControl(cluster);
            const face = control && s.clusters.length > leading ? s.clusters[$ - 1].face
                : cluster.length == 1 && cluster[0] < 0x80 && primaryText && primary.coversAscii(cluster[0])
                ? ubyte(0) : engine.faceForCached(font, cluster);
            put(ClusterSlot(cast(uint) (start + to), face, levels[first]), control);
        }
        return;
    }
    size_t tok;
    uint at = start;
    foreach (c; byGraphemeCluster(text))
    {
        while (tok + 1 < tokens.length && tokens[tok + 1].start <= at)
            ++tok;
        at += cast(uint) c.slice.length;
        const control = bidiControl(c.slice);
        const face = control && s.clusters.length > leading ? s.clusters[$ - 1].face
            : engine.faceForCached(font, c.slice);
        put(ClusterSlot(at, face, levels[tok]), control);
    }
}

/*
Whether `cluster` is a bidi control (`Bidi_Control`: ALM, LRM, RLM, LRE to
RLO and LRI to PDI), which only steers the bidi algorithm and shows nothing.
A grapheme cluster of its own (`Grapheme_Cluster_Break=Control`).
*/
private bool bidiControl(scope const(char)[] cluster) @safe pure nothrow @nogc
{
    pragma(inline, true);
    if (cluster.length == 3 && cluster[0] == 0xE2)
    {
        const b = cluster[2];
        return cluster[1] == 0x80 ? b == 0x8E || b == 0x8F || b >= 0xAA && b <= 0xAE
            : cluster[1] == 0x81 && b >= 0xA6 && b <= 0xA9;
    }
    return cluster.length == 2 && cluster[0] == 0xD8 && cluster[1] == 0x9C;
}

@("text_layout.prepare.bidiControl")
@safe pure nothrow @nogc unittest
{
    foreach (c; ["\u061C", "\u200E", "\u200F", "\u202A", "\u202B", "\u202C", "\u202D", "\u202E", "\u2066",
            "\u2067", "\u2068", "\u2069"])
        assert(bidiControl(c));
    foreach (c; ["\u200D", "\u200B", "\u2029", "\u2065", "\u206A", "\u2010", "\u061B", "a", "\u202F"])
        assert(!bidiControl(c));
}

// Resolves each paragraph's levels into `s.levels`; a paragraph ends after
// each paragraph separator (`BidiClass.B`: a newline, U+2029, U+0085, U+001C
// to U+001E), and every later one's first token goes to `s.paraStarts`. The
// first paragraph's base level goes to `p.baseLevel_`; where a later one's
// differs from the one before, its first token and level go to
// `p.levelSegments_` (as a token index, for the caller to map to a segment)
// and `p.levelChanges_`.
private UnicodeStatus resolveLevels(ref Scratch s, BidiDirection direction, ref PreparedColumns p)
    @safe nothrow @nogc
{
    const tokens = s.tokens[];
    size_t from;
    bool first = true;
    while (from < tokens.length)
    {
        size_t to = from;
        while (to < tokens.length && !paragraphSeparator(tokens[to].scalar))
            ++to;
        if (to < tokens.length)
            ++to; // the separator ends its paragraph
        const part = tokens[from .. to];
        s.bidiCells.length = part.length;
        s.bidiSequence.length = part.length;
        s.bidiVisual.length = part.length;
        BidiWorkspace ws;
        ws.cells = s.bidiCells[];
        ws.sequence = s.bidiSequence[];
        ws.visualToLogical = s.bidiVisual[];
        const r = resolveBidiParagraph(part, direction, ws);
        if (r.outcome.status != UnicodeStatus.ok)
            return r.outcome.status;
        // A control X9 removes (`bidiRemovedLevel`: an embedding's or
        // override's start or end, a boundary neutral) takes the level of the
        // scalar before it, or the paragraph's at its start (UAX #9 §5.2,
        // "Retaining BNs and Explicit Formatting Characters"): so it splits
        // no run that base's visual order, which leaves it out, keeps whole.
        ubyte before = r.paragraph.baseLevel;
        foreach (k, ref c; r.paragraph.cells)
        {
            if (c.level != bidiRemovedLevel)
                before = c.level;
            s.levels[from + k] = before;
        }
        const level = r.paragraph.baseLevel;
        if (first)
            p.baseLevel_ = level;
        else if (level != (p.levelChanges_.length ? p.levelChanges_[$ - 1] : p.baseLevel_))
        {
            p.levelSegments_ ~= cast(uint) from;
            p.levelChanges_ ~= level;
        }
        if (!first)
            s.paraStarts ~= cast(uint) from;
        first = false;
        from = to;
    }
    return UnicodeStatus.ok;
}

// Adds to `tokens`, sorted, each of `cuts`, sorted, that it lacks. Out of
// line: a bidi text's rare path, kept from crowding `prepareImpl`'s inlining.
pragma(inline, false)
private void mergeCuts(ref Vec!uint tokens, scope const(uint)[] cuts) @safe pure nothrow @nogc
{
    size_t missing, j;
    foreach (c; cuts)
    {
        while (j < tokens.length && tokens[j] < c)
            ++j;
        missing += j == tokens.length || tokens[j] != c;
    }
    if (!missing)
        return;
    const old = tokens.length;
    tokens.length = old + missing;
    auto t = tokens[];
    // From the back: each token past a cut moves up past the cuts it lacks.
    size_t from = old, to = old + missing;
    foreach_reverse (c; cuts)
    {
        while (from && t[from - 1] > c)
            t[--to] = t[--from];
        if (!(from && t[from - 1] == c))
            t[--to] = c;
    }
}

@("text_layout.prepare.mergeCuts")
@safe pure nothrow @nogc unittest
{
    Vec!uint tokens;
    tokens ~= [0u, 2, 5, 9];
    uint[3] cuts = [1, 5, 7];
    mergeCuts(tokens, cuts[]);
    assert(tokens[] == [0u, 1, 2, 5, 7, 9]);
    mergeCuts(tokens, cuts[]);
    assert(tokens[] == [0u, 1, 2, 5, 7, 9]);
}

// Whether some item names patterns of its own (or none).
private bool hyphenatesItem(scope const(InlineItem)[] items) @safe pure nothrow @nogc
{
    foreach (ref it; items)
        if (it.hyphenation != HyphenationId.init)
            return true;
    return false;
}

// One more than the item that names language data `engine` does not have (or
// than 0, for the paragraph), or 0 when all are known.
pragma(inline, false)
private size_t unknownLanguage(ref const TextEngine engine, scope const(InlineItem)[] items, in PrepareOptions options)
    @safe pure nothrow @nogc
{
    bool known(HyphenationId id) => id == HyphenationId.init || id == HyphenationId.off || engine.has(id);
    if (!known(options.hyphenation) || options.words.valid && !engine.has(options.words))
        return 1;
    foreach (i, ref it; items)
        if (!known(it.hyphenation))
            return i + 1;
    return 0;
}

/*
The line opportunities of the scratch's tokens with what the paragraph's
language adds: the untailored algorithm's, under a line-break mode over the
tokens as that mode sees them, then breaks between the words of a word list.
Out of line, so a paragraph that names no language runs what it always did.
*/
pragma(inline, false)
private auto tailoredOpportunities(ref TextEngine engine, in PrepareOptions options) @safe nothrow @nogc
{
    auto s = &engine.scratch;
    const tokens = s.tokens[];
    const mode = options.lineBreak;
    bool substituted;
    if (mode == LineBreak.normal || mode == LineBreak.loose)
    {
        s.tailored.length = tokens.length;
        substituted = substituteIdeographs(tokens, s.tailored[], mode, options.chineseOrJapanese);
    }
    const r = lineOpportunities(substituted ? s.tailored[] : tokens, s.bounds[], s.lineBreak[]);
    if (r.status != UnicodeStatus.ok)
        return r;
    if (mode == LineBreak.loose)
        loosenPairs(s.tailored[], s.bounds[], options.chineseOrJapanese);
    else if (mode == LineBreak.anywhere)
        breakAnywhere(tokens, s.bounds[]);
    if (options.words.valid)
        breakWords(engine.wordList(options.words), tokens, s.bounds[], s.words);
    return r;
}

// Adds a segment of no tokens, a `softHyphen`, at each place the patterns of
// a segment's item let a word in it take a hyphen.
pragma(inline, false)
private void placeHyphens(ref TextEngine engine, scope const(InlineItem)[] items, in PrepareOptions options)
    @safe nothrow @nogc
{
    if (options.lineBreak == LineBreak.anywhere)
        return;
    auto s = &engine.scratch;
    s.hyphenTokens.clear(releaseStorage: false);
    foreach (seg; 0 .. s.segmentTokens.length - 1)
    {
        const from = s.segmentTokens[seg];
        const it = &items[s.tokenItem[from]];
        const id = it.hyphenation == HyphenationId.init ? options.hyphenation : it.hyphenation;
        // (A segment that holds a letter is text, but for a box or an atomic item.)
        if (engine.has(id) && !it.atomic && !it.nowrap && !it.box)
            hyphenateWords(engine.hyphenator(id), s.tokens[], from, s.segmentTokens[seg + 1], s.hyphens, (size_t k) {
                s.hyphenTokens ~= cast(uint) k;
            });
    }
    insertEmpty(s.segmentTokens, s.hyphenTokens[]);
}

// Adds a segment of no tokens at each of `at`, sorted tokens inside segments
// of `cuts`: each appears twice in it.
private void insertEmpty(ref Vec!uint cuts, scope const(uint)[] at) @safe pure nothrow @nogc
{
    if (!at.length)
        return;
    size_t from = cuts.length, to = from + 2 * at.length;
    cuts.length = to;
    foreach_reverse (k; at)
    {
        while (from && cuts[from - 1] > k)
            cuts[--to] = cuts[--from];
        cuts[--to] = k;
        cuts[--to] = k;
    }
}

@("text_layout.prepare.insertEmpty")
@safe pure nothrow @nogc unittest
{
    Vec!uint cuts;
    foreach (c; [0u, 5, 9])
        cuts ~= c;
    const uint[3] at = [2, 7, 8];
    insertEmpty(cuts, at[]);
    assert(cuts[] == [0u, 2, 2, 5, 7, 7, 8, 8, 9]);
}

// Whether `c` is a separator a line ends after in any white-space mode: one
// UAX #14 breaks after (class BK, and NEL), a vertical tab, U+0085, U+2028
// or U+2029, or one of the bidi paragraph separators U+001C to U+001E
// (`BidiClass.B`), which end a bidi paragraph and so its line (UAX #14
// reads them as combining marks). (A form feed, a newline and a carriage
// return are white space normalization already turned into a space or a
// newline.)
/*
What `prepareImpl`'s segmentation calls a hanging space separator's kind,
so that one is a segment of its own (though no line may break before it).
Its segment is `SegmentKind.text`, flagged `SegmentFlag.hangs`.
*/
private enum SegmentKind hangingText = cast(SegmentKind) ubyte.max;

/*
A space separator (general category Zs) that hangs at a line's end, as CSS
Text 3 §4.1.3 hangs "other space separators": those a line may break after
(UAX #14 class BA). U+0020 is a space segment of its own; U+00A0, U+2007
and U+202F glue (GL), so no line ends at one.
*/
private bool hangingSpace(dchar c) @safe pure nothrow @nogc
    => c >= 0x1680 && (c == 0x3000 || c >= 0x2000 && c <= 0x200A && c != 0x2007 || c == 0x1680 || c == 0x205F);

private bool mandatorySeparator(dchar c) @safe pure nothrow @nogc
    => c == 0x2029 || c == 0x2028 || c == 0x85 || c == '\v' || c >= 0x1C && c <= 0x1E;

// Whether `c` ends a bidi paragraph: UAX #9's class B.
private bool paragraphSeparator(dchar c) @safe pure nothrow @nogc
    => (c <= 0x85 || c == 0x2029) && bidiClass(c) == BidiClass.B;

private alias Scratch = typeof(TextEngine.scratch);

version (unittest)
{
    import sparkles.text_layout.font : fixedSetup, FontStack;
}

@("text_layout.prepare.words")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "hello  world\tagain", f).value == 5);
    assert(p.text == "hello world again"); // collapsed
    assert(p.kinds[1] == SegmentKind.space);
    assert(p.widths[0] == 25 && p.widths[1] == 5);
    assert(!(p.flags[0] & SegmentFlag.breakAfter) && p.flags[1] & SegmentFlag.breakAfter);
    assert(p.flags[0] & SegmentFlag.splittable);
    assert(p.clusterPrefix(0, 2) == 10 && p.clusterStart(0, 2) == 2);
    // Re-preparing reuses the value.
    assert(prepare(e, p, "a b", f).value == 3 && p.text == "a b");
}

///
@("text_layout.prepare.compact")
@system nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "a paragraph kept for long, words and words and words", f).hasValue);
    const before = p.bytes;
    p.compact();
    assert(p.bytes <= before && p.length == 19 && p.widths[0] == 5);
    assert(prepare(e, p, "prepared again", f).hasValue && p.text == "prepared again");
}

// Every array shares one block, sized to the paragraph: re-preparing a
// shorter one keeps it, a longer one replaces it, and `compact` trims a
// block kept from a longer paragraph without changing what it holds.
@("text_layout.prepare.oneBlock")
@system nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    enum long_ = "a paragraph long enough to need a larger block than the short one";
    assert(prepare(e, p, long_, f).hasValue);
    const longBytes = p.bytes;
    assert(longBytes < 64 * long_.length, "sized to what it holds");
    assert(prepare(e, p, "short one", f).value == 3 && p.bytes == longBytes);
    assert(p.text == "short one" && p.widths == [25f, 5, 15] && p.clusterPrefix(2, 2) == 10);
    p.compact();
    assert(p.bytes < longBytes);
    assert(p.text == "short one" && p.widths == [25f, 5, 15] && p.clusterPrefix(2, 2) == 10);
    assert(p.starts == [0, 5, 6, 9] && p.chunked);
    p.clear();
    assert(p.length == 0 && p.starts == [0] && p.text == "");
}

@("text_layout.prepare.views.compactIsSystem")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "abc", f).hasValue);
    const view = p.text;
    // `clear` keeps the storage: a view kept past it still points into the
    // paragraph's own live block.
    p.clear();
    assert(p.bytes >= 3 && p.text_.ptr is view.ptr);
    // `compact` would free it under the view, so `@safe` code cannot call it.
    static assert(!__traits(compiles, () @safe { p.compact(); }));
}

@("text_layout.prepare.preWrap")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    PrepareOptions o = { whiteSpace: WhiteSpace.preWrap };
    assert(prepare(e, p, "a  b\n\tc\r\nd", f, o).hasValue);
    assert(p.text == "a  b\n\tc\nd");
    with (SegmentKind)
        assert(p.kinds == [text, preservedSpace, text, hardBreak, tab, text, hardBreak, text]);
    assert(p.widths[1] == 10);
    assert(p.flags[3] & SegmentFlag.mandatory);
}

@("text_layout.prepare.cjkAndKeepAll")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "春天到了", f).value == 4); // UAX #14 breaks between ideographs
    PrepareOptions o = { wordBreak: WordBreak.keepAll };
    assert(prepare(e, p, "春天到了", f, o).value == 1);
}

@("text_layout.prepare.pieces")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "ab cd", f).hasValue);
    // One face, one level: each segment is one piece, kept without a Piece.
    assert(p.flags[0] & SegmentFlag.onePiece && p.pieceCount(0) == 1);
    const pc = p.piece(0, 0);
    assert(pc.start == 0 && pc.end == 2 && pc.width == 10 && pc.face == 0);
    assert(p.piece(1, 0).face == noFace && p.piece(1, 0).width == 5);
}

@("text_layout.prepare.sparseClusterEnds")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    // "abc" keeps no ends (one byte each); "déf" keeps them.
    assert(prepare(e, p, "abc déf", f).hasValue);
    assert(p.clusterStart(0, 2) == 2);
    assert(p.clusterStart(2, 1) == 5 && p.clusterStart(2, 2) == 7);
    assert(p.segmentText(2) == "déf" && p.clusterPrefix(2, 2) == 10);
}

@("text_layout.prepare.hyphens")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "hy­phen well-known", f).hasValue);
    assert(p.kinds[1] == SegmentKind.softHyphen && p.flags[1] & SegmentFlag.breakAfter);
    assert(p.segmentText(4) == "well-" && p.segmentText(5) == "known");
}

@("text_layout.prepare.inline.nowrap")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.layout : countLines, Cursor, LineRange, nextLine;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    // White space collapses across its edges, where lines may break as if
    // it were not there; none inside it, nor inside the word it is part of.
    InlineItem[3] items = [InlineItem.of("Ship ", f), InlineItem(" to @maya ", f, nowrap: true), InlineItem.of("'s note", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    assert(p.text == "Ship to @maya 's note");
    LineRange line;
    assert(nextLine(p, 60, Cursor.init, line) && line.width == 20, "Ship");
    assert(nextLine(p, 50, line.end, line) && line.width == 40, "to @maya");
    assert(nextLine(p, 50, line.end, line) && line.width == 35, "'s note");
    assert(p.minContent == 40);
    // Too long for its line, it splits as a word does; two side by side hold.
    assert(nextLine(p, 20, Cursor(2, 0), line) && line.width <= 20);
    InlineItem[2] both = [InlineItem("a b", f, nowrap: true), InlineItem(" c d", f, nowrap: true)];
    assert(prepareInline(e, p, both[]).hasValue);
    assert(p.minContent == 35 && countLines(p, 35) == 1 && countLines(p, 30) == 2);
}

@("text_layout.prepare.sourceOf")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    const(char)[][3] texts = ["  a \t b ", " ", " c\r\n d"];
    InlineItem[3] items = [InlineItem.of(texts[0], f), InlineItem.of(texts[1], f), InlineItem.of(texts[2], f)];
    foreach (ws; [WhiteSpace.normal, WhiteSpace.preLine, WhiteSpace.preWrap])
    {
        assert(prepareInline(e, p, items[], PrepareOptions(whiteSpace: ws)).hasValue);
        // Every letter is found where it was written, whatever went before it.
        size_t letters;
        foreach (i, ref info; p.itemInfo)
            foreach (at; info.start .. info.end)
            {
                const from = p.sourceOf(i, at, at + 1);
                assert(from[1] == from[0] + 1 && from[1] <= texts[i].length);
                if (p.text[at] > ' ')
                {
                    ++letters;
                    assert(texts[i][from[0]] == p.text[at]);
                }
                assert(p.sourceOf(i, info.start, at + 1)[1] == from[1]);
                assert(p.sourceOf(i, at, at)[0] == from[0]);
            }
        assert(letters == 4);
    }
    // One space for several: the first of them.
    assert(prepare(e, p, "a \t b", f).hasValue && p.sourceOf(0, 1, 2) == [1u, 2] && p.sourceOf(0, 2, 3) == [4u, 5]);
    assert(p.sourceOf(0, 3, 3) == [5u, 5]);
    // A sequence cut off at its item's end shows as U+FFFD, longer than itself.
    assert(prepareInline(e, p, [InlineItem.of("a\xE2", f), InlineItem.of("x", f)]).hasValue);
    assert(p.sourceOf(0, 1, 4) == [1u, 2] && p.sourceOf(0, 4, 4) == [2u, 2] && p.sourceOf(1, 4, 5) == [0u, 1]);
}

@("text_layout.prepare.preLine")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.layout : countLines, naturalWidth;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    const o = PrepareOptions(whiteSpace: WhiteSpace.preLine);
    assert(prepare(e, p, "  a \t b  \r\n  c\n\nd ", f, o).hasValue);
    assert(p.text == "a b\nc\n\nd ");
    assert(countLines(p, 100) == 4);
    InlineItem[2] items = [InlineItem.of("a \r", f), InlineItem.of("\n b", f)];
    assert(prepareInline(e, p, items[], o).hasValue && p.text == "a\nb", "a pair across items is one newline");
    items = [InlineItem.of("a ", f), InlineItem.of("\n b", f)];
    assert(prepareInline(e, p, items[], o).hasValue && p.text == "a \nb", "the space hangs before it");
    assert(p.itemInfo[0].end == p.itemInfo[1].start && countLines(p, 100) == 2 && naturalWidth(p) == 5);
    assert(p.itemInfo[0].end == p.itemInfo[1].start && countLines(p, 100) == 2 && naturalWidth(p) == 5);
}

@("text_layout.prepare.inline.atomicAndBox")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[4] items = [
        InlineItem.of("Ship ", f),
        InlineItem.of(" @maya ", f, true, 8),
        InlineItem.of("'s note ", f),
        InlineItem.object(20, f),
    ];
    assert(prepareInline(e, p, items[]).hasValue);
    assert(p.text == "Ship @maya's note ￼");
    assert(p.segmentText(2) == "@maya");
    assert(p.flags[2] & SegmentFlag.breakAfter); // either side of an atomic item
    assert(!(p.flags[2] & SegmentFlag.splittable));
    assert(p.kinds[$ - 1] == SegmentKind.box && p.widths[$ - 1] == 20);
    assert(p.itemOf(2) == 1);
}

@("text_layout.prepare.inline.atomicLeadingWhiteSpace")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    PrepareOptions o = { whiteSpace: WhiteSpace.preWrap };
    // An atomic item is one text segment whatever its first scalar: a
    // leading pre-wrap space, soft hyphen or zero-width space must not turn
    // the whole item into white space and drop its glyphs.
    foreach (text; [" foo", "­foo", "​foo"])
    {
        InlineItem[2] items = [InlineItem.of("a", f), InlineItem.of(text, f, true)];
        assert(prepareInline(e, p, items[], o).value == 2);
        assert(p.kinds[1] == SegmentKind.text && p.segmentText(1) == text);
        assert(p.widths[1] == 20 && p.piece(1, 0).face == 0);
        assert(!(p.flags[1] & SegmentFlag.splittable));
    }
}

@("text_layout.prepare.bidi")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "abc אבג def", f).hasValue);
    assert(p.hasBidi && p.baseLevel == 0);
    assert(p.piece(2, 0).level == 1 && p.pieceCount(2) == 1);
    assert(prepare(e, p, "שלום world", f).hasValue);
    assert(p.baseLevel == 1);
    PrepareOptions measureOnly = { resolveBidi: false };
    assert(prepare(e, p, "abc אבג def", f, measureOnly).hasValue && !p.hasBidi);
}

@("text_layout.prepare.errors")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "x", Font.init).error.kind == LayoutErrorKind.emptyStack);
    Font bad = f;
    bad.size = -1;
    assert(prepare(e, p, "x", bad).error.kind == LayoutErrorKind.invalidArgument);
    assert(p.length == 0);
}

/*
Whether `clusterSegment` cuts `text` (one segment, levels varied per
scalar) as `byGraphemeCluster` and `faceForCached` do cluster by cluster, a
bidi control taking the face of the cluster before it, or after it at the
segment's start: the tests' oracle for its shortcuts. A template outside
`version (unittest)`, as `fixedSetup` is.
*/
package bool clustersMatchReference()(ref TextEngine e, in Font font, scope const(char)[] text)
in (text.length)
{
    auto s = &e.scratch;
    s.tokens.length = text.length;
    const dec = decodePrefix(text, s.tokens[], UtfMode.replacement);
    s.tokens.length = dec.written;
    s.levels.length = dec.written;
    foreach (k, ref l; s.levels[])
        l = cast(ubyte) (k * 7 % 3);
    s.clusters.clear(releaseStorage: false);
    clusterSegment(e, text, font, 0, s.tokens[], s.levels[]);
    const tokens = s.tokens[], levels = s.levels[], got = s.clusters[];
    size_t tok, i;
    uint at;
    ubyte before = ubyte.max; // the face of the last cluster not a control
    foreach (c; byGraphemeCluster(text))
    {
        while (tok + 1 < tokens.length && tokens[tok + 1].start <= at)
            ++tok;
        at += cast(uint) c.slice.length;
        ubyte face = e.faceForCached(font, c.slice);
        if (!bidiControl(c.slice))
            before = face;
        else if (before != ubyte.max)
            face = before;
        else // a leading control: the face of the first cluster after the controls
        {
            const(char)[] rest = text[at .. $];
            foreach (d; byGraphemeCluster(rest))
                if (!bidiControl(d.slice))
                {
                    face = e.faceForCached(font, d.slice);
                    break;
                }
        }
        if (i >= got.length || got[i] != ClusterSlot(at, face, levels[tok]))
            return false;
        ++i;
    }
    return i == got.length;
}

@("text_layout.prepare.clusterSegment.matchesGraphemeRange")
@safe nothrow @nogc unittest
{
    TextEngine e;
    const text = e.fixedFace(500).value;
    const emoji = e.fixedFace(600, 1000, FaceRole.emoji).value;
    static immutable string[] samples = [
        "a", "word", "a-b.c!", "tab\there", "é́x", "x́", "́x",
        "🇺🇸🇫🇷🇩", "👨‍👩‍👧x", "☺️✅", "क्षि", "ष्ट्र", "अ॑", "春天到了",
        "한국어", "각", "مرحبا", "a\x1b[31mred\x1b[0m", "\x1b", "x\r\ny",
        "\xFF\xFEab\xC3", "c\xE2\x82", "a‍b", "؀A", "a\u202A\u202C🚀", "\u200F🚀a", "\u2067\u2069", "🚀\x1b\u200Ea",
    ];
    foreach (stack; [FontStack(text, emoji), FontStack(emoji, text), FontStack(text)])
        foreach (sample; samples)
            assert(clustersMatchReference(e, Font(stack, 16), sample), sample);
}

@("text_layout.prepare.revision")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared a, b;
    assert(a.revision == 0);
    assert(prepare(e, a, "one", f).hasValue && prepare(e, b, "one", f).hasValue);
    // Every preparation is a revision of its own, even of the same text.
    assert(a.revision && b.revision && a.revision != b.revision);
    const first = a.revision;
    assert(prepare(e, a, "two", f).hasValue && a.revision != first);
    a.clear();
    assert(a.revision == 0);
}

// Every UAX #9 paragraph separator (`BidiClass.B`) ends a bidi paragraph,
// not only a newline: U+2029 in front of right-to-left text is no longer
// handed to base inside a paragraph, which base rejects. Each paragraph
// finds its own direction, and starts a segment of its own. The separator
// is a forced break, U+001C to U+001E (which UAX #14 reads as combining
// marks) as much as U+2029: a segment of its own that ends its line, takes
// no room and shows nothing, in greedy and optimal layout.
@("text_layout.prepare.bidiParagraphSeparators")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.justify : OptimalBreaker;
    import sparkles.text_layout.layout : Cursor, LineRange, lineText, naturalWidth, nextLine;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    OptimalBreaker kp;
    foreach (text; ["a\u2029אב", "a\u0085אב", "a\x1Cאב", "a\x1Dאב", "a\x1Eאב"])
    {
        const r = prepare(e, p, text, f);
        assert(r.hasValue, text);
        const last = p.length - 1;
        assert(p.baseLevelAt(0) == 0 && p.baseLevelAt(last) == 1, text);
        assert(p.segmentText(last) == "אב", text);
        assert(r.value == 3 && p.kinds[1] == SegmentKind.hardBreak && p.widths[1] == 0, text);
        LineRange first, second;
        assert(nextLine(p, 100, Cursor.init, first) && first.forced && first.width == 5, text);
        assert(nextLine(p, 100, first.end, second) && lineText(p, second) == "אב", text);
        assert(lineText(p, first) == "a" && naturalWidth(p) == 10, text);
        const lines = kp.breakLines(p, 100).value;
        assert(lines.length == 2 && lines[0].range.forced && lines[0].range.width == 5, text);
        assert(lineText(p, lines[0].range) == "a" && lineText(p, lines[1].range) == "אב", text);
        foreach (ws; [WhiteSpace.normal, WhiteSpace.preWrap])
        {
            assert(prepare(e, p, text, f, PrepareOptions(whiteSpace: ws)).value == 3, text);
            assert(nextLine(p, 100, Cursor.init, first) && lineText(p, first) == "a", text);
        }
    }
    LineRange line;
    assert(prepare(e, p, "a\u2029אב", f).hasValue);
    // The separator is a segment of its own, which ends the first line.
    assert(nextLine(p, 1000, Cursor.init, line) && line.end.segment == 2, "U+2029 is a mandatory break");
}

// A tab advances to the next stop past the pen however small the interval:
// the stop's index is never narrowed to an `int` it overflows. A tab size
// that is not a finite non-negative number is rejected.
@("text_layout.prepare.tinyTabStops")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.layout : Cursor, LineRange, naturalWidth, nextLine;
    import sparkles.text_layout.paint : LineRun, lineRuns;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    auto options = PrepareOptions(whiteSpace: WhiteSpace.preWrap, tabSize: 1e-10);
    assert(prepare(e, p, "a\tb", f, options).hasValue);
    LineRange line;
    assert(nextLine(p, 1000, Cursor.init, line));
    assert(line.width >= 10 && line.width < 10.1, "the tab ends just past the pen");
    assert(naturalWidth(p) == line.width);
    float bx = -1;
    const w = lineRuns!((LineRun r) { if (r.text == "b") bx = r.x; })(p, line);
    assert(w == line.width && bx >= 5 && bx < 5.1);
    foreach (bad; [float.nan, -1, float.infinity, 1e38])
    {
        options.tabSize = bad;
        const r = prepare(e, p, "a\tb", f, options);
        assert(r.hasError && r.error.kind == LayoutErrorKind.invalidArgument);
    }
}

// A run of one face and level that holds two scripts is shaped a script at
// a time, as a shaper takes one script a call (its first strong scalar's):
// "a" and "कि" apart, so the vowel sign is placed as Devanagari places it.
// Where they part is a shaping seam, so paint draws each as a run of its
// own. Common and inherited scalars (punctuation, marks) join the run they
// are in. Hiragana and katakana, one OpenType script (`kana`), are one run;
// ideographs (`hani`) beside them are a run of their own.
@("text_layout.prepare.scriptRunsShapeApart")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.layout : Cursor, LineRange, nextLine;
    import sparkles.text_layout.paint : LineRun, lineRuns;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[1] items = [InlineItem.of("aकि", f, true)];
    assert(prepareInline(e, p, items[]).value == 1);
    assert(p.clusterCount(0) == 2 && p.nextShapingSeam(0, 0, 2) == 1);
    assert(p.pieceCount(0) == 1 && p.widths[0] == 15 && p.clusterPrefix(0, 1) == 5);
    LineRange line;
    assert(nextLine(p, 1000, Cursor.init, line));
    static immutable string[2] runs = ["a", "कि"];
    static immutable float[2] xs = [0, 5];
    size_t n;
    bool same = true;
    lineRuns!((LineRun r) {
        same &= n < 2 && r.text == runs[n] && r.x == xs[n];
        ++n;
    })(p, line);
    assert(n == 2 && same);

    // Common scalars join the run they lead or follow.
    items = [InlineItem.of("(a.कि)", f, true)];
    assert(prepareInline(e, p, items[]).hasValue && p.clusterCount(0) == 5);
    assert(p.nextShapingSeam(0, 0, 5) == 3 && p.nextShapingSeam(0, 3, 5) == 5);
    // Kana and ideographs kept together shape in their own OpenType
    // scripts (`kana`, `hani`), a run each; hiragana and katakana, both
    // `kana`, together.
    assert(prepare(e, p, "ひら漢字カナ", f, PrepareOptions(wordBreak: WordBreak.keepAll)).value == 1);
    assert(p.clusterCount(0) == 6 && p.nextShapingSeam(0, 0, 6) == 2);
    assert(p.nextShapingSeam(0, 2, 6) == 4 && p.nextShapingSeam(0, 4, 6) == 6);
    assert(prepare(e, p, "ひらカナ", f, PrepareOptions(wordBreak: WordBreak.keepAll)).value == 1);
    assert(p.nextShapingSeam(0, 0, 4) == 4);
    // The groups found without a lookup are the table's.
    foreach (dchar c; 0x80 .. 0x2070)
        if (c >= 0xC0 && c <= 0x24F || c >= 0x2000)
        {
            const sc = script(c);
            const expected = sc == Script.Zyyy || sc == Script.Zinh || sc == Script.Zzzz ? 0 : sc + 1;
            assert(scriptGroup(c) == expected);
        }
}

// Arabic-Indic numbers (bidi class AN) are resolved even where nothing is
// right to left: a neutral between two of them resolves to R (UAX #9 N1),
// and `١-٢` is drawn `٢-١`. Each line comes out in the visual order base's
// resolver gives it.
@("text_layout.prepare.arabicNumbersResolveBidi")
@safe nothrow @nogc unittest
{
    import sparkles.base.text.bidi : BidiCell;
    import sparkles.text_layout.layout : Cursor, LineRange, nextLine;
    import sparkles.text_layout.paint : LineRun, lineRuns;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    foreach (text; ["١-٢", "x١-٢y", "١٢/٣", "a١+٢", "٠"])
    {
        // Base's visual order, scalar by scalar.
        UtfToken[8] tokens;
        const n = decodePrefix(text, tokens[], UtfMode.replacement).written;
        BidiCell[8] cells;
        size_t[8] sequence, visual;
        auto ws = BidiWorkspace(cells[0 .. n], sequence[0 .. n], visual[0 .. n]);
        const r = resolveBidiParagraph(tokens[0 .. n], BidiDirection.automatic, ws);
        assert(r.outcome.status == UnicodeStatus.ok);
        char[32] expected;
        size_t m;
        foreach (k; r.paragraph.visualToLogical)
            foreach (c; text[tokens[k].start .. tokens[k].end])
                expected[m++] = c;

        // Ours: the runs left to right, each right-to-left one read backwards.
        assert(prepare(e, p, text, f).hasValue, text);
        LineRange line;
        assert(nextLine(p, 1000, Cursor.init, line), text);
        char[32] got;
        size_t g;
        lineRuns!((LineRun run) {
            if (!run.rtl)
            {
                got[g .. g + run.text.length] = run.text[];
                g += run.text.length;
                return;
            }
            UtfToken[8] scalars;
            const s = decodePrefix(run.text, scalars[], UtfMode.replacement).written;
            foreach_reverse (ref t; scalars[0 .. s])
                foreach (c; run.text[t.start .. t.end])
                    got[g++] = c;
        })(p, line);
        assert(got[0 .. g] == expected[0 .. m], text);
    }
}

// Items are decoded apart: a malformed sequence an item ends with never
// joins the next item's bytes into a scalar. `"\xC3"` and `"\xA9"` are two
// U+FFFD, each in its own item's segment and font, never one `é` in the
// first's.
@("text_layout.prepare.inline.malformedItemEdges")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const g = Font(f.stack, 20);
    Prepared p;
    foreach (atomic; [false, true])
    {
        InlineItem[3] items = [InlineItem.of("a\xC3", f, atomic, 3), InlineItem.of("\xA9b", g, atomic, 4),
            InlineItem.of("\xE2\x82", f, atomic)];
        assert(prepareInline(e, p, items[]).hasValue);
        size_t[3] segmentsOf;
        foreach (i; 0 .. p.length)
        {
            const item = p.itemOf(i);
            ++segmentsOf[item];
            assert(p.starts[i] >= p.itemInfo[item].start && p.starts[i + 1] <= p.itemInfo[item].end,
                "a segment inside its item");
        }
        assert(segmentsOf[0] && segmentsOf[1] && segmentsOf[2], "every item has its segments");
        float total = 0;
        foreach (w; p.widths)
            total += w;
        // U+FFFD is measured twice as wide as a letter.
        assert(total == (5 + 10) + (20 + 10) + 10, "U+FFFD in each item, in the item's font");
    }
}

// A forced break inside an atomic item ends its line there, as anywhere
// else, whether or not bidi levels were resolved: the item is laid out whole
// between its forced breaks, and the separator is a segment of its own that
// takes no room and shows nothing.
@("text_layout.prepare.inline.atomicForcedBreaks")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.layout : Cursor, LineRange, lineText, nextLine;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    foreach (text; ["a\x1Cב", "a\u2029ב", "a\x1Cb", "a\x1Db", "a\u2029b", "a\u2028b", "a\u0085b", "a\vb"])
    foreach (bidi; [true, false])
    foreach (ws; [WhiteSpace.normal, WhiteSpace.preWrap])
    {
        InlineItem[1] items = [InlineItem.of(text, f, true)];
        const r = prepareInline(e, p, items[], PrepareOptions(whiteSpace: ws, resolveBidi: bidi));
        assert(r.hasValue && r.value == 3, text);
        static immutable SegmentKind[3] kinds = [SegmentKind.text, SegmentKind.hardBreak, SegmentKind.text];
        assert(p.kinds == kinds[], text);
        assert(p.widths[1] == 0 && p.flags[1] & SegmentFlag.mandatory, text);
        LineRange first, second;
        assert(nextLine(p, 100, Cursor.init, first) && first.forced && first.width == 5, text);
        assert(lineText(p, first) == "a", text);
        assert(nextLine(p, 100, first.end, second) && second.width == 5, text);
    }
    // A pre-wrap newline too.
    InlineItem[1] items = [InlineItem.of("a\nb", f, true)];
    assert(prepareInline(e, p, items[], PrepareOptions(whiteSpace: WhiteSpace.preWrap)).value == 3);
    assert(p.kinds[1] == SegmentKind.hardBreak);
}

// `TextEngine.width` shapes a run a script at a time, as preparation does:
// "aकि" is measured as "a" and "कि", two calls. Kana and ideographs, which
// shape in other OpenType scripts (`kana`, `hani`), part too.
@("text_layout.prepare.widthShapesScriptRunsApart")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const face = &e.face(f.stack.primary);
    assert(e.width(f, "aकि") == 15 && face.cachedRuns == 2, "a run a script");
    assert(e.width(f, "(a.कि)") == 30 && face.cachedRuns == 4, "common scalars join their run");
    assert(e.width(f, "ひら漢字カナ") == 60 && face.cachedRuns == 7, "kana and Han apart");
    assert(e.width(f, "ひらカナ") == 40 && face.cachedRuns == 8, "hiragana and katakana together");
    assert(e.width(f, "word") == 20 && face.cachedRuns == 9);
}

// A CR LF pair split across two pre-wrap items is one break, as in one item.
@("text_layout.prepare.inline.crlfAcrossItems")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    const o = PrepareOptions(whiteSpace: WhiteSpace.preWrap);
    InlineItem[2] items = [InlineItem.of("a\r", f), InlineItem.of("\nb", f)];
    assert(prepareInline(e, p, items[], o).hasValue);
    assert(p.text == "a\nb");
    // An empty item between them keeps the pair; an object parts it.
    InlineItem[3] three = [InlineItem.of("a\r", f), InlineItem.of("", f), InlineItem.of("\nb", f)];
    assert(prepareInline(e, p, three[], o).hasValue);
    assert(p.text == "a\nb");
    three[1] = InlineItem.object(5, f);
    assert(prepareInline(e, p, three[], o).hasValue);
    assert(p.text == "a\n￼\nb");
}

// While `TextEngine.glyphCapture` is set, preparation hands it every glyph it
// measured with, at its byte offset in the prepared text: as wide, together,
// as the text segments measured. (White space is not shaped: no glyph.)
@("text_layout.prepare.glyphCapture")
@system nothrow unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar
    float total = 0;
    uint[8] at;
    size_t n;
    e.glyphCapture = (uint offset, FaceId, float scale, in ClusterGlyph g) @safe nothrow @nogc {
        total += g.advance * scale;
        if (n < at.length)
            at[n] = offset;
        ++n;
    };
    Prepared p;
    assert(prepare(e, p, "ab  cd", f).hasValue && p.text == "ab cd");
    e.glyphCapture = null;
    assert(n == 4 && at[0 .. 4] == [0, 1, 3, 4] && total == 20);
    assert(total == p.widths[0] + p.widths[2]);
}
