/**
Faces, fallback stacks, and the engine that owns them.

A $(LREF TextEngine) owns up to $(LREF TextEngine.maxFaces) faces, each one
face of a font file at one point of its design space (variable-font
coordinates), shaped through `sparkles:font`'s engine. A face measures in
$(B design units): a width it caches holds at every pixel size, so a
paragraph prepared at 16 px and again at 20 px shapes each word once.

A $(LREF FontStack) is a primary face and its fallbacks, chosen per grapheme
cluster by coverage; a $(LREF Font) is a stack at a pixel size with an
optional letter spacing, the value an inline item names. Both are plain
values of face ids: they hold no pointers, and copy freely.

A fixed-advance face measures every scalar at a constant advance without a
file: the deterministic stand-in tests and benchmarks use, the counterpart of
pretext's injected `OffscreenCanvas`.

Everything here is `nothrow @nogc`; failures are $(LREF LayoutResult)s.
*/
module sparkles.text_layout.font;

import sparkles.base.expected : err;
import sparkles.base.text.errors : NoGcHook;
import sparkles.base.text.grapheme : byGraphemeCluster;
import sparkles.base.text.hyphenation : HyphenationIdentity;
import sparkles.base.text.unicode_tables : script, Script;
import sparkles.base.text.utf : decodeToken, UtfMode, UtfTokenKind;
import sparkles.base.unique : makeUnique, Unique;
import sparkles.font.cluster_shaping : ClusterDirection, ClusterGlyph, ClusterShaper, ClusterShapeStatus,
    closeClusterShaper, hiddenByShaping, maxClusterGlyphs, openClusterShaper, shapeCluster;
import sparkles.font.cmap : CharMap, charMap;
import sparkles.font.errors : FontError, Tag;
import sparkles.font.face : Face, openFace;
import sparkles.font.instance : Instance, InstanceSize, instance, UserCoordinate;
import sparkles.font.tables : hhea;
import sparkles.font.units : Ppem;

import sparkles.text_layout.errors : LayoutErrorKind, LayoutResult, layoutErr, layoutOk;
import sparkles.text_layout.hyphenate : HyphenationMinima, Hyphenator;
import sparkles.text_layout.run_cache : CachedRun, ClusterFlag, RunCache, runHash, RunOutcome, Vec;
import sparkles.text_layout.word_list : WordList;

/// A face of a `TextEngine`.
struct FaceId
{
    ubyte value = ubyte.max;

    /// Whether this names a face at all.
    bool valid() const @safe pure nothrow @nogc => value != ubyte.max;
}

/**
Hyphenation patterns of a `TextEngine` (`openHyphenation`). The initial value
is no patterns of its own: a paragraph's item takes the paragraph's, and a
paragraph hyphenates nothing.
*/
struct HyphenationId
{
    ubyte value = ubyte.max;

    /// No hyphenation, for an item in a paragraph that has some.
    enum HyphenationId off = HyphenationId(ubyte.max - 1);
}

/// A word list of a `TextEngine` (`openWordList`); the initial value is none.
struct WordListId
{
    ubyte value = ubyte.max;

    /// Whether this names a list at all.
    bool valid() const @safe pure nothrow @nogc => value != ubyte.max;
}

/// A face's vertical metrics, in design units (`hhea`).
struct FaceMetrics
{
    int ascender;  /// above the baseline, positive
    int descender; /// below the baseline, positive
    int lineGap;   /// extra leading the face recommends
}

/// How a face is used beyond plain coverage.
enum FaceRole : ubyte
{
    text,
    /// Preferred for clusters that ask for emoji presentation.
    emoji,
}

/// The most variation coordinates a face keeps.
enum maxFaceCoordinates = 8;

/**
One face at one instance. Owned by a `TextEngine` at a stable address (its
shaper points at its instance); read through `TextEngine.face`.
*/
struct FlowFace
{
    private const(ubyte)[] bytes_;
    private uint index_;
    private Face face_;
    private Instance instance_;
    private CharMap cmap_;
    private bool hasCmap_;
    private ClusterShaper* shaper_;
    private ushort unitsPerEm_ = 1000;
    private FaceMetrics metrics_;
    private double fixedAdvance_ = double.nan;
    private FaceRole role_;
    private ulong contentHash_;
    private UserCoordinate[maxFaceCoordinates] coordinates_;
    private ubyte coordinateCount_;
    // Measured runs, shaped left to right ([0]) and right to left ([1]).
    private RunCache[2] cache_;
    // Bit `c` set when the face covers ASCII scalar `c` (`covers`, cached).
    private ulong[2] asciiCovered_;
    // The run being measured's outcome, and the cause of the last failure.
    private RunOutcome outcome_;
    private FontError shapingError_;
    // A run measured other than `shaped`, which the cache does not keep:
    // its cluster table, valid until the next `measure`.
    private Vec!uint spareEnds_;
    private Vec!float spareAdvances_;
    private Vec!ubyte spareFlags_;
    // While `glyphs` runs: where each shaping call's glyphs go (null otherwise).
    private GlyphSink glyphSink_;

    @disable this(this);

    ~this() @safe nothrow @nogc
    {
        // The shaper is this face's own, opened by `openFace`; nothing else
        // closes it.
        if (shaper_ !is null)
            () @trusted { closeClusterShaper(shaper_); }();
        shaper_ = null;
    }

    @safe pure nothrow @nogc
    {
        /// The design units per em.
        ushort unitsPerEm() const => unitsPerEm_;
        /// The face's vertical metrics, in design units.
        FaceMetrics metrics() const => metrics_;
        /// The bytes the face was opened from (empty for a fixed-advance face).
        const(ubyte)[] bytes() const => bytes_;
        /// The face index within its file.
        uint index() const => index_;
        /// The variation coordinates the face was opened at.
        const(UserCoordinate)[] coordinates() const return => coordinates_[0 .. coordinateCount_];
        /// A hash of (bytes, index, coordinates) that samples the bytes (their
        /// length and first and last 4 KiB): equal for two same-length files
        /// that differ only between, so it keys a face with its storage, not
        /// content wherever it is (a renderer given it must not match other
        /// storage by it, as `VulkanCanvas.flowFace` does not).
        ulong contentHash() const => contentHash_;
        /// How the face is used.
        FaceRole role() const => role_;
        /// Whether this is a fixed-advance stand-in.
        bool isFixed() const => fixedAdvance_ == fixedAdvance_;
        /// Distinct runs measured so far (in each direction).
        size_t cachedRuns() const => cache_[0].length + cache_[1].length;
        /// Bytes the measured-width cache holds.
        size_t cacheBytes() const => cache_[0].bytes + cache_[1].bytes;
        /// Why the shaping engine last failed a run of this face (a
        /// `RunOutcome.failed` measurement); `FontError.init` if it never has.
        FontError shapingError() const => shapingError_;

        /// Whether the face maps `cp` (a scalar shaping hides,
        /// `hiddenByShaping`, counts as mapped).
        bool covers(dchar cp) const
        {
            if (isFixed || hiddenByShaping(cp))
                return true;
            return hasCmap_ && cmap_.glyph(cp) != 0;
        }

        /// Whether the face maps ASCII scalar `c` (`covers`, without a lookup).
        bool coversAscii(char c) const
        in (c < 0x80)
        {
            pragma(inline, true);
            return ((asciiCovered_[c >> 6] >> (c & 63)) & 1) != 0;
        }

        /// Whether the face maps every scalar of `cluster`, each malformed
        /// sequence read as U+FFFD, as it is shaped and drawn.
        bool coversCluster(scope const(char)[] cluster) const
        {
            while (cluster.length)
            {
                const d = decodeToken(cluster, UtfMode.replacement);
                const cp = d.token.kind == UtfTokenKind.scalar ? d.token.scalar : dchar(0xFFFD);
                if (!covers(cp))
                    return false;
                cluster = cluster[d.result.consumed ? d.result.consumed : 1 .. $];
            }
            return true;
        }
    }

    /**
    Measures `text`, a run this face covers, as shaped left to right, or
    right to left with `rtl` (as a painter draws a run at an odd bidi level,
    mirrored brackets and all): its advance and, when it holds more than
    one grapheme cluster, each cluster's end and cumulative advance, in
    design units, and its `ClusterFlag`s: whether shaping joins it to the
    next (HarfBuzz's unsafe-to-break), and whether a shaping call ended
    after it. Malformed UTF-8 is shaped as U+FFFD, as a painter
    decoding with replacement draws it. Cached by text and direction; the
    view is valid until the face measures another run.

    Its `outcome` is `shaped` but for two cases, neither cached: a grapheme
    cluster no shaping call takes (`unshapedCluster`, measured at half an
    em, as a painter draws it unshaped), and a run the engine failed
    (`failed`, `shapingError` saying why), whose advance means nothing.
    */
    CachedRun measure(scope const(char)[] text, bool rtl = false) @safe nothrow @nogc
    {
        const hash = runHash(text);
        auto cache = &cache_[rtl];
        CachedRun hit;
        if (cache.find(text, hash, hit))
            return hit;
        outcome_ = RunOutcome.shaped;
        enum inlineClusters = 64;
        uint[inlineClusters] endsInline;
        float[inlineClusters] advInline;
        ubyte[inlineClusters] flagsInline;
        Vec!uint endsHeap;
        Vec!float advHeap;
        Vec!ubyte flagsHeap;
        size_t count;
        void record(uint end, float advance, ubyte flags) @safe nothrow @nogc
        {
            if (count < inlineClusters && !endsHeap.length)
            {
                endsInline[count] = end;
                advInline[count] = advance;
                flagsInline[count] = flags;
            }
            else
            {
                if (!endsHeap.length)
                {
                    endsHeap ~= endsInline[0 .. count];
                    advHeap ~= advInline[0 .. count];
                    flagsHeap ~= flagsInline[0 .. count];
                }
                endsHeap ~= end;
                advHeap ~= advance;
                flagsHeap ~= flags;
            }
            ++count;
        }
        const total = isFixed ? measureFixed(text, &record) : measureShaped(text, rtl, &record);
        const(uint)[] ends = endsHeap.length ? endsHeap[] : endsInline[0 .. count];
        const(float)[] adv = advHeap.length ? advHeap[] : advInline[0 .. count];
        const(ubyte)[] flags = flagsHeap.length ? flagsHeap[] : flagsInline[0 .. count];
        if (count <= 1)
        {
            ends = null;
            adv = null;
            flags = null;
        }
        if (outcome_ == RunOutcome.shaped)
            return cache.insert(text, hash, total, ends, adv, flags);
        // Not kept: measured again when asked again, so a failure is never
        // read back as a width.
        spareEnds_.clear(releaseStorage: false);
        spareAdvances_.clear(releaseStorage: false);
        spareFlags_.clear(releaseStorage: false);
        spareEnds_ ~= ends;
        spareAdvances_ ~= adv;
        spareFlags_ ~= flags;
        return CachedRun(total, spareEnds_[], spareAdvances_[], spareFlags_[], outcome_);
    }

    /**
    The glyphs `measure` shapes `text` into, in the same shaping calls (a
    call whose glyphs overflow split in the same halves), each with its
    source byte offset in `text`, in design units: what a painter draws so
    that a run is drawn as it was measured, never shaped again on its own.
    A run shaped alone can shape differently from the same bytes measured
    inside a longer run: a mark loses its base (a dotted circle), a pair
    its kerning. A fixed-advance face gives a glyph per scalar, its id the
    scalar. A cluster measured at half an em (unshaped, or in a call the
    engine failed) gives glyph 0 (`.notdef`) that wide, so the glyphs
    always advance as far as `measure` says. Not cached: a preparation asks
    once per piece.
    */
    void glyphs(scope const(char)[] text, bool rtl, scope GlyphSink sink) @safe nothrow @nogc
    {
        if (isFixed)
        {
            uint at;
            foreach (c; byGraphemeCluster(text))
            {
                for (size_t i = 0; i < c.slice.length;)
                {
                    const d = decodeToken(c.slice[i .. $], UtfMode.replacement);
                    const cp = d.token.scalar;
                    const adv = (cp >= 0x2E80 && cp < 0xFFFF) || cp >= 0x1F000 ? 2 * fixedAdvance_ : fixedAdvance_;
                    sink(ClusterGlyph(cp, adv, 0, 0, at));
                    i += d.result.consumed ? d.result.consumed : 1;
                }
                at += cast(uint) c.slice.length;
            }
            return;
        }
        // The sink lives for this call only: cleared before returning.
        () @trusted { glyphSink_ = sink; }();
        scope (exit) glyphSink_ = null;
        const outcome = outcome_;
        cast(void) measureShaped(text, rtl, (uint, float, ubyte) {});
        outcome_ = outcome;
    }

    ///
    @("text_layout.font.FlowFace.glyphs")
    @safe nothrow @nogc unittest
    {
        TextEngine e;
        const id = e.fixedFace(500).value;
        // A fixed face's glyphs are its scalars, each with its byte offset.
        uint[4] ids, at;
        double advance = 0;
        size_t n;
        e.face(id).glyphs("ab c", false, (in ClusterGlyph g) {
            ids[n] = g.glyph;
            at[n++] = g.cluster;
            advance += g.advance;
        });
        assert(n == 4 && ids == [uint('a'), 'b', ' ', 'c'] && at == [0, 1, 2, 3]);
        assert(advance == e.face(id).measure("ab c").advance); // as far as measurement went
    }

    private void cacheAsciiCoverage() @safe pure nothrow @nogc
    {
        asciiCovered_[] = 0;
        foreach (c; 0 .. 0x80)
            if (covers(c))
                asciiCovered_[c >> 6] |= 1UL << (c & 63);
    }

    private alias Record = void delegate(uint, float, ubyte) @safe nothrow @nogc;

    private double measureFixed(scope const(char)[] text, scope Record record) const @safe nothrow @nogc
    {
        double pen = 0;
        uint at;
        foreach (c; byGraphemeCluster(text))
        {
            // Every scalar advances, a mark or a vowel sign too (as a
            // canvas measuring scalar by scalar would): `कि` is two.
            for (size_t i = 0; i < c.slice.length;)
            {
                const d = decodeToken(c.slice[i .. $], UtfMode.replacement);
                const cp = d.token.scalar;
                pen += (cp >= 0x2E80 && cp < 0xFFFF) || cp >= 0x1F000 ? 2 * fixedAdvance_ : fixedAdvance_;
                i += d.result.consumed ? d.result.consumed : 1;
            }
            at += cast(uint) c.slice.length;
            record(at, cast(float) pen, 0);
        }
        return pen;
    }

    // Shapes in calls of whole clusters (`shapingCallEnd`'s), found in one
    // pass over the run, attributing each glyph's advance to the cluster
    // holding its source byte. A cluster joins the one before when no glyph
    // starts at it (a ligature spans both) or the engine flags one that
    // does unsafe to break (kerning, cursive joining); each call's last
    // cluster is flagged `callEnd`.
    private double measureShaped(scope const(char)[] text, bool rtl, scope Record record) @safe nothrow @nogc
    {
        const direction = rtl ? ClusterDirection.rtl : ClusterDirection.ltr;
        double pen = 0;
        uint[maxClusterGlyphs] ends;
        size_t n, scalars;
        uint start, end;
        foreach (c; byGraphemeCluster(text))
        {
            const cps = scalarsIn(c.slice);
            if (n && !callTakes(n + 1, end + c.slice.length - start, scalars + cps))
            {
                pen = measureCall(text, start, ends[0 .. n], direction, pen, record);
                start = end;
                n = scalars = 0;
            }
            end += cast(uint) c.slice.length;
            ends[n++] = end;
            scalars += cps;
        }
        if (n)
            pen = measureCall(text, start, ends[0 .. n], direction, pen, record);
        return pen;
    }

    // Shapes `text`, which holds malformed UTF-8, as decoding it with
    // replacement reads it: each malformed sequence as U+FFFD. Each glyph's
    // cluster is mapped back to its offset in `text`. 0 when `text` is well
    // formed (its failure was another, `status` and `cause` left as they
    // were), too long, or shaping fails, `status` and `cause` saying why.
    private size_t shapeReplaced(scope const(char)[] text, ClusterDirection direction,
        scope ClusterGlyph[] glyphs, ref ClusterShapeStatus status, ref FontError cause) @safe nothrow @nogc
    {
        enum maxBytes = 3 * maxClusterGlyphs / 2;
        if (text.length > maxBytes)
            return 0;
        char[3 * maxBytes] replaced; // U+FFFD is three bytes, one malformed byte one
        uint[3 * maxBytes] from;
        size_t m;
        bool malformed;
        for (size_t i; i < text.length;)
        {
            const d = decodeToken(text[i .. $], UtfMode.replacement);
            const used = d.result.consumed ? d.result.consumed : 1;
            const ok = d.token.kind == UtfTokenKind.scalar;
            const bytes = ok ? text[i .. i + used] : "�";
            malformed |= !ok;
            foreach (b; bytes)
            {
                replaced[m] = b;
                from[m++] = cast(uint) i;
            }
            i += used;
        }
        if (!malformed)
            return 0;
        // `shaper_` is this face's live shaper, writing at most `glyphs.length`,
        // and `cause` the `FontError` it fills.
        const got = () @trusted {
            return shapeCluster(shaper_, replaced[0 .. m], unitsPerEm_, 1, glyphs, direction, &status, &cause);
        }();
        foreach (ref g; glyphs[0 .. got])
            g.cluster = g.cluster < m ? from[g.cluster] : cast(uint) text.length;
        return got;
    }
    // One shaping call over the clusters from byte `start` ending at `ends`;
    // one that shapes to more glyphs than a call holds (a leading mark's
    // dotted circle), well formed or read with replacement, is measured
    // again in halves, split between its clusters, as a painter draws it.
    // A lone cluster past the cap counts half an em (`unshapedCluster`); an
    // engine failure fails the run (`failed`, the cause in `shapingError_`).
    private double measureCall(scope const(char)[] text, uint start, scope const(uint)[] ends,
        ClusterDirection direction, double pen, scope Record record) @safe nothrow @nogc
    {
        const n = ends.length;
        ClusterGlyph[maxClusterGlyphs] glyphs;
        double[maxClusterGlyphs] clusterAdv = 0;
        bool[maxClusterGlyphs] joinsNext, glyphStarts;
        ClusterShapeStatus status;
        FontError cause;
        // `shaper_` is this face's live shaper (null shapes nothing), the
        // call writes at most `glyphs.length` glyphs into the local, and
        // `cause` is the `FontError` it fills.
        auto got = () @trusted {
            return shapeCluster(shaper_, text[start .. ends[$ - 1]], unitsPerEm_, 1, glyphs[],
                direction, &status, &cause);
        }();
        if (!got && status == ClusterShapeStatus.failed) // the shaper takes only well-formed UTF-8
            got = shapeReplaced(text[start .. ends[$ - 1]], direction, glyphs[], status, cause);
        if (!got && status == ClusterShapeStatus.tooManyGlyphs && n > 1)
        {
            const mid = n / 2;
            pen = measureCall(text, start, ends[0 .. mid], direction, pen, record);
            return measureCall(text, ends[mid - 1], ends[mid .. $], direction, pen, record);
        }
        if (glyphSink_ !is null)
            foreach (g; glyphs[0 .. got])
            {
                auto o = g;
                o.cluster = start + g.cluster;
                glyphSink_(o);
            }
        // No glyphs from a call that shaped is a run of nothing but scalars
        // the shaper deleted (hidden, in a face with no space to show them
        // as): zero wide, not a failure.
        if (!got && status != ClusterShapeStatus.shaped)
        {
            if (status == ClusterShapeStatus.tooManyGlyphs)
            {
                if (outcome_ == RunOutcome.shaped)
                    outcome_ = RunOutcome.unshapedCluster;
            }
            else
            {
                outcome_ = RunOutcome.failed;
                shapingError_ = cause;
            }
            // Half an em per cluster.
            foreach (i; 0 .. n)
            {
                clusterAdv[i] = unitsPerEm_ / 2.0;
                joinsNext[i] = i + 1 < n;
                // Drawn as `.notdef`, as wide as measured.
                if (glyphSink_ !is null)
                    glyphSink_(ClusterGlyph(0, unitsPerEm_ / 2.0, 0, 0, i ? ends[i - 1] : start));
            }
        }
        foreach (ref g; glyphs[0 .. got])
        {
            const at = start + g.cluster;
            size_t k;
            while (k + 1 < n && ends[k] <= at)
                ++k;
            clusterAdv[k] += g.advance;
            if (k && at == ends[k - 1])
            {
                glyphStarts[k] = true;
                // Breaking before this glyph's cluster would change the shaping on both sides.
                if (g.flags & glyphUnsafeToBreak)
                    joinsNext[k - 1] = true;
            }
        }
        // A cluster no glyph starts shares its glyphs with the one before (a ligature).
        if (got)
            foreach (i; 1 .. n)
                joinsNext[i - 1] |= !glyphStarts[i];
        foreach (i; 0 .. n)
        {
            pen += clusterAdv[i];
            record(ends[i], cast(float) pen, cast(ubyte) ((joinsNext[i] ? ClusterFlag.joinsNext : 0)
                | (i + 1 == n ? ClusterFlag.callEnd : 0)));
        }
        return pen;
    }
}

// Whether one shaping call takes `clusters` whole grapheme clusters of
// `bytes` bytes and `scalars` code points: at most `maxClusterGlyphs`
// clusters and code points, and half as many again bytes.
private bool callTakes(size_t clusters, size_t bytes, size_t scalars) @safe pure nothrow @nogc
    => clusters <= maxClusterGlyphs && bytes <= 3 * maxClusterGlyphs / 2 && scalars <= maxClusterGlyphs;

// The code points of `cluster`, a malformed sequence one each.
private size_t scalarsIn(scope const(char)[] cluster) @safe pure nothrow @nogc
{
    if (cluster.length == 1)
        return 1;
    size_t cps;
    for (size_t i; i < cluster.length; ++cps)
    {
        const d = decodeToken(cluster[i .. $], UtfMode.replacement);
        i += d.result.consumed ? d.result.consumed : 1;
    }
    return cps;
}

/**
The end of the first shaping call a face measures `text` in from byte
`from`, a grapheme cluster boundary: whole clusters, at most
`maxClusterGlyphs` of them, of code points, and half as many again of bytes,
and at least one. `FlowFace.measure` shapes a run call by call from its
start (a call whose glyphs overflow, in halves between its clusters), and
nothing joins across a call's end. Preparation keeps where each call ended
(`Prepared.nextShapingSeam`), and `lineRuns` cuts runs there, so a painter
shaping each run in one call draws the advances measured.
*/
size_t shapingCallEnd(scope const(char)[] text, size_t from) @safe pure nothrow @nogc
in (from <= text.length)
{
    size_t end = from, clusters, scalars;
    foreach (c; byGraphemeCluster(text[from .. $]))
    {
        const cps = scalarsIn(c.slice);
        if (clusters && !callTakes(clusters + 1, end + c.slice.length - from, scalars + cps))
            break;
        end += c.slice.length;
        ++clusters;
        scalars += cps;
    }
    return end;
}

///
@("text_layout.font.shapingCallEnd")
@safe pure nothrow @nogc unittest
{
    char[100] ascii = 'm';
    assert(shapingCallEnd(ascii[], 0) == 64 && shapingCallEnd(ascii[], 64) == 100);
    assert(shapingCallEnd(ascii[], 30) == 94, "counted from where the call starts");
    // Two-byte letters: 96 bytes, 48 clusters.
    enum zhe = "ЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖ";
    assert(shapingCallEnd(zhe, 0) == 96);
    // A letter and a mark: two code points a cluster, 32 clusters.
    enum marked = "e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301"
        ~ "e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301"
        ~ "e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301e\u0301"
        ~ "e\u0301e\u0301e\u0301e\u0301e\u0301";
    assert(shapingCallEnd(marked, 0) == 32 * 3);
    assert(shapingCallEnd("", 0) == 0);
}

// `ClusterGlyph.flags`' unsafe-to-break bit (HarfBuzz's
// `HB_GLYPH_FLAG_UNSAFE_TO_BREAK`): breaking the text at the start of the
// glyph's cluster and shaping each side alone would shape it differently.
private enum uint glyphUnsafeToBreak = 1;

/**
Whether `cp` is a scalar no face needs to map: one shaping hides
(`sparkles:font`'s `hiddenByShaping`: joiners, bidi controls, variation
selectors, tags, …), which shows no ink of its own. The one policy text
layout's coverage and the Vulkan painter's share, so a run measured whole is
drawn whole. (An emoji modifier or a keycap's enclosing mark shows ink, so a
face must map it.)
*/
bool ignorable(dchar cp) @safe pure nothrow @nogc => hiddenByShaping(cp);

@("text_layout.font.ignorable.sharedPolicy")
@safe pure nothrow @nogc unittest
{
    foreach (dchar cp; [0x2060, 0x200D, 0x200C, 0xFEFF, 0x202A, 0x2066, 0xFE0F, 0xE0041, 0x00AD, 0x034F])
        assert(ignorable(cp));
    foreach (dchar cp; ['a', ' ', 0x1F3FB, 0x20E3, 0x2010, 0xFFFD])
        assert(!ignorable(cp));
}

/// Whether a cluster asks for emoji presentation: a pictograph, or VS16.
bool emojiPresentation(scope const(char)[] cluster) @safe pure nothrow @nogc
{
    while (cluster.length)
    {
        const d = decodeToken(cluster);
        if (!d.result.consumed)
            return false;
        const cp = d.token.scalar;
        if (cp == 0xFE0F || (cp >= 0x1F000 && cp <= 0x1FAFF)
            || (cp >= 0x2600 && cp <= 0x27BF && cp != 0x2713 && cp != 0x2714))
            return true;
        cluster = cluster[d.result.consumed .. $];
    }
    return false;
}

/// Where preparation hands each glyph it measured with (`TextEngine.glyphCapture`).
alias PreparedGlyphSink = void delegate(uint at, FaceId face, float scale, in ClusterGlyph glyph) @safe nothrow @nogc;

/// Where `FlowFace.glyphs` puts each glyph (`cluster`: its source byte offset in the run).
alias GlyphSink = void delegate(in ClusterGlyph) @safe nothrow @nogc;

/// A primary face and up to seven fallbacks, in order.
struct FontStack
{
    /// The most faces one stack names.
    enum capacity = 8;

    private FaceId[capacity] ids_;
    private ubyte count_;

    @safe pure nothrow @nogc:

    /// A stack of `faces`, primary first (at most `capacity`; extra are ignored).
    this(scope const(FaceId)[] faces...)
    {
        foreach (f; faces)
            if (count_ < capacity && f.valid)
                ids_[count_++] = f;
    }

    /// The faces, primary first.
    const(FaceId)[] faces() const return => ids_[0 .. count_];
    /// How many faces.
    size_t length() const => count_;
    /// The primary face.
    FaceId primary() const => count_ ? ids_[0] : FaceId.init;
}

/// A stack at a pixel size: what an inline item is set in.
struct Font
{
    FontStack stack;
    /// Pixels per em.
    float size = 16;
    /// Extra advance after every grapheme cluster, in pixels (CSS `letter-spacing`).
    float letterSpacing = 0;
}

/**
The faces a paragraph engine measures with, and the scratch preparation
reuses between paragraphs. Non-copyable; keep one per thread (shaping
objects are not shared).
*/
struct TextEngine
{
    /// Face slots per engine.
    enum maxFaces = 64;

    /// Slots for hyphenation patterns, and for word lists, per engine.
    enum maxLanguages = 32;

    private Unique!FlowFace[maxFaces] faces_;
    private ubyte count_;
    private Unique!Hyphenator[maxLanguages] hyphenators_;
    private Unique!OpenWordList[maxLanguages] wordLists_;
    private ubyte hyphenatorCount_, wordListCount_;
    private static struct OpenWordList
    {
        WordList list;
        const(ubyte)[] bytes;
    }
    // The face a lone scalar takes in a stack: direct-mapped, by (scalar, stack).
    private static struct FaceSlot
    {
        ulong stack;
        char[12] bytes;
        ubyte length = ubyte.max; // ubyte.max: empty
        ubyte face;
    }
    private enum faceSlots = 1024;
    private FaceSlot[faceSlots] faceCache_;
    package Scratch scratch;
    /**
    While set, preparation hands it every glyph it measures with, from the
    shaping calls measurement made (`FlowFace.glyphs` over each measured
    run): its byte offset in the prepared text, its face, the face's
    pixels per design unit at the item's size, and the glyph (design
    units). A painter that draws these draws what was measured.
    */
    PreparedGlyphSink glyphCapture;

    @disable this(this);

    /**
    Opens face `index` of `bytes` at `coordinates` (user-space axis values;
    empty for the default instance). The bytes are borrowed and must outlive
    the engine. Opening the same (bytes, index, coordinates, role) twice
    returns the same id.
    */
    LayoutResult!FaceId openFace(const(ubyte)[] bytes, uint index = 0,
        scope const(UserCoordinate)[] coordinates = null, FaceRole role = FaceRole.text) @safe nothrow @nogc
    {
        import sparkles.font.face : fontOpenFace = openFace;

        if (coordinates.length > maxFaceCoordinates)
            return layoutErr!FaceId(LayoutErrorKind.invalidArgument, coordinates.length);
        // Identity, not content: the borrowed storage, its length, and its
        // first and last 4 KiB (a 20 MiB collection is not hashed whole).
        enum probe = 4096;
        ulong hash = hashOf(index, hashOf(bytes.length));
        hash = hashOf(bytes[0 .. bytes.length < probe ? bytes.length : probe], hash);
        hash = hashOf(bytes[bytes.length < probe ? 0 : bytes.length - probe .. $], hash);
        foreach (c; coordinates)
            hash = hashOf(c.value, hashOf(c.tag.value, hash));
        // The hash only narrows the search: a hit is the same storage,
        // member, coordinates and role, compared in full.
        foreach (i; 0 .. count_)
        {
            const f = &faces_[i].get();
            if (f.contentHash_ == hash && f.bytes_ is bytes && f.index_ == index && f.role_ == role
                && f.coordinates == coordinates)
                return layoutOk(FaceId(cast(ubyte) i));
        }
        if (count_ == maxFaces)
            return layoutErr!FaceId(LayoutErrorKind.tooManyFaces, count_);

        auto owner = makeUnique!FlowFace();
        if (!owner)
            return layoutErr!FaceId(LayoutErrorKind.invalidArgument);
        auto f = owner.ptr;
        f.bytes_ = bytes;
        f.index_ = index;
        f.role_ = role;
        f.contentHash_ = hash;
        f.coordinates_[0 .. coordinates.length] = coordinates[];
        f.coordinateCount_ = cast(ubyte) coordinates.length;
        auto opened = fontOpenFace(bytes, index);
        if (opened.hasError)
            return layoutErr!FaceId(opened.error, count_);
        f.face_ = opened.value;
        f.unitsPerEm_ = f.face_.unitsPerEm;
        // Shaping at one pixel per design unit makes the shaper's pixels
        // design units: a width then scales to any size by multiplication.
        const ppem = Ppem.fromInteger(f.unitsPerEm_);
        if (ppem.hasError)
            return layoutErr!FaceId(ppem.error, count_);
        auto inst = instance(f.face_, InstanceSize.pixels(ppem.value), coordinates);
        if (inst.hasError)
            return layoutErr!FaceId(inst.error, count_);
        f.instance_ = inst.value;
        auto cm = charMap(f.face_);
        if (!cm.hasError)
        {
            f.cmap_ = cm.value;
            f.hasCmap_ = true;
        }
        f.cacheAsciiCoverage();
        const hh = hhea(f.face_);
        if (!hh.hasError)
            f.metrics_ = FaceMetrics(hh.value.ascender, -cast(int) hh.value.descender, hh.value.lineGap);
        // The shaper keeps a pointer to the instance: the face is heap-owned
        // at a stable address, and its destructor closes the shaper first.
        f.shaper_ = () @trusted { return openClusterShaper(&f.instance_); }();
        if (f.shaper_ is null)
            return layoutErr!FaceId(LayoutErrorKind.shapingUnavailable, count_);
        faces_[count_] = owner.move();
        return layoutOk(FaceId(count_++));
    }

    /**
    A face without a file: every scalar advances `advance` design units of an
    em of `unitsPerEm`, ideographs and emoji twice that; every scalar is
    covered. For tests and benchmarks.
    */
    LayoutResult!FaceId fixedFace(double advance, ushort unitsPerEm = 1000, FaceRole role = FaceRole.text)
        @safe nothrow @nogc
    {
        if (!(advance >= 0) || unitsPerEm == 0)
            return layoutErr!FaceId(LayoutErrorKind.invalidArgument);
        if (count_ == maxFaces)
            return layoutErr!FaceId(LayoutErrorKind.tooManyFaces, count_);
        auto owner = makeUnique!FlowFace();
        if (!owner)
            return layoutErr!FaceId(LayoutErrorKind.invalidArgument);
        auto f = owner.ptr;
        f.fixedAdvance_ = advance;
        f.unitsPerEm_ = unitsPerEm;
        f.role_ = role;
        f.metrics_ = FaceMetrics(unitsPerEm * 4 / 5, unitsPerEm / 5, 0);
        f.contentHash_ = 0x5eed_0000_0000 ^ (cast(ulong) (advance * 64) << 8) ^ count_;
        f.cacheAsciiCoverage();
        faces_[count_] = owner.move();
        return layoutOk(FaceId(count_++));
    }

    /**
    Opens hyphenation patterns, `HYP1` bytes as `compileHyphenation` writes
    them, to break words no closer to their ends than `minima`. The bytes are
    borrowed and must outlive the engine. Opening the same (bytes, minima)
    twice returns the same id. A `LayoutErrorKind.invalidLanguageData` says
    in `at` which `HyphenationStatus` refused them.
    */
    LayoutResult!HyphenationId openHyphenation(const(ubyte)[] bytes, HyphenationMinima minima = HyphenationMinima.init)
        @safe nothrow @nogc
    {
        foreach (i; 0 .. hyphenatorCount_)
            if (hyphenators_[i].get.bytes is bytes && hyphenators_[i].get.minima == minima)
                return layoutOk(HyphenationId(cast(ubyte) i));
        if (hyphenatorCount_ == maxLanguages)
            return layoutErr!HyphenationId(LayoutErrorKind.tooManyLanguages, hyphenatorCount_);
        auto owner = makeUnique!Hyphenator();
        if (!owner)
            return layoutErr!HyphenationId(LayoutErrorKind.invalidArgument);
        auto opened = owner.ptr.open(bytes, minima);
        if (opened.hasError)
            return err!(HyphenationId, NoGcHook)(opened.error);
        hyphenators_[hyphenatorCount_] = owner.move();
        return layoutOk(HyphenationId(hyphenatorCount_++));
    }

    /**
    Opens a word list, `WRD1` bytes as `compileWordList` writes them. The
    bytes are borrowed and must outlive the engine. Opening the same bytes
    twice returns the same id.
    */
    LayoutResult!WordListId openWordList(const(ubyte)[] bytes) @safe nothrow @nogc
    {
        import sparkles.text_layout.word_list : openList = openWordList;

        foreach (i; 0 .. wordListCount_)
            if (wordLists_[i].get.bytes is bytes)
                return layoutOk(WordListId(cast(ubyte) i));
        if (wordListCount_ == maxLanguages)
            return layoutErr!WordListId(LayoutErrorKind.tooManyLanguages, wordListCount_);
        auto opened = openList(bytes);
        if (opened.hasError)
            return err!(WordListId, NoGcHook)(opened.error);
        auto owner = makeUnique!OpenWordList(opened.value, bytes);
        if (!owner)
            return layoutErr!WordListId(LayoutErrorKind.invalidArgument);
        wordLists_[wordListCount_] = owner.move();
        return layoutOk(WordListId(wordListCount_++));
    }

    /**
    Opens every face of `source` into this engine, which must have none, in
    `source`'s order: each `FaceId` of `source` names the same face here, and
    each `HyphenationId` and `WordListId` the same language data.
    The bytes stay borrowed from wherever `source` borrows them; the width
    caches start empty. An engine is used from one thread at a time, so
    preparing on several threads takes one engine per thread, made this way.
    */
    LayoutResult!size_t openFacesOf(ref const TextEngine source) @safe nothrow @nogc
    in (count_ == 0 && hyphenatorCount_ == 0 && wordListCount_ == 0, "openFacesOf fills an empty engine")
    {
        foreach (i; 0 .. source.count_)
        {
            const f = &source.faces_[i].get();
            auto r = f.isFixed ? fixedFace(f.fixedAdvance_, f.unitsPerEm_, f.role_)
                : openFace(f.bytes_, f.index_, f.coordinates, f.role_);
            if (r.hasError)
                return err!(size_t, NoGcHook)(r.error);
            assert(r.value.value == i, "a face of the source opened as another's");
        }
        foreach (i; 0 .. source.hyphenatorCount_)
        {
            const h = &source.hyphenators_[i].get();
            const r = openHyphenation(h.bytes, h.minima);
            assert(r.hasValue && r.value.value == i, "patterns of the source opened as others");
        }
        foreach (i; 0 .. source.wordListCount_)
        {
            const r = openWordList(source.wordLists_[i].get.bytes);
            assert(r.hasValue && r.value.value == i, "a word list of the source opened as another");
        }
        return layoutOk(size_t(count_));
    }

    @safe nothrow @nogc
    {
        /// How many faces are open.
        size_t faceCount() const pure => count_;

        /// Whether `id` names a face of this engine.
        bool has(FaceId id) const pure => id.value < count_;
        /// Whether `id` names patterns of this engine.
        bool has(HyphenationId id) const pure => id.value < hyphenatorCount_;
        /// Whether `id` names a word list of this engine.
        bool has(WordListId id) const pure => id.value < wordListCount_;

        /// What patterns `id` are: their language, licence, and version (`contentHash`).
        HyphenationIdentity hyphenation(HyphenationId id) const pure return
        in (has(id))
            => hyphenators_[id.value].get.identity;

        /// Word list `id`. It must be valid (`has`).
        ref const(WordList) wordList(WordListId id) const pure return
        in (has(id))
            => wordLists_[id.value].get.list;

        // Patterns `id`, opened.
        package ref const(Hyphenator) hyphenator(HyphenationId id) const pure return
        in (has(id))
            => hyphenators_[id.value].get;

        /// Face `id`. It must be valid (`has`).
        ref inout(FlowFace) face(FaceId id) inout pure return
        in (has(id))
            => faces_[id.value].get;

        /// Pixels per design unit of face `id` at `size` px.
        float scale(FaceId id, float size) const pure
            => size / faces_[id.value].get.unitsPerEm_;

        /// The primary face's ascender at `font`'s size, in pixels.
        float ascent(in Font font) const pure
            => font.stack.length ? face(font.stack.primary).metrics_.ascender * scale(font.stack.primary, font.size) : 0;

        /// The primary face's descender at `font`'s size, positive, in pixels.
        float descent(in Font font) const pure
            => font.stack.length ? face(font.stack.primary).metrics_.descender * scale(font.stack.primary, font.size) : 0;

        /**
        The position in `font.stack` of the face `cluster` draws in: the first
        emoji face that maps it when it asks for emoji presentation, else the
        first text face that maps it, else any face that does, else the primary.
        */
        ubyte faceFor(in Font font, scope const(char)[] cluster) const pure
        {
            const ids = font.stack.faces;
            if (emojiPresentation(cluster))
                foreach (i, id; ids)
                    if (face(id).role_ == FaceRole.emoji && face(id).coversCluster(cluster))
                        return cast(ubyte) i;
            foreach (i, id; ids)
                if (face(id).role_ != FaceRole.emoji && face(id).coversCluster(cluster))
                    return cast(ubyte) i;
            foreach (i, id; ids)
                if (face(id).coversCluster(cluster))
                    return cast(ubyte) i;
            return 0;
        }

        /**
        `faceFor`, remembered for clusters of up to 12 bytes (nearly all
        of them: a Devanagari conjunct, an emoji with its modifier): what
        preparing a paragraph asks once per cluster.
        */
        ubyte faceForCached(in Font font, scope const(char)[] cluster) pure
        {
            if (!cluster.length || cluster.length > FaceSlot.bytes.length)
                return faceFor(font, cluster);
            ulong key = font.stack.count_;
            foreach (id; font.stack.faces)
                key = key * 0x100000001b3 ^ id.value;
            ulong h = key;
            foreach (c; cluster)
                h = (h ^ c) * 0x100000001b3;
            auto slot = &faceCache_[(h ^ (h >> 29)) & (faceSlots - 1)];
            if (slot.length == cluster.length && slot.stack == key && slot.bytes[0 .. cluster.length] == cluster)
                return slot.face;
            const f = faceFor(font, cluster);
            slot.stack = key;
            slot.length = cast(ubyte) cluster.length;
            slot.bytes[0 .. cluster.length] = cluster[];
            slot.face = f;
            return f;
        }

        /**
        The advance of `text` drawn in `font` as one line, left to right, in
        pixels: a run per face of the fallback stack and per script, each
        shaped in one call, as preparation measures a segment (a shaper
        takes one script a call; common and inherited scalars join the run
        they are in). A run the engine fails to shape counts half an em a
        cluster; `tryWidth` reports the failure instead.
        */
        float width(in Font font, scope const(char)[] text)
        {
            FaceId failed;
            return widthImpl(font, text, failed);
        }

        /// `width`, or why a face of `font` could not shape `text` (its
        /// `shapingError`, as a `LayoutErrorKind.fontError` at its face slot).
        LayoutResult!float tryWidth(in Font font, scope const(char)[] text)
        {
            FaceId failed;
            const w = widthImpl(font, text, failed);
            return failed.valid ? shapingFailure!float(failed) : layoutOk(float(w));
        }

        /// The failure of face `id`'s last run: its `shapingError` at its
        /// slot, or `shapingUnavailable` when the engine named no cause.
        package LayoutResult!T shapingFailure(T)(FaceId id)
        {
            const cause = face(id).shapingError_;
            return cause == FontError.init ? layoutErr!T(LayoutErrorKind.shapingUnavailable, id.value)
                : layoutErr!T(cause, id.value);
        }

        package float widthImpl(in Font font, scope const(char)[] text, ref FaceId failed)
        {
            if (!font.stack.length)
                return 0;
            float w = 0;
            size_t runStart;
            ubyte runFace = ubyte.max;
            ushort runGroup;
            size_t at;
            size_t clusters;
            foreach (c; byGraphemeCluster(text))
            {
                const f = faceForCached(font, c.slice);
                const g = clusterScriptGroup(c.slice);
                if (f != runFace || g && runGroup && g != runGroup)
                {
                    if (runFace != ubyte.max)
                        w += runWidth(font, runFace, text[runStart .. at], failed);
                    runStart = at;
                    runFace = f;
                    runGroup = g;
                }
                else if (!runGroup)
                    runGroup = g;
                at += c.slice.length;
                ++clusters;
            }
            if (runFace != ubyte.max)
                w += runWidth(font, runFace, text[runStart .. at], failed);
            return w + font.letterSpacing * clusters;
        }

        private float runWidth(in Font font, ubyte k, scope const(char)[] text, ref FaceId failed)
        {
            const id = font.stack.faces[k];
            const r = faces_[id.value].get.measure(text);
            if (r.outcome == RunOutcome.failed && !failed.valid)
                failed = id;
            return cast(float) (r.advance * scale(id, font.size));
        }

        /// Forgets every face's measured widths.
        void clearCaches()
        {
            faceCache_[] = FaceSlot.init;
            foreach (i; 0 .. count_)
                foreach (ref c; faces_[i].get.cache_)
                    c.clear();
        }
    }
}

// Preparation scratch, reused across paragraphs (see `prepare`).
package struct Scratch
{
    import sparkles.base.text.bidi : BidiCell;
    import sparkles.base.text.line_break : LineBreakWorkspaceEntry;
    import sparkles.base.text.unicode_algorithm : UnicodeBoundary;
    import sparkles.base.text.utf : UtfToken;
    import sparkles.text_layout.hyphenate : HyphenScratch;
    import sparkles.text_layout.prepare : PreparedColumns;
    import sparkles.text_layout.word_list : WordScratch;

    Vec!UtfToken tokens;
    Vec!UnicodeBoundary bounds;
    Vec!LineBreakWorkspaceEntry lineBreak;
    Vec!ushort tokenItem;
    Vec!ubyte levels;
    Vec!uint segmentTokens;
    Vec!BidiCell bidiCells;
    Vec!size_t bidiSequence;
    Vec!size_t bidiVisual;
    Vec!ClusterSlot clusters;
    Vec!ushort clusterScripts; // a script group per cluster of a mixed-script segment
    Vec!size_t clusterStarts;
    Vec!uint paraStarts; // the first token of each bidi paragraph after the first
    // Language data's: the tokens as a line-break mode sees them, the word
    // divider's and the hyphenator's scratch, and the tokens a hyphen may go before.
    Vec!UtfToken tailored;
    WordScratch words;
    HyphenScratch hyphens;
    Vec!uint hyphenTokens;
    // What measuring the paragraph met: the first face the engine failed,
    // and whether some cluster was measured unshaped.
    FaceId failedFace;
    bool unshaped;
    PreparedColumns build;
}

/*
The script a shaper shapes `c` in, as a group: 0 for a common or inherited
scalar (punctuation, digits, marks), which takes the script of the run it
is in, as a shaper resolves it; otherwise its script plus one. Scripts that
shape in one OpenType script are one group: hiragana and katakana (both
`kana`, which text mixes inside a word). Han (`hani`) and bopomofo (`bopo`)
are groups of their own, as a face's features for one need not apply to the
other.
*/
package ushort scriptGroup(dchar c) @safe pure nothrow @nogc
{
    if (c < 0x80)
        return (c | 0x20) >= 'a' && (c | 0x20) <= 'z' ? Script.Latn + 1 : 0;
    // Without a lookup: Latin-1's and Latin Extended-A and -B's letters, and
    // General Punctuation (quotes, dashes, spaces and joiners).
    if (c >= 0xC0 && c <= 0x24F)
        return c == 0xD7 || c == 0xF7 ? 0 : Script.Latn + 1;
    if (c >= 0x2000 && c <= 0x206F)
        return 0;
    const sc = script(c);
    switch (sc)
    {
    case Script.Zyyy, Script.Zinh, Script.Zzzz:
        return 0;
    case Script.Hira, Script.Kana, Script.Hrkt:
        return Script.Kana + 1;
    default:
        return cast(ushort) (sc + 1);
    }
}

// The script group of `cluster`: its first scalar's that has one (malformed
// bytes, read as U+FFFD, have none).
package ushort clusterScriptGroup(scope const(char)[] cluster) @safe pure nothrow @nogc
{
    if (cluster.length == 1 && cluster[0] < 0x80)
        return scriptGroup(cluster[0]);
    while (cluster.length)
    {
        const d = decodeToken(cluster, UtfMode.replacement);
        if (d.token.kind == UtfTokenKind.scalar)
            if (const g = scriptGroup(d.token.scalar))
                return g;
        cluster = cluster[d.result.consumed ? d.result.consumed : 1 .. $];
    }
    return 0;
}

package struct ClusterSlot
{
    uint end;
    ubyte face;
    ubyte level;
}

/**
An engine with one fixed-advance face (advance `advance` em) and its font at
`size` px: the package's tests' setup. A template outside `version
(unittest)`, so a dependent's build sees the same package (BGV4).
*/
package void fixedSetup()(ref TextEngine e, out Font font, float size = 10, double advance = 0.5)
{
    const id = e.fixedFace(advance * 1000).value;
    font = Font(FontStack(id), size);
}

@("text_layout.font.trustBoundary")
@safe pure nothrow @nogc unittest
{
    // Only the calls into the shaping seam are trusted, never a whole function.
    static bool safe(alias fn)()
    {
        foreach (a; __traits(getFunctionAttributes, fn))
            if (a == "@trusted" || a == "@system")
                return false;
        return true;
    }
    static assert(safe!(FlowFace.measureShaped)());
    static assert(safe!(FlowFace.measureCall)());
    static assert(safe!(FlowFace.shapeReplaced)());
    static assert(safe!(FlowFace.__dtor)());
    static assert(safe!(TextEngine.openFace)());
    static assert(safe!(TextEngine.fixedFace)());
    static assert(safe!(TextEngine.openFacesOf)());
}

@("text_layout.font.fixedFace.measure")
@safe nothrow @nogc unittest
{
    TextEngine e;
    const id = e.fixedFace(500).value;
    const r = e.face(id).measure("abc");
    assert(r.advance == 1500);
    assert(r.clusterEnds == [1, 2, 3]);
    assert(r.clusterAdvances == [500f, 1000f, 1500f]);
    assert(e.face(id).measure("abc").advance == 1500 && e.face(id).cachedRuns == 1);
    assert(e.face(id).measure("é").clusterEnds.length == 0); // one cluster keeps no table
    assert(e.face(id).measure("春").advance == 1000);       // ideographs are twice as wide
    // Every scalar advances, not every cluster: `कि` is one cluster of two,
    // and `é` written with a combining accent is two scalars too.
    const ki = e.face(id).measure("कि");
    assert(ki.advance == 1000 && ki.clusterEnds.length == 0);
    assert(e.face(id).measure("ké").advance == 1500);
    const font = Font(FontStack(id), 10);
    assert(e.width(font, "abc") == 15);
}

@("text_layout.font.openFacesOf.sameIds")
@safe nothrow @nogc unittest
{
    TextEngine e;
    const text = e.fixedFace(500).value;
    const emoji = e.fixedFace(600, 2048, FaceRole.emoji).value;
    cast(void) e.face(text).measure("warm");
    TextEngine c;
    assert(c.openFacesOf(e).value == 2);
    assert(c.face(text).unitsPerEm == 1000 && c.face(emoji).unitsPerEm == 2048);
    assert(c.face(emoji).role == FaceRole.emoji && c.face(text).contentHash == e.face(text).contentHash);
    assert(c.face(text).cachedRuns == 0, "the caches start empty");
    const font = Font(FontStack(text, emoji), 16);
    assert(c.width(font, "a🚀") == e.width(font, "a🚀"));
}

@("text_layout.font.faceFor.emojiFirst")
@safe nothrow @nogc unittest
{
    TextEngine e;
    const text = e.fixedFace(500).value;
    const emoji = e.fixedFace(600, 1000, FaceRole.emoji).value;
    const font = Font(FontStack(text, emoji), 16);
    assert(e.faceFor(font, "a") == 0);
    assert(e.faceFor(font, "🚀") == 1);
    assert(e.faceFor(font, "✅") == 1);
}

@("text_layout.font.limits")
@safe nothrow @nogc unittest
{
    TextEngine e;
    foreach (i; 0 .. TextEngine.maxFaces)
        assert(e.fixedFace(500 + i).hasValue);
    const full = e.fixedFace(1);
    assert(full.hasError && full.error.kind == LayoutErrorKind.tooManyFaces);
    assert(e.fixedFace(double.nan).error.kind == LayoutErrorKind.invalidArgument);
}
