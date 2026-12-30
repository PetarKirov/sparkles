/** UI span projection over the single owned base cell-plan authority. */
module sparkles.ui.wrap;

import sparkles.base.term_color : RgbColor, xterm256ToRgb;
import sparkles.ui.style : Slot, TextStyle;
import sparkles.base.term_style : TextAttr, UnderlineStyle;
import sparkles.base.text.wrap : CellWidth, CellGeometry, CellExtent, CellNoBreakSpan,
    WrapOptions, WhitespaceMode, TabPolicy, cellWrapPlan, lendCellWrapPlan, projectWrapCells;
import sparkles.base.text.wrap_plan : WrapPlan, WrapLine, WrapFragment, WrapSolver,
    WrapEmissionOptions, WrapResult, WrapStatus, FragmentKind, ProvenanceKind, SyntheticReason, CellStyleSnapshot, tryMaterializeWrap;

@safe:

/// Styled bytes remain UI-owned; all wrapping geometry/provenance comes from base.
struct TextSpan
{
    const(char)[] text;
    Slot slot = Slot.inherit;
    TextStyle textStyle;
    bool paintBackground;
    bool noBreak;
    RgbColor fg;
    bool hasFg;
    RgbColor bg;
    bool hasBg;
    size_t srcStart = size_t.max;
    size_t srcEnd;
    ushort linkId;
    // Rich projections retain their immutable cell plan for hit/selection/copy.
    const(RetainedPlan)* wrapPlan;
    size_t wrapLine, logicalStart, logicalEnd;
    ProvenanceKind sourceRelation = ProvenanceKind.original;
    long cellAdvance;
    /// Committed target advance; -1 keeps the owned terminal cell geometry.
    long paintAdvance = -1;
    ProvenanceKind projectionRelation = ProvenanceKind.original;
    const(char)[] clusterText;
    bool clusterTextBorrowed, formatting;
    ushort ansiAttributes;
    UnderlineStyle ansiUnderline;
    size_t ansiSnapshot = size_t.max;
    const(char)[] ansiUri;
    ulong logicalGroup = ulong.max;
    size_t consumedStart, consumedEnd;
    SyntheticReason syntheticReason;
    /// A run, on the rows a cell layout reads ($(LREF sharedWrapSpans)): the
    /// span covers `runClusters` (> 1) whole clusters of one authored span,
    /// listed in its plan's `runEnds`/`runCells` from `runFirst`; its
    /// `logicalGroup` is the first one's. 0 is one cluster, as every
    /// span of a measured or caller-owned row is. $(LREF eachRunCluster) and
    /// $(LREF explodeRuns) read them.
    uint runFirst, runClusters;
}
enum TextWrap : ubyte { none, greedy, balanced }

/**
The plan a wrapped row's spans keep (`TextSpan.wrapPlan`): its lines and its
source, which hit tests, selection, copy and painting read, as a `WrapPlan`.

A plan the cell planner can make again from its text keeps neither its
fragments (one per scalar, 176 bytes each), its source records nor its style
snapshots once its spans are projected: `whole` plans it again for the rare
row that needs them, one clipped narrower than it was laid out. A cached row
was most of a document's live heap through those fragments. A measured plan
depends on the faces that measured it, so it stays whole.
*/
struct RetainedPlan
{
    /// The plan; `fragments`, `sourceRecords` and `styles` are empty
    /// when `whole` makes them again.
    WrapPlan plan;
    alias plan this;

    private WrapPlan delegate() @safe replan;

    /// The plan with every fragment, record and style.
    WrapPlan whole() const @safe => replan is null ? plan : replan();

    /// The clusters its run spans cover (`TextSpan.runClusters`): each one's
    /// logical end, and its cells. 5 bytes a cluster, where a span is 208.
    const(uint)[] runEnds;
    /// ditto
    const(ubyte)[] runCells;
}

/// Calls `fn(logicalStart, logicalEnd, sourceStart, sourceEnd, cells)` for
/// each cluster of `span`: the run's clusters, or the span itself.
void eachRunCluster(alias fn)(scope ref const TextSpan span)
{
    if (span.runClusters < 2)
    {
        fn(span.logicalStart, span.logicalEnd, span.srcStart, span.srcEnd, span.cellAdvance);
        return;
    }
    // A run of original text maps to its source byte for byte (an offset
    // into the run is one into the source); any other run's clusters each
    // stand for the authored span's whole source range, as they would alone.
    const plan = span.wrapPlan;
    const linear = runIsLinear(span);
    size_t start = span.logicalStart;
    foreach (k; 0 .. span.runClusters)
    {
        const end = size_t(plan.runEnds[span.runFirst + k]);
        fn(start, end, linear ? span.srcStart + (start - span.consumedStart) : span.srcStart,
            linear ? span.srcStart + (end - span.consumedStart) : span.srcEnd,
            long(plan.runCells[span.runFirst + k]));
        start = end;
    }
}

// Whether a run's source offsets follow its text byte for byte.
private bool runIsLinear(scope ref const TextSpan span) @safe pure nothrow @nogc
    => span.sourceRelation == ProvenanceKind.original && span.srcStart != size_t.max;

/// `row` with each run split back into its clusters: the spans a row
/// holds without runs.
TextSpan[] explodeRuns(scope const(TextSpan)[] row) @safe
{
    size_t n;
    foreach (ref const span; row)
        n += span.runClusters > 1 ? span.runClusters : 1;
    auto result = new TextSpan[](n);
    size_t at;
    foreach (ref const span; row)
    {
        if (span.runClusters < 2)
        {
            result[at++] = span;
            continue;
        }
        size_t k;
        eachRunCluster!((size_t start, size_t end, size_t srcStart, size_t srcEnd, long cells) {
            TextSpan c = span;
            c.runFirst = c.runClusters = 0;
            c.text = span.text[start - span.consumedStart .. end - span.consumedStart];
            c.logicalStart = c.consumedStart = start;
            c.logicalEnd = c.consumedEnd = end;
            c.srcStart = srcStart;
            c.srcEnd = srcEnd;
            c.cellAdvance = cells;
            c.logicalGroup = span.logicalGroup + k++;
            c.clusterText = span.wrapPlan.source.bytes[start .. end];
            result[at++] = c;
        })(span);
    }
    return result;
}

/// Whether $(LREF sharedWrapSpans) merges a cell layout's simple clusters
/// into runs (`TextSpan.runClusters`), this thread: a test lays the same
/// tree out both ways and compares.
package bool wrapRuns = true;

// What makes a cell plan again from its text: a function of its own, so the
// closure holds the text and options only, not the frame with the plan.
private WrapPlan delegate() @safe replanner(const(char)[] logical, WrapOptions options,
    bool clipToWidth, int width) @safe
    => () @safe {
        auto plan = cellWrapPlan(logical, options);
        return clipToWidth ? projectWrapCells(plan, CellExtent(cast(ulong) width)).visible : plan;
    };

/// Painting, hits and selection share committed target geometry.
long spanPaintAdvance(scope const ref TextSpan span) pure nothrow @nogc
    => span.paintAdvance < 0 ? span.cellAdvance : span.paintAdvance;

/// The leading brush of adjacent whole clusters may share a measured run.
bool sameSpanBrush(scope const ref TextSpan a, scope const ref TextSpan b)
    pure nothrow @nogc
    => a.slot == b.slot && a.textStyle == b.textStyle
        && a.paintBackground == b.paintBackground && a.fg == b.fg
        && a.bg == b.bg && a.hasFg == b.hasFg && a.hasBg == b.hasBg
        && a.linkId == b.linkId && a.ansiAttributes == b.ansiAttributes
        && a.ansiUnderline == b.ansiUnderline && a.ansiSnapshot == b.ansiSnapshot;

/// Resolve authored inheritance before applying the ANSI brush overlay.
TextStyle resolvedSpanStyle(scope const ref TextSpan span, in TextStyle inherited)
    pure nothrow @nogc
{
    TextStyle style = span.textStyle == TextStyle.init ? inherited : span.textStyle;
    style.bold |= (span.ansiAttributes & TextAttr.bold.bits) != 0;
    style.italic |= (span.ansiAttributes & TextAttr.italic.bits) != 0;
    if (span.ansiUnderline != UnderlineStyle.none) style.underline = span.ansiUnderline;
    return style;
}

private const(char)[] renderedLine(scope const ref WrapPlan plan, size_t index)
{
    import std.exception : enforce;
    WrapPlan one = plan;
    one.lines = plan.lines[index .. index + 1];
    size_t extent;
    auto result = tryMaterializeWrap(one, WrapEmissionOptions(sourceRevision: plan.source.revision,
        resourceRevision: plan.resourceRevision), null, extent);
    enforce(result.succeeded || result.status == WrapStatus.needOutput, "invalid UI line projection");
    char[] output = new char[](result.required);
    result = tryMaterializeWrap(one, WrapEmissionOptions(sourceRevision: plan.source.revision,
        resourceRevision: plan.resourceRevision), output, extent);
    enforce(result.succeeded, "UI line projection failed");
    return output;
}

/// Allocating UI adapter over owned candidates. Optional target measurement
/// selects lines through the same base solver; it never overrides cell advances.
/// Width zero stays bounded zero. `none` is the explicit unbounded choice.
const(char)[][] wrapLines(F = typeof(null))(const(char)[] text, int width,
    TextWrap algorithm = TextWrap.greedy, int firstLineWidth = -1,
    scope F measure = null, bool measureMonotone = false)
{
    import std.exception : enforce;
    enforce(width >= 0 && firstLineWidth >= -1, "negative UI wrap capacity");
    static if (is(F == typeof(null)))
    {
        const key = LineCacheKey(width, firstLineWidth, algorithm);
        const(char)[][] lines;
        if (lineCache.find(key, text, lines)) return lines;
        lines = wrapLinesUncached(text, width, algorithm, firstLineWidth, measure, measureMonotone);
        lineCache.store(key, text, lines);
        return lines;
    }
    else return wrapLinesUncached(text, width, algorithm, firstLineWidth, measure, measureMonotone);
}

private struct LineCacheKey
{
    int width, firstLineWidth;
    TextWrap algorithm;
}

// Plain Unicode labels use the same planner as paragraphs. Retain its
// immutable result, rather than creating a second, weaker Unicode fast path.
// Headers returned to callers are copied; cached text never borrows input.
private struct LineCache
{
    private struct Entry
    {
        bool valid;
        LineCacheKey key;
        string text;
        const(char)[][] lines;
        size_t bytes;
    }
    enum size_t byteLimit = 2 * 1024 * 1024, inputLimit = 64 * 1024;
    private Entry[512] entries;
    private size_t retained;

    private static size_t slot(in LineCacheKey key, scope const(char)[] text) @safe nothrow
        => hashOf(text, hashOf(key.width, hashOf(key.firstLineWidth, hashOf(key.algorithm)))) % 512;

    bool find(in LineCacheKey key, scope const(char)[] text, out const(char)[][] lines) @safe nothrow
    {
        if (text.length > inputLimit) return false;
        auto e = &entries[slot(key, text)];
        if (!e.valid || e.key != key || e.text != text) return false;
        lines = e.lines.dup;
        return true;
    }

    void store(in LineCacheKey key, scope const(char)[] text, const(char)[][] lines) @safe nothrow
    {
        if (text.length > inputLimit) return;
        size_t bytes = text.length + lines.length * (const(char)[]).sizeof;
        if (bytes > byteLimit) return;
        foreach (line; lines)
        {
            if (line.length > byteLimit - bytes) return;
            bytes += line.length;
        }
        if (retained + bytes > byteLimit)
        {
            entries[] = Entry.init;
            retained = 0;
        }
        auto e = &entries[slot(key, text)];
        retained -= e.bytes;
        *e = Entry(true, key, text.idup, lines.dup, bytes);
        retained += bytes;
    }
}

private LineCache lineCache; // thread-local; measured wraps never use it

/// Cached headers are independent, and Unicode/control handling stays with
/// the authoritative planner across widths, solvers and first-line geometry.
@("ui.wrap.plainLineCachePreservesPlannerAndOwnership")
@safe unittest
{
    lineCache = LineCache.init;
    foreach (text; ["──────◆─────────", "α\tβ\n\n", "a\u00adb\u200bc", "x\u2028y", "a\xFFb", ""])
        foreach (algorithm; [TextWrap.none, TextWrap.greedy, TextWrap.balanced])
            foreach (width; [0, 1, 8])
                foreach (first; [-1, 0, 3])
                {
                    const expected = wrapLinesUncached(text, width, algorithm, first, null, false);
                    auto actual = wrapLines(text, width, algorithm, first);
                    assert(actual == expected);
                    if (actual.length) actual[0] = "changed caller header";
                    assert(wrapLines(text, width, algorithm, first) == expected);
                }
    auto mutableText = "owned ─ label".dup;
    const saved = wrapLines(mutableText, 80, TextWrap.none);
    mutableText[] = 'x';
    assert(saved == ["owned ─ label"]);
    assert(lineCache.retained <= LineCache.byteLimit);
}

private const(char)[][] wrapLinesUncached(F)(const(char)[] text, int width,
    TextWrap algorithm, int firstLineWidth, scope F measure, bool measureMonotone)
{
    import std.exception : enforce;
    enforce(width >= 0 && firstLineWidth >= -1, "negative UI wrap capacity");
    WrapOptions options;
    options.width = algorithm == TextWrap.none ? CellWidth.unbounded : CellWidth.bounded(cast(ulong) width);
    options.solver = algorithm == TextWrap.balanced ? WrapSolver.balanced : WrapSolver.greedy;
    options.whitespace = algorithm == TextWrap.none ? WhitespaceMode.preserve : WhitespaceMode.collapse;
    options.tabs = TabPolicy.expand;
    if (firstLineWidth >= 0 && algorithm != TextWrap.none)
    {
        auto geometry = new CellGeometry[](2);
        geometry[0] = CellGeometry(CellWidth.bounded(cast(ulong) firstLineWidth));
        geometry[1] = CellGeometry(options.width);
        options.geometry = geometry[];
        options.repeatLastGeometry = true;
    }
    static if (is(F == typeof(null)))
        const plan = cellWrapPlan(text, options);
    else
        const plan = uiCellPlan(text, options, [TextSpan(text)], [size_t(0), text.length], measure, true,
            TextStyle.init, measureMonotone);
    auto lines = new const(char)[][](plan.lines.length);
    foreach (i; 0 .. lines.length) lines[i] = renderedLine(plan, i);
    return lines;
}

/// Complete text is gathered once because UI spans are formatting boundaries,
/// not grapheme/Unicode-opportunity boundaries. The returned span lists borrow
/// their authored spans or the owned gathered snapshot and retain the base plan.
TextSpan[][] wrapSpans(F = typeof(null))(const(TextSpan)[] spans, int width, int hangIndent = 0,
    TextWrap algorithm = TextWrap.greedy, WhitespaceMode whitespace = WhitespaceMode.collapse,
    bool clipToWidth = false, scope F measure = null, TextStyle inheritedStyle = TextStyle.init,
    bool measureMonotone = false)
{
    // The rows are the caller's own: a measured layout commits advances into
    // them, so a cached result is copied out.
    static if (is(F == typeof(null)))
    {
        if (!(spans.length && spans[0].wrapPlan !is null))
            return copyRows(cachedWrapSpans(spans, width, hangIndent, algorithm, whitespace,
                clipToWidth, inheritedStyle, false));
    }
    return wrapSpansUncached(spans, width, hangIndent, algorithm, whitespace, clipToWidth,
        measure, inheritedStyle, measureMonotone, false);
}

/**
$(LREF wrapSpans) on the cell path, without the copy: the rows may be the wrap
cache's own, so they are read-only.

A layout measuring in cells only reads its rows, and a document lays the same
rows out several times — a gutter pass and the final one, and again on every
resize. Copying each row out of the cache cost more than planning it the
first time.
*/
const(TextSpan[])[] sharedWrapSpans(const(TextSpan)[] spans, int width, int hangIndent = 0,
    TextWrap algorithm = TextWrap.greedy, WhitespaceMode whitespace = WhitespaceMode.collapse,
    bool clipToWidth = false, TextStyle inheritedStyle = TextStyle.init)
{
    if (spans.length && spans[0].wrapPlan !is null)
        return wrapSpansUncached(spans, width, hangIndent, algorithm, whitespace,
            clipToWidth, null, inheritedStyle, false, false);
    return cachedWrapSpans(spans, width, hangIndent, algorithm, whitespace,
        clipToWidth, inheritedStyle, wrapRuns);
}

// The cell path is a pure function of the authored spans and the wrap
// parameters, and a document lays the same rows out several times (a gutter
// pass, then the final one; again after a theme change): planning costs far
// more than a lookup. A measurer's results depend on its faces, so a measured
// wrap is never cached. The rows returned are the cache's.
private TextSpan[][] cachedWrapSpans(const(TextSpan)[] spans, int width, int hangIndent,
    TextWrap algorithm, WhitespaceMode whitespace, bool clipToWidth, TextStyle inheritedStyle,
    bool runs)
{
    const key = WrapCacheKey(width, hangIndent, algorithm, whitespace, clipToWidth,
        inheritedStyle, runs);
    if (auto hit = wrapCache.find(key, spans))
        return hit;
    // The rows borrow the spans they wrap: wrap the cache's own copy, or a
    // caller reusing its text buffer rewrites the cached rows.
    auto owned = WrapCache.ownedCopy(spans);
    auto lines = wrapSpansUncached(owned, width, hangIndent, algorithm, whitespace,
        clipToWidth, null, inheritedStyle, false, runs);
    wrapCache.store(key, owned, lines);
    return lines;
}

// The wrap parameters a cached result was planned for.
private struct WrapCacheKey
{
    int width, hangIndent;
    TextWrap algorithm;
    WhitespaceMode whitespace;
    bool clipToWidth;
    TextStyle inheritedStyle;
    bool runs; // the rows merge simple clusters into runs (cell layouts')
}

// The planned rows for recently wrapped spans, per thread (layout runs on
// one). Keyed by a hash, confirmed by comparing every authored field, text
// by content.
//
// Bounded by the spans it keeps, not only by its entries: a wrapped row holds
// a span per cluster, so a large document's rows at one width are a few
// hundred thousand spans, and a cache that kept every width a window had been
// dragged through held gigabytes the collector scanned on every collection.
// Two generations: `recent` takes every store and every hit, and once it is
// full it becomes `older`, dropping what `older` held. What the current
// layout used is in one of them, so a document's second pass at a width (the
// gutter's, then the final one) still finds every row.
//
// Within those bounds, an entry lives as long as the width of the layout that
// last used it (`beginWrapPass`) is one of the last few laid out: a pane
// keeps every row it wrapped at its width — its window, and the segments
// measured since, which a scroll jump reuses — while a drag drops each width
// it leaves. Each row holds a span per cluster and points back at its plan, a
// fragment per scalar: rows kept for widths a drag passed through were most
// of the live heap the collector scanned.
private struct WrapCache
{
    private static struct Entry
    {
        WrapCacheKey key;
        TextSpan[] spans; // the authored spans, texts copied
        TextSpan[][] lines;
        size_t width; // the layout width that last used it
    }

    private static struct Generation
    {
        Entry[][size_t] entries;
        size_t count, spans;
    }

    private Generation recent, older;
    /// Per generation: entries, and spans (authored and wrapped) kept.
    enum size_t bound = 8_192, spanBound = 1 << 19;
    /// Layout widths whose rows are kept: a few panes, each with its gutter's
    /// pass, and the chrome around them.
    enum size_t widthsKept = 8;

    // The layout widths most recently begun, the latest first; `width` is
    // the open pass's (0: none yet).
    private size_t[widthsKept] widths;
    private size_t widthCount, width, depth;

    // The spans an entry keeps alive.
    private static size_t weight(scope const(TextSpan)[] owned, scope const(TextSpan[])[] lines)
        @safe pure nothrow @nogc
    {
        size_t n = owned.length;
        foreach (row; lines)
            n += row.length;
        return n;
    }

    private static TextSpan[][] lookup(ref Generation g, size_t hash, in WrapCacheKey key,
        scope const(TextSpan)[] spans, size_t width, out TextSpan[] owned) @safe nothrow
    {
        if (auto bucket = hash in g.entries)
            foreach (ref e; *bucket)
                if (e.key == key && e.spans == spans)
                {
                    e.width = width;
                    owned = e.spans;
                    return e.lines;
                }
        return null;
    }

    /// Opens a layout pass at `layoutWidth`; a nested pass joins the open one.
    /// A width that falls out of the last `widthsKept` drops its rows.
    void begin(size_t layoutWidth) @safe nothrow
    {
        if (depth++ > 0)
            return;
        width = layoutWidth;
        size_t at = widthCount;
        foreach (i; 0 .. widthCount)
            if (widths[i] == layoutWidth)
                at = i;
        if (at == 0 && widthCount > 0)
            return;
        const dropped = at == widthCount && widthCount == widthsKept;
        if (at == widthCount && widthCount < widthsKept)
            ++widthCount;
        foreach_reverse (i; 1 .. (at < widthCount ? at + 1 : widthCount))
            widths[i] = widths[i - 1];
        widths[0] = layoutWidth;
        if (dropped)
        {
            forget(recent);
            forget(older);
        }
    }

    /// Closes the pass $(LREF begin) opened.
    void end() @safe nothrow @nogc
    {
        assert(depth > 0, "no wrap pass is open");
        --depth;
    }

    // Drops `g`'s entries last used at a width no longer kept.
    private void forget(ref Generation g) @safe nothrow
    {
        bool kept(size_t w) @safe nothrow @nogc
        {
            foreach (k; widths[0 .. widthCount])
                if (k == w)
                    return true;
            return false;
        }
        size_t[] emptied;
        foreach (hash, ref bucket; g.entries)
        {
            size_t live;
            foreach (ref e; bucket)
                if (kept(e.width))
                    bucket[live++] = e;
                else
                {
                    --g.count;
                    g.spans -= weight(e.spans, e.lines);
                }
            bucket = bucket[0 .. live];
            if (live == 0)
                emptied ~= hash;
        }
        foreach (hash; emptied)
            g.entries.remove(hash);
    }

    private void keep(size_t hash, in WrapCacheKey key, TextSpan[] owned, TextSpan[][] lines)
        @safe nothrow
    {
        const w = weight(owned, lines);
        if (recent.count >= bound || recent.spans + w > spanBound)
        {
            older = recent;
            recent = Generation.init;
        }
        recent.entries[hash] ~= Entry(key, owned, lines, width);
        ++recent.count;
        recent.spans += w;
    }

    private static size_t hashOfInput(in WrapCacheKey key, scope const(TextSpan)[] spans)
        @safe nothrow
    {
        size_t h = hashOf(key.width, hashOf(key.hangIndent, hashOf(key.algorithm,
            hashOf(key.whitespace, hashOf(key.clipToWidth)))));
        foreach (ref const s; spans)
            h = hashOf(s.text, hashOf(s.slot, hashOf(s.srcStart, h)));
        return h;
    }

    /// The rows kept for `spans` under `key`, or null. A hit in `older` moves
    /// to `recent`, so what a layout keeps using survives the next rotation.
    TextSpan[][] find(in WrapCacheKey key, scope const(TextSpan)[] spans) @safe nothrow
    {
        const hash = hashOfInput(key, spans);
        TextSpan[] owned;
        if (auto lines = lookup(recent, hash, key, spans, width, owned))
            return lines;
        if (auto lines = lookup(older, hash, key, spans, width, owned))
        {
            keep(hash, key, owned, lines);
            return lines;
        }
        return null;
    }

    /// The spans both generations keep, for the bound's test.
    size_t retainedSpans() const @safe pure nothrow @nogc => recent.spans + older.spans;

    /// The entries both generations keep, for the widths' test.
    size_t retainedEntries() const @safe pure nothrow @nogc => recent.count + older.count;

    /// `spans` with their texts copied: what an entry keeps and wraps.
    static TextSpan[] ownedCopy(scope const(TextSpan)[] spans) @safe nothrow
    {
        auto copy = new TextSpan[](spans.length);
        foreach (i, ref const s; spans)
        {
            copy[i] = s;
            copy[i].text = s.text.idup;
        }
        return copy;
    }

    /// Keeps `lines`, wrapped from `owned` (an $(LREF ownedCopy)).
    void store(in WrapCacheKey key, TextSpan[] owned, TextSpan[][] lines) @safe nothrow
        => keep(hashOfInput(key, owned), key, owned, lines);
}

private WrapCache wrapCache; // thread-local, as module variables are

/**
Opens a layout pass at `layoutWidth` over the wrap cache: the rows a pass
wraps or reuses are kept while their width is one of the last few laid out.
`layout` opens one per call, at its root's width; a nested call joins the
open pass. Close it with $(LREF endWrapPass).
*/
package void beginWrapPass(size_t layoutWidth) @safe nothrow => wrapCache.begin(layoutWidth);

/// ditto
package void endWrapPass() @safe nothrow @nogc => wrapCache.end();

/// The spans (authored and wrapped) this thread's wrap cache keeps alive: a
/// diagnostic, and what a test of its bound reads.
size_t wrapCacheRetainedSpans() @safe nothrow @nogc => wrapCache.retainedSpans;

/// Empties this thread's wrap cache: after a change its keys cannot see, or
/// before a test that measures it.
void clearWrapCache() @safe nothrow { wrapCache = WrapCache.init; }

// Fresh rows over the same spans: a caller may adjust a row's spans (a
// measured layout commits their advances) without touching the cache.
private TextSpan[][] copyRows(scope const(TextSpan[])[] lines) @safe nothrow
{
    auto rows = new TextSpan[][](lines.length);
    foreach (i, row; lines)
        rows[i] = row.dup;
    return rows;
}

private TextSpan[][] wrapSpansUncached(F)(const(TextSpan)[] spans, int width, int hangIndent,
    TextWrap algorithm, WhitespaceMode whitespace, bool clipToWidth, scope F measure,
    TextStyle inheritedStyle, bool measureMonotone, bool runs)
{
    import std.exception : enforce;
    if (algorithm == TextWrap.none && spans.length && spans[0].wrapPlan !is null)
    {
        const plan = spans[0].wrapPlan;
        const line = spans[0].wrapLine;
        enforce(line < plan.lines.length, "stale committed rich row");
        long advance;
        auto row = new TextSpan[](spans.length);
        foreach (i, ref const span; spans)
        {
            enforce(span.wrapPlan == plan && span.wrapLine == line && span.cellAdvance >= 0
                && span.cellAdvance <= long.max - advance, "inconsistent committed rich row");
            advance += span.cellAdvance;
            row[i] = span;
        }
        enforce(advance == plan.lines[line].endColumn - plan.lines[line].startColumn,
            "committed rich row advance mismatch");
        TextSpan[][] retained = [row];
        return clipToWidth ? clipSpanLines(retained, cast(size_t) width, hangIndent) : retained;
    }
    enforce(width >= 0 && hangIndent >= 0, "negative rich wrap geometry");
    size_t length;
    foreach (ref const span; spans)
    {
        enforce(span.text.length <= size_t.max - length, "rich wrap size exhausted");
        length += span.text.length;
    }
    char[] logical = new char[](length);
    auto starts = new size_t[](spans.length + 1);
    CellNoBreakSpan[] protectedSpans;
    size_t offset;
    foreach (i, ref const span; spans)
    {
        starts[i] = offset;
        logical[offset .. offset + span.text.length] = span.text[];
        if (span.noBreak && span.text.length)
        {
            if (protectedSpans.length && protectedSpans[$ - 1].end == offset)
                protectedSpans[$ - 1].end = offset + span.text.length;
            else protectedSpans ~= CellNoBreakSpan(offset, offset + span.text.length);
        }
        offset += span.text.length;
    }
    starts[$ - 1] = offset;
    WrapOptions options;
    options.width = algorithm == TextWrap.none ? CellWidth.unbounded : CellWidth.bounded(cast(ulong) width);
    options.whitespace = algorithm == TextWrap.none ? WhitespaceMode.preserve : whitespace;
    options.solver = algorithm == TextWrap.balanced ? WrapSolver.balanced : WrapSolver.greedy;
    options.noBreak = protectedSpans;
    options.tabs = TabPolicy.expand;
    CellGeometry[] geometry = [CellGeometry(options.width),
        CellGeometry(algorithm == TextWrap.none ? CellWidth.unbounded
            : CellWidth.bounded(cast(ulong)(width > hangIndent ? width - hangIndent : 0)))];
    options.geometry = geometry[];
    options.repeatLastGeometry = true;
    static if (is(F == typeof(null)))
    {
        // Projected from the plan where the planner made it: the rows keep
        // their own spans and the plan's lines, and the fragments — most of
        // what a wrap allocates — are never copied out.
        const replan = replanner(logical, options, clipToWidth, width);
        TextSpan[][] rows;
        lendCellWrapPlan(logical, options, (scope ref const WrapPlan lent) @safe {
            // What the projection keeps of the lent plan is copied
            // (`projectSpanMetadata` copies the lines); a span's bytes point
            // into `logical`, `options` or literals, not the arenas.
            ref const WrapPlan plan = *(() @trusted => &lent)();
            rows = clipToWidth
                ? projectSpanMetadata(projectWrapCells(plan, CellExtent(cast(ulong) width)).visible,
                    spans, starts, replan, runs)
                : projectSpanMetadata(plan, spans, starts, replan, runs);
        });
        return rows;
    }
    else
    {
        auto plan = uiCellPlan(logical, options, spans, starts, measure, false, inheritedStyle, measureMonotone);
        if (clipToWidth) plan = projectWrapCells(plan, CellExtent(cast(ulong) width)).visible;
        return projectSpanMetadata(plan, spans, starts);
    }
}

// Candidate bytes live in preallocated storage. The callback groups exactly
// the complete borrowed brush runs the display list can paint without copying.
private struct UiSelectionMeasure(F)
{
    F measure;
    const(TextSpan)[] authored;
    const(size_t)[] starts;
    TextStyle inheritedStyle;
    char[] buffer;
    WrapFragment[] pending;
    CellStyleSnapshot[] pendingStyles;
    size_t pendingStyleCount;
    size_t pendingCount;
    bool coalesceAll;
    struct Cached
    {
        const(WrapFragment)[] fragments;
        const(CellStyleSnapshot)[] brushes;
        long extent;
    }
    Cached[][size_t] cache;

    // Hash stable scalar identity, not a struct's padding or slice addresses.
    // The complete value comparison below remains the authority.
    static size_t cacheKey(scope const(WrapFragment)[] fragments) @safe pure nothrow @nogc
    {
        size_t key = fragments.length;
        foreach (ref const fragment; fragments)
        {
            key = key * 16_777_619 ^ fragment.consumedStart;
            key = key * 16_777_619 ^ fragment.consumedEnd;
            key = key * 16_777_619 ^ cast(size_t) fragment.kind;
            key = key * 16_777_619 ^ cast(size_t) fragment.repeat;
            key = key * 16_777_619 ^ cast(size_t) fragment.clusterOrdinal;
            key = key * 16_777_619 ^ cast(size_t) fragment.styleBefore;
        }
        return key;
    }

    TextSpan brushAt(size_t offset) const pure nothrow @nogc
    {
        size_t i;
        while (i + 1 < authored.length && starts[i + 1] <= offset) ++i;
        return authored.length ? authored[i] : TextSpan.init;
    }

    WrapResult extent(scope const(WrapFragment)[] fragments,
        scope const(CellStyleSnapshot)[] styles, ref long result)
    {
        size_t used, cursor, previousEnd;
        bool have, previousBorrowed;
        TextSpan brush;
        result = 0;
        WrapResult flush()
        {
            if (!have) return WrapResult.init;
            const width = measure(buffer[0 .. used], brush.textStyle);
            if (width < 0 || width > long.max - result)
                return WrapResult(status: WrapStatus.arithmeticExhausted);
            result += width;
            used = 0;
            have = false;
            return WrapResult.init;
        }
        while (cursor < fragments.length)
        {
            const start = cursor;
            const first = fragments[start];
            ++cursor;
            while (cursor < fragments.length && first.clusterOrdinal != ulong.max
                && fragments[cursor].clusterOrdinal == first.clusterOrdinal) ++cursor;
            size_t leader = start;
            while (leader < cursor && (fragments[leader].formatting
                || fragments[leader].omitted || fragments[leader].kind == FragmentKind.anchor)) ++leader;
            if (leader == cursor)
            {
                if (coalesceAll) continue;
                auto r = flush(); if (!r.succeeded) return r;
                previousBorrowed = false;
                continue;
            }
            auto nextBrush = fragments[leader].provenance == ProvenanceKind.synthetic
                ? TextSpan.init : brushAt(fragments[leader].consumedStart);
            const snapshot = cast(size_t) fragments[leader].styleBefore;
            if (snapshot < styles.length && !applySnapshotState(nextBrush, styles[snapshot]))
                return WrapResult(status: WrapStatus.invalidFormatting);
            nextBrush.ansiSnapshot = snapshot;
            nextBrush.textStyle = resolvedSpanStyle(nextBrush, inheritedStyle);
            size_t expected = first.clusterSourceStart;
            bool borrowed = true;
            foreach (ref const fragment; fragments[start .. cursor])
            {
                if (fragment.formatting || fragment.omitted || fragment.kind == FragmentKind.anchor) continue;
                borrowed &= fragment.kind == FragmentKind.bytes
                    && fragment.provenance == ProvenanceKind.original
                    && fragment.consumedStart == expected
                    && fragment.bytes.length == fragment.consumedEnd - fragment.consumedStart;
                expected = fragment.consumedEnd;
            }
            borrowed &= expected == first.clusterSourceEnd;
            if (have && !(coalesceAll || (previousBorrowed && borrowed
                && first.clusterSourceStart == previousEnd && sameSpanBrush(brush, nextBrush))))
            { auto r = flush(); if (!r.succeeded) return r; }
            if (!have) { brush = nextBrush; have = true; }
            foreach (ref const fragment; fragments[start .. cursor])
            {
                if (fragment.formatting || fragment.omitted || fragment.kind == FragmentKind.anchor) continue;
                const count = fragment.kind == FragmentKind.bytes ? fragment.bytes.length : fragment.repeat;
                if (count > buffer.length - used) return WrapResult(status: WrapStatus.needScratch);
                const end = used + cast(size_t) count;
                if (fragment.kind == FragmentKind.bytes) buffer[used .. end] = fragment.bytes[];
                else buffer[used .. end] = ' ';
                used = end;
            }
            previousBorrowed = borrowed;
            previousEnd = first.clusterSourceEnd;
        }
        return flush();
    }

    WrapResult request(scope const(WrapFragment)[] fragments,
        scope const(CellStyleSnapshot)[] styles, ref long result)
        nothrow @nogc
    {
        static if (__traits(compiles, {
            WrapResult delegate(scope const(WrapFragment)[], scope const(CellStyleSnapshot)[], ref long)
                @safe nothrow @nogc direct = &extent;
        }))
            return extent(fragments, styles, result);
        else
        {
            // Hashes select a bucket, never prove identity: compare complete
            // fragment and brush values so collisions cannot change selection.
            const bucket = cacheKey(fragments) in cache;
            if (bucket !is null) foreach (ref const entry; *bucket)
            {
                if (entry.fragments != fragments) continue;
                bool equal = true;
                foreach (i, ref const fragment; fragments)
                {
                    const snapshot = cast(size_t) fragment.styleBefore;
                    const brush = snapshot < styles.length ? styles[snapshot] : CellStyleSnapshot.init;
                    if (entry.brushes[i] != brush) { equal = false; break; }
                }
                if (equal) { result = entry.extent; return WrapResult.init; }
            }
            if (fragments.length > pending.length || styles.length > pendingStyles.length)
                return WrapResult(status: WrapStatus.needScratch);
            pendingCount = fragments.length;
            pending[0 .. pendingCount] = fragments[];
            pendingStyleCount = styles.length;
            pendingStyles[0 .. pendingStyleCount] = styles[];
            return WrapResult(status: WrapStatus.needResults);
        }
    }

    void measurePending()
    {
        import std.exception : enforce;
        long value;
        const r = extent(pending[0 .. pendingCount], pendingStyles[0 .. pendingStyleCount], value);
        enforce(r.succeeded, "UI candidate measurement failed");
        auto brushes = new CellStyleSnapshot[](pendingCount);
        foreach (i, ref const fragment; pending[0 .. pendingCount])
            if (fragment.styleBefore < pendingStyleCount)
                brushes[i] = pendingStyles[cast(size_t) fragment.styleBefore];
        cache[cacheKey(pending[0 .. pendingCount])] ~=
            Cached(pending[0 .. pendingCount].dup, brushes, value);
    }
}

private WrapPlan uiCellPlan(F)(const(char)[] text, WrapOptions options,
    const(TextSpan)[] spans, const(size_t)[] starts, scope F measure, bool coalesceAll = false,
    TextStyle inheritedStyle = TextStyle.init, bool measureMonotone = false)
{
    static if (is(F == typeof(null)))
        return cellWrapPlan(text, options);
    else
    {
        import std.exception : enforce;
        enforce(text.length <= (size_t.max - 8) / 8, "UI measurement storage exhausted");
        auto context = UiSelectionMeasure!F(measure, spans, starts);
        context.coalesceAll = coalesceAll;
        context.inheritedStyle = inheritedStyle;
        options.selectionMeasureMonotone = measureMonotone;
        context.buffer = new char[](text.length * 8 + 8);
        static if (!__traits(compiles, {
            WrapResult delegate(scope const(WrapFragment)[], scope const(CellStyleSnapshot)[], ref long)
                @safe nothrow @nogc direct = &context.extent;
        }))
        {
            context.pending = new WrapFragment[](text.length * 8 + 8);
            context.pendingStyles = new CellStyleSnapshot[](text.length * 8 + 8);
        }
        // WrapOptions also owns returnable indentation borrows, so its callback
        // cannot express a separate scope lifetime. Only this synchronous call
        // sees the stack delegate; WrapPlan retains no callback or context.
        scope void delegate() @safe pending;
        (() @trusted {
            options.selectionMeasure = &context.request;
            pending = &context.measurePending;
        })();
        return cellWrapPlan(text, options, pending);
    }
}

private struct ClusterPayload { const(char)[] bytes; bool borrowed; }
private size_t groupEnd(scope const ref WrapPlan plan, size_t start, size_t limit)
{
    const first = plan.fragments[start];
    if (first.clusterOrdinal == ulong.max) return start + 1;
    size_t end = start + 1;
    while (end < limit && plan.fragments[end].clusterOrdinal == first.clusterOrdinal) ++end;
    return end;
}
private ClusterPayload clusterPayload(const ref WrapPlan plan, size_t start, size_t end)
{
    import std.exception : enforce, assumeUnique;
    size_t count, expected, originalStart;
    bool have, borrowed = true;
    foreach (ref const fragment; plan.fragments[start .. end])
    {
        if (fragment.formatting || fragment.omitted || fragment.kind == FragmentKind.anchor) continue;
        const n = fragment.kind == FragmentKind.bytes ? fragment.bytes.length : fragment.repeat;
        enforce(n <= size_t.max - count, "cluster output exhausted");
        count += cast(size_t) n;
        if (!have) { originalStart = fragment.consumedStart; expected = originalStart; }
        borrowed &= fragment.kind == FragmentKind.bytes && fragment.provenance == ProvenanceKind.original
            && fragment.consumedStart == expected && fragment.bytes.length == fragment.consumedEnd - fragment.consumedStart;
        expected = fragment.consumedEnd; have = true;
    }
    if (have && borrowed && expected <= plan.source.bytes.length)
        return ClusterPayload(plan.source.bytes[originalStart .. expected],
            originalStart == plan.fragments[start].clusterSourceStart
                && expected == plan.fragments[start].clusterSourceEnd);
    char[] output = new char[](count);
    size_t offset;
    foreach (ref const fragment; plan.fragments[start .. end])
    {
        if (fragment.formatting || fragment.omitted || fragment.kind == FragmentKind.anchor) continue;
        if (fragment.kind == FragmentKind.bytes)
        { output[offset .. offset + fragment.bytes.length] = fragment.bytes[]; offset += fragment.bytes.length; }
        else
        { const n = cast(size_t) fragment.repeat; output[offset .. offset + n] = ' '; offset += n; }
    }
    // The generated payload is uniquely owned; no mutable view escapes.
    return ClusterPayload((() @trusted { return assumeUnique(output); })(), false);
}
private bool snapshotColor(scope const(char)[] parameters, ref RgbColor color) @safe pure nothrow @nogc
{
    uint[7] values;
    size_t count, position;
    while (position < parameters.length && count < values.length)
    {
        uint value;
        while (position < parameters.length && parameters[position] >= '0' && parameters[position] <= '9')
        {
            if (value > 6553) return false;
            value = value * 10 + parameters[position++] - '0';
        }
        values[count++] = value;
        if (position < parameters.length)
        { if (parameters[position] != ';' && parameters[position] != ':') return false; ++position; }
    }
    if (!count || position != parameters.length) return false;
    const code = values[0];
    if (count == 1)
    {
        uint index;
        if (code >= 30 && code <= 37) index = code - 30;
        else if (code >= 40 && code <= 47) index = code - 40;
        else if (code >= 90 && code <= 97) index = code - 90 + 8;
        else if (code >= 100 && code <= 107) index = code - 100 + 8;
        else return false;
        color = xterm256ToRgb(cast(ubyte) index); return true;
    }
    if (count >= 3 && values[1] == 5 && values[count - 1] <= 255)
    { color = xterm256ToRgb(cast(ubyte) values[count - 1]); return true; }
    if (count >= 5 && values[1] == 2 && values[count - 3] <= 255 && values[count - 2] <= 255 && values[count - 1] <= 255)
    { color = RgbColor(cast(ubyte) values[count - 3], cast(ubyte) values[count - 2], cast(ubyte) values[count - 1]); return true; }
    return false;
}
private bool applySnapshotState(ref TextSpan span, const ref CellStyleSnapshot state)
    pure nothrow @nogc
{
    const flags = state.attributes;
    span.ansiAttributes = cast(ushort)(
        ((flags & 1) ? TextAttr.bold.bits : 0)
        | ((flags & 2) ? TextAttr.dim.bits : 0)
        | ((flags & 4) ? TextAttr.italic.bits : 0)
        | ((flags & (1 << 6)) ? TextAttr.inverse.bits : 0)
        | ((flags & (1 << 7)) ? TextAttr.hidden.bits : 0)
        | ((flags & (1 << 8)) ? TextAttr.strikethrough.bits : 0));
    span.ansiUnderline = cast(UnderlineStyle) state.underline;
    if (state.foreground.length)
    {
        if (!snapshotColor(state.foreground, span.fg)) return false;
        span.hasFg = true;
    }
    if (state.background.length)
    {
        if (!snapshotColor(state.background, span.bg)) return false;
        span.hasBg = true;
        span.paintBackground = true;
    }
    if (state.linkOpen.length)
    {
        size_t start = 4;
        while (start < state.linkOpen.length && state.linkOpen[start] != ';') ++start;
        if (start < state.linkOpen.length)
        {
            const end = state.linkOpen[$ - 1] == '\x07' ? state.linkOpen.length - 1 : state.linkOpen.length - 2;
            if (start + 1 <= end) span.ansiUri = state.linkOpen[start + 1 .. end];
        }
    }
    return true;
}
private void applySnapshot(ref TextSpan span, scope const ref WrapPlan plan, size_t snapshot)
{
    import std.exception : enforce;
    if (snapshot >= plan.styles.length) return;
    span.ansiSnapshot = snapshot;
    enforce(applySnapshotState(span, plan.styles[snapshot]), "unsupported ANSI color snapshot");
}
private TextSpan[][] projectSpanMetadata(WrapPlan plan, const(TextSpan)[] authored, const(size_t)[] starts,
    WrapPlan delegate() @safe replan = null, bool runs = false)
{
    import std.exception : enforce;
    // The rows keep the lines and the source; what only projection and
    // clipping read goes when it can be planned again.
    auto retained = new RetainedPlan(plan, replan);
    if (replan !is null)
    {
        // A lent plan's lines are the planner's arenas: the rows keep a copy.
        retained.plan.lines = plan.lines.dup;
        retained.plan.fragments = null;
        retained.plan.sourceRecords = null;
        retained.plan.styles = null;
    }
    auto lines = new TextSpan[][](plan.lines.length);
    // Runs: adjacent whole clusters of one authored span, each a single
    // original fragment borrowing its bytes, under one style, merge into one
    // span listing them in `runEnds`/`runCells` — a span per word run
    // rather than per cluster, which was most of what a wrap allocated.
    //
    // The spans and the run table are built in this thread's scratch and
    // copied out once, exactly sized: rows of a few runs each, appended to,
    // doubled their blocks as often as they held spans.
    auto spans = &projectionScratch.spans;
    auto runEnds = &projectionScratch.runEnds;
    auto runCells = &projectionScratch.runCells;
    size_t used, runCount;
    scope (exit)
    {
        // Nothing of this paragraph stays reachable from the scratch.
        (*spans)[0 .. used] = TextSpan.init;
    }
    void push(T)(ref T[] array, ref size_t length, T value)
    {
        if (length == array.length)
            array.length = array.length ? array.length * 2 : 64;
        array[length++] = value;
    }
    auto rowStarts = new size_t[](plan.lines.length + 1);
    foreach (li, ref const line; plan.lines)
    {
        rowStarts[li] = used;
        scope (success) rowStarts[li + 1] = used;
        bool runOpen;    // the row's last span may take the next cluster
        size_t runFrom;  // its authored span
        size_t cursor = line.fragmentsStart;
        while (cursor < line.fragmentsEnd)
        {
            const end = groupEnd(plan, cursor, line.fragmentsEnd);
            const payload = clusterPayload(plan, cursor, end);
            bool leader;
            foreach (fi; cursor .. end)
            {
                const fragment = plan.fragments[fi];
                if (fragment.kind == FragmentKind.anchor) continue;
                const text = fragment.kind == FragmentKind.bytes ? fragment.bytes : renderedSpaces(fragment.repeat);
                const first = fragment.consumedStart, last = fragment.consumedEnd;
                // The first span that ends past it.
                size_t si, past = authored.length;
                while (si < past)
                {
                    const mid = (si + past) / 2;
                    if (starts[mid + 1] <= first)
                        si = mid + 1;
                    else
                        past = mid;
                }
                bool emitted;
                do
                {
                    TextSpan span;
                    size_t begin = first, finish = last;
                    if (fragment.provenance != ProvenanceKind.synthetic && si < authored.length)
                    {
                        span = authored[si];
                        begin = first > starts[si] ? first : starts[si];
                        finish = last < starts[si + 1] ? last : starts[si + 1];
                        if (begin >= finish) break;
                        span.text = fragment.provenance == ProvenanceKind.original
                            ? authored[si].text[begin - starts[si] .. finish - starts[si]] : text;
                        span.sourceRelation = authored[si].srcStart == size_t.max ? ProvenanceKind.synthetic
                            : authored[si].sourceRelation == ProvenanceKind.original ? fragment.provenance : authored[si].sourceRelation;
                        if (span.srcStart != size_t.max && authored[si].sourceRelation == ProvenanceKind.original
                            && authored[si].srcEnd >= authored[si].srcStart
                            && authored[si].srcEnd - authored[si].srcStart == authored[si].text.length
                            && fragment.provenance == ProvenanceKind.original)
                        { span.srcStart = authored[si].srcStart + begin - starts[si]; span.srcEnd = authored[si].srcStart + finish - starts[si]; }
                        else if (span.srcStart != size_t.max && span.sourceRelation == ProvenanceKind.original)
                            span.sourceRelation = ProvenanceKind.replacement;
                    }
                    else
                    { span.text = text; span.sourceRelation = ProvenanceKind.synthetic; }
                    span.wrapPlan = retained; span.wrapLine = li;
                    span.logicalGroup = fragment.clusterOrdinal;
                    span.logicalStart = fragment.clusterOrdinal == ulong.max ? fragment.sourceStart : fragment.clusterSourceStart;
                    span.logicalEnd = fragment.clusterOrdinal == ulong.max ? fragment.sourceEnd : fragment.clusterSourceEnd;
                    span.consumedStart = begin; span.consumedEnd = finish;
                    span.cellAdvance = emitted ? 0 : fragment.advance;
                    span.formatting = fragment.formatting;
                    span.projectionRelation = fragment.provenance;
                    span.syntheticReason = fragment.reason;
                    if (!leader && !fragment.formatting)
                    { span.clusterText = payload.bytes; span.clusterTextBorrowed = payload.borrowed; leader = true; }
                    applySnapshot(span, plan, cast(size_t) fragment.styleBefore);
                    const simple = runs && end == cursor + 1 && begin == first && finish == last
                        && fragment.kind == FragmentKind.bytes && fragment.provenance == ProvenanceKind.original
                        && !fragment.formatting && !fragment.omitted && fragment.clusterOrdinal != ulong.max
                        && span.logicalStart == begin && span.logicalEnd == finish && payload.borrowed
                        && fragment.advance >= 0 && fragment.advance <= ubyte.max && finish <= uint.max;
                    if (simple && runOpen && runFrom == si)
                    {
                        auto prev = &(*spans)[used - 1];
                        // A linear run continues where the last cluster's
                        // source ended; any other repeats its span's range.
                        const sourceFollows = runIsLinear(span)
                            ? prev.srcEnd == span.srcStart
                            : prev.srcStart == span.srcStart && prev.srcEnd == span.srcEnd;
                        if (prev.consumedEnd == begin && prev.ansiSnapshot == span.ansiSnapshot
                            && prev.sourceRelation == span.sourceRelation && sourceFollows
                            && prev.logicalGroup + (prev.runClusters ? prev.runClusters : 1) == fragment.clusterOrdinal)
                        {
                            if (!prev.runClusters)
                            {
                                prev.runFirst = cast(uint) runCount;
                                size_t cellCount = runCount;
                                push(*runEnds, runCount, cast(uint) prev.logicalEnd);
                                push(*runCells, cellCount, cast(ubyte) prev.cellAdvance);
                                prev.runClusters = 1;
                            }
                            size_t cellCount = runCount;
                            push(*runEnds, runCount, cast(uint) finish);
                            push(*runCells, cellCount, cast(ubyte) fragment.advance);
                            ++prev.runClusters;
                            prev.text = authored[si].text[prev.consumedStart - starts[si] .. finish - starts[si]];
                            if (runIsLinear(span))
                                prev.srcEnd = span.srcEnd;
                            prev.consumedEnd = prev.logicalEnd = finish;
                            prev.cellAdvance += fragment.advance;
                            prev.clusterText = plan.source.bytes[prev.logicalStart .. finish];
                            break; // the whole fragment, in one authored span
                        }
                    }
                    runOpen = simple;
                    runFrom = si;
                    push(*spans, used, span);
                    emitted = true;
                    if (fragment.provenance != ProvenanceKind.original || fragment.provenance == ProvenanceKind.synthetic) break;
                    ++si;
                } while (si < authored.length && starts[si] < last);
            }
            cursor = end;
        }
    }
    auto all = (*spans)[0 .. used].dup;
    foreach (li; 0 .. lines.length)
        lines[li] = all[rowStarts[li] .. rowStarts[li + 1]];
    if (runCount)
    {
        retained.runEnds = (*runEnds)[0 .. runCount].dup;
        retained.runCells = (*runCells)[0 .. runCount].dup;
    }
    return lines;
}

// `projectSpanMetadata`'s scratch, per thread (projection wraps nothing, so
// it is never re-entered).
private struct ProjectionScratch
{
    TextSpan[] spans;
    uint[] runEnds;
    ubyte[] runCells;
}
private ProjectionScratch projectionScratch;

/// Allocation occurs only at layout's commit boundary. Existing immutable plans
/// are projected, never concatenated, segmented, selected, or measured again.
TextSpan[][] clipSpanLines(TextSpan[][] lines, size_t maximum, int hangIndent = 0)
{
    import std.exception : enforce;
    enforce(hangIndent >= 0, "negative hanging indent");
    auto output = new TextSpan[][](lines.length);
    // The visible projection per capacity and plan: retained for the rows,
    // and whole for this call's walk.
    static struct Clipped { const(RetainedPlan)* retained; WrapPlan whole; }
    Clipped[const(RetainedPlan)*][size_t] cache;
    foreach (li, row; lines)
    {
        size_t capacity = li && cast(size_t) hangIndent < maximum ? maximum - hangIndent
            : li && hangIndent ? 0 : maximum;
        if (!row.length) { output[li] = row; continue; }
        const source = row[0].wrapPlan;
        enforce(source !is null && row[0].wrapLine < source.lines.length, "rich row lacks committed plan");
        const lineIndex = row[0].wrapLine;
        foreach (ref const span; row) enforce(span.wrapPlan == source && span.wrapLine == lineIndex, "mixed rich row plans");
        const line = source.lines[lineIndex];
        if (line.endColumn - line.startColumn <= capacity)
        { output[li] = row; continue; }
        // Clipped by cluster: a run splits back into the clusters it covers.
        foreach (ref const span; row)
            if (span.runClusters > 1)
            {
                row = explodeRuns(row);
                break;
            }
        Clipped clipped;
        auto byCapacity = capacity in cache;
        if (byCapacity !is null)
        {
            auto found = source in *byCapacity;
            if (found !is null) clipped = *found;
        }
        if (clipped.retained is null)
        {
            // Rare (a row wider than its box): the clipped plan stays whole.
            const sourceWhole = source.whole;
            auto projection = projectWrapCells(sourceWhole, CellExtent(capacity));
            clipped = Clipped(new RetainedPlan(projection.visible), projection.visible);
            cache[capacity][source] = clipped;
        }
        const visible = clipped.retained;
        const whole = &clipped.whole;
        auto projected = new TextSpan[](row.length);
        foreach (i, ref const original; row)
        {
            TextSpan span = original;
            span.wrapPlan = visible;
            span.cellAdvance = 0;
            bool retained = original.formatting;
            ClusterPayload payload;
            const visibleLine = whole.lines[lineIndex];
            size_t cursor = visibleLine.fragmentsStart;
            while (cursor < visibleLine.fragmentsEnd)
            {
                const end = groupEnd(*whole, cursor, visibleLine.fragmentsEnd);
                const f = whole.fragments[cursor];
                const matches = original.logicalGroup != ulong.max && f.clusterOrdinal == original.logicalGroup;
                if (matches)
                {
                    span.projectionRelation = f.clusterProvenance;
                    bool any;
                    foreach (ref const fragment; whole.fragments[cursor .. end])
                    {
                        any |= !fragment.omitted && !fragment.formatting && fragment.kind != FragmentKind.anchor;
                        if (fragment.consumedStart == original.consumedStart && fragment.consumedEnd == original.consumedEnd
                            && !fragment.formatting && !fragment.omitted) span.cellAdvance = original.cellAdvance ? fragment.advance : 0;
                    }
                    retained |= any;
                    if (original.clusterText.length) payload = clusterPayload(*whole, cursor, end);
                    break;
                }
                cursor = end;
            }
            if (!retained)
            { span.text = null; span.clusterText = null; span.clusterTextBorrowed = false; span.projectionRelation = ProvenanceKind.omission; }
            else if (original.clusterText.length)
            {
                span.clusterText = payload.bytes; span.clusterTextBorrowed = payload.borrowed;
                if (original.projectionRelation != ProvenanceKind.original) span.text = payload.bytes;
            }
            projected[i] = span;
        }
        output[li] = projected;
    }
    return output;
}
/// Complete retained line advance, never the sum of independently measured spans.
int spanLineWidth(scope const(TextSpan)[] spans)
{
    import std.exception : enforce;
    long width;
    if (spans.length && spans[0].wrapPlan !is null)
    {
        const plan = spans[0].wrapPlan;
        enforce(spans[0].wrapLine < plan.lines.length, "stale rich line");
        foreach (ref const span; spans)
            enforce(span.wrapPlan == plan && span.wrapLine == spans[0].wrapLine, "mixed rich line plans");
        const line = plan.lines[spans[0].wrapLine];
        width = line.endColumn - line.startColumn;
    }
    else
    {
        char[] logical;
        foreach (ref const span; spans) logical ~= span.text;
        const plan = cellWrapPlan(logical, WrapOptions(width: CellWidth.unbounded));
        foreach (ref const line; plan.lines)
            if (line.endColumn - line.startColumn > width) width = line.endColumn - line.startColumn;
    }
    enforce(width >= 0 && width <= int.max, "UI line extent exhausted");
    return cast(int) width;
}

private const(char)[] renderedSpaces(ulong count)
{
    import std.exception : enforce;
    enforce(count <= size_t.max, "rich tab expansion exhausted");
    char[] spaces = new char[](cast(size_t) count);
    spaces[] = ' ';
    return spaces;
}
private size_t borrowedOffset(scope const(char)[] parent, scope const(char)[] child) @trusted pure nothrow @nogc
{
    const p = cast(size_t) parent.ptr, c = cast(size_t) child.ptr;
    return c >= p && c - p <= parent.length && child.length <= parent.length - (c - p) ? c - p : size_t.max;
}

@("ui.wrap.ownedClustersAndTransformedIdentity") unittest
{
    assert(wrapLines("e\u0301x", 1) == ["e\u0301", "x"]);
    assert(wrapLines("a\n\n", 8) == ["a", "", ""]);
    TextSpan[] spans = [TextSpan("e", srcStart: 10, srcEnd: 11),
        TextSpan("\u0301x", srcStart: 11, srcEnd: 14)];
    const lines = wrapSpans(spans, 1);
    assert(lines.length == 2 && lines[1].length == 1);
    assert(lines[1][0].text == "x" && lines[1][0].srcStart == 13 && lines[1][0].srcEnd == 14);
    assert(lines[1][0].wrapPlan !is null && lines[1][0].logicalStart == 3);
    const prose = wrapSpans([TextSpan("a  b", srcStart: 100, srcEnd: 120)], 8);
    assert(prose[0][1].text == " " && prose[0][1].srcStart == 100 && prose[0][1].srcEnd == 120
        && prose[0][1].sourceRelation == ProvenanceKind.replacement);
}

@("ui.wrap.measuredSelection.fullRenderedRunRounding") unittest
{
    import sparkles.base.text.grapheme : visibleWidth;
    static int direct(scope const(char)[] s, in TextStyle st)
        pure nothrow @nogc => (cast(int) visibleWidth(s) + 1) / 2;
    static int allocating(scope const(char)[] s, in TextStyle st)
    {
        const copy = s.idup;
        return (cast(int) visibleWidth(copy) + 1) / 2;
    }
    foreach (algorithm; [TextWrap.greedy, TextWrap.balanced])
    {
        // Rounding isolated glyphs would reject this fitting complete run.
        assert(wrapLines("a a", 2, algorithm, -1, &direct) == ["a a"]);
        assert(wrapLines("a a", 2, algorithm, -1, &allocating) == ["a a"],
            "measurers outside the solver's attributes keep exact selection");
    }
}

@("ui.wrap.measuredSelection.nonmonotoneRemainsExact")
@safe
unittest
{
    // A fitting short candidate, an over-capacity middle candidate, and a
    // fitting longer candidate forbid the monotone-tail shortcut.
    static int width(scope const(char)[] text, in TextStyle style)
        pure nothrow @nogc => text.length == 3 ? 3 : 1;
    assert(wrapLines("a b c", 1, TextWrap.greedy, -1, &width) == ["a b c"]);
}

@("ui.wrap.measuredSelection.ansiBrushPreservesInheritedTypography")
@safe
unittest
{
    import sparkles.base.text.grapheme : visibleWidth;
    import sparkles.ui.style : FontRole, TypeStep;
    static int width(scope const(char)[] text, in TextStyle style)
        pure nothrow @nogc
    {
        assert(style.fontRole == FontRole.ui && style.typeStep == TypeStep.title);
        return cast(int) visibleWidth(text) * (style.bold ? 2 : 1);
    }
    const inherited = TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.title);
    foreach (algorithm; [TextWrap.greedy, TextWrap.balanced])
    {
        auto lines = wrapSpans([TextSpan("\x1b[1;4:3mab\x1b[22mcd")], 4, 0,
            algorithm, WhitespaceMode.preserve, false, &width, inherited);
        assert(lines.length == 2);
        string[] visible;
        foreach (line; lines)
        {
            string text;
            foreach (ref const span; line)
            {
                if (span.formatting || !span.clusterText.length) continue;
                text ~= span.clusterText;
                const style = resolvedSpanStyle(span, inherited);
                assert(style.fontRole == FontRole.ui && style.typeStep == TypeStep.title);
                assert(style.underline == UnderlineStyle.curly);
                assert(style.bold == (span.clusterText == "a" || span.clusterText == "b"));
            }
            visible ~= text;
        }
        assert(visible == ["ab", "cd"]);
    }
}

@("ui.wrap.cacheReturnsTheSamePlanAsAFreshWrap")
@safe unittest
{
    // A repeat of the same spans and parameters is served from the cache:
    // the rows equal a fresh plan's, and they are the caller's own.
    const spans = [TextSpan("a long line that will wrap at ten cells", srcStart: 3)];
    auto first = wrapSpans(spans, 10);
    auto second = wrapSpans(spans, 10);
    assert(first.length == second.length && first.length > 1);
    foreach (i; 0 .. first.length)
        assert(first[i] == second[i]);
    second[0][0].paintAdvance = 7; // a measured layout commits advances
    assert(wrapSpans(spans, 10)[0][0].paintAdvance != 7, "the cache is not the caller's rows");

    // Any authored field takes part: another source range is another key.
    const moved = [TextSpan("a long line that will wrap at ten cells", srcStart: 9)];
    assert(wrapSpans(moved, 10)[0][0].srcStart != first[0][0].srcStart);
    assert(wrapSpans(spans, 12).length != 0, "another width is planned anew");
}

@("ui.wrap.sharedWrapSpans.keepsABoundedSetOfRows")
@safe unittest
{
    import std.conv : text;

    // Paragraphs wrapped at width after width, as a window dragged across a
    // large document wraps them: what the cache keeps stays within its two
    // generations, and the rows the current width just used are still there.
    wrapCache = WrapCache.init;
    auto paragraphs = new TextSpan[][](64);
    foreach (i, ref p; paragraphs)
        p = [TextSpan(text("paragraph ", i, " with enough words to wrap into several rows"))];
    // More entries than a generation holds, so the generations rotate.
    foreach (width; 10 .. 150)
        foreach (ref p; paragraphs)
            cast(void) sharedWrapSpans(p, width);
    assert(wrapCache.recent.count <= WrapCache.bound && wrapCache.older.count <= WrapCache.bound);
    assert(wrapCache.retainedSpans <= 2 * WrapCache.spanBound + 64);

    // Laid out a pass a width, as a drag lays a pane out: only the last few
    // widths' rows stay.
    foreach (width; 10 .. 40)
    {
        beginWrapPass(width);
        foreach (ref p; paragraphs)
            cast(void) sharedWrapSpans(p, width);
        endWrapPass();
    }
    assert(wrapCache.retainedEntries <= WrapCache.widthsKept * paragraphs.length,
        text(wrapCache.retainedEntries));
    foreach (ref p; paragraphs)
    {
        const kept = sharedWrapSpans(p, 39);
        assert(kept is sharedWrapSpans(p, 39), "the last width's rows, kept");
    }
    wrapCache = WrapCache.init;
}

@("ui.wrap.sharedWrapSpans.keepsTheRowsOfTheWidthsInUse")
@safe unittest
{
    import std.conv : text;

    // A pane laid out at one width keeps every row it wrapped there — a
    // document's worth, far past what a drag keeps a width — while other
    // layouts (another pane, the chrome, a gutter's pass) run in between.
    wrapCache = WrapCache.init;
    auto paragraphs = new TextSpan[][](256);
    foreach (i, ref p; paragraphs)
        p = [TextSpan(text("paragraph ", i, " of a long document, with words enough to wrap"))];
    auto first = new const(TextSpan[])[][](paragraphs.length);
    beginWrapPass(40);
    foreach (i, ref p; paragraphs)
        first[i] = sharedWrapSpans(p, 40);
    endWrapPass();
    foreach (other; 1 .. WrapCache.widthsKept)
    {
        beginWrapPass(100 + other);
        cast(void) sharedWrapSpans(paragraphs[0], cast(int) (100 + other));
        // A nested layout joins the open pass: it is not another width.
        beginWrapPass(7);
        endWrapPass();
        endWrapPass();
    }
    beginWrapPass(40);
    foreach (i, ref p; paragraphs)
        assert(sharedWrapSpans(p, 40) is first[i], text("paragraph ", i, " wrapped again"));
    endWrapPass();

    // Once as many other widths have been laid out since, its rows go.
    foreach (other; 0 .. WrapCache.widthsKept)
    {
        beginWrapPass(200 + other);
        cast(void) sharedWrapSpans(paragraphs[0], cast(int) (200 + other));
        endWrapPass();
    }
    assert(wrapCache.retainedEntries <= WrapCache.widthsKept, text(wrapCache.retainedEntries));
    beginWrapPass(40);
    assert(sharedWrapSpans(paragraphs[1], 40) !is first[1], "dropped with its width");
    endWrapPass();
    wrapCache = WrapCache.init;
}

@("ui.wrap.RetainedPlan.aCachedRowKeepsNoFragments")
@safe unittest
{
    // A cached row's plan keeps its lines and source, not its fragments.
    // Clipping it narrower plans the fragments again, and clips it as the
    // whole plan would: wide clusters, a combining mark, a tab, a no-break span.
    const spans = [TextSpan("wrap 日本語 café and\ttabs ", srcStart: 0),
        TextSpan("kept-together", noBreak: true), TextSpan(" — and more words")];
    const rows = sharedWrapSpans(spans, 14);
    assert(rows.length > 1);
    const plan = rows[0][0].wrapPlan;
    assert(plan.fragments.length == 0 && plan.sourceRecords.length == 0
        && plan.styles.length == 0, "the cached plan dropped its fragments");
    const whole = plan.whole;
    assert(whole.fragments.length > 0 && whole.lines == plan.lines
        && whole.source.bytes == plan.source.bytes, "planned again, the same");

    // The same rows over the whole plan: the oracle for clipping.
    auto wholePlan = new RetainedPlan(whole);
    foreach (capacity; 0 .. 15)
        foreach (li, row; rows)
        {
            // (A run splits by the run table its own plan holds: split it first.)
            auto slim = row.dup, full = explodeRuns(row);
            foreach (ref span; full)
                span.wrapPlan = wholePlan;
            auto a = explodeRuns(clipSpanLines([slim], capacity)[0]), b = clipSpanLines([full], capacity)[0];
            assert(a.length == b.length);
            foreach (i; 0 .. a.length)
            {
                a[i].wrapPlan = b[i].wrapPlan = null;
                assert(a[i] == b[i], "clipped as the whole plan clips it");
            }
        }
}

@("ui.wrap.sharedWrapSpans.servesTheCachedRows")
@safe unittest
{
    // The read-only entry point hands out the cache's rows, not copies: a
    // layout that only reads them pays a lookup, not a copy per row.
    const spans = [TextSpan("a long line that will wrap at ten cells", srcStart: 4)];
    const first = sharedWrapSpans(spans, 10);
    const second = sharedWrapSpans(spans, 10);
    assert(first.length > 1 && first.length == second.length);
    foreach (i; 0 .. first.length)
        assert(first[i] is second[i], "the same row, shared");
    static assert(!__traits(compiles, { auto rows = sharedWrapSpans(spans, 10); rows[0] = null; }),
        "a row cannot be reseated");

    // `wrapSpans` still gives the caller rows of its own: a span per cluster,
    // the shared rows' runs split back into theirs (each planned on its own).
    auto own = wrapSpans(spans, 10);
    assert(own.length == first.length);
    foreach (i; 0 .. own.length)
    {
        auto shared_ = explodeRuns(first[i]);
        assert(own[i] !is first[i] && own[i].length == shared_.length);
        foreach (j; 0 .. own[i].length)
        {
            auto a = own[i][j], b = shared_[j];
            a.wrapPlan = b.wrapPlan = null;
            assert(a == b);
        }
    }
}

@("ui.wrap.cachedRowsOutliveTheCallersBuffer")
@safe unittest
{
    // A caller that reuses its text buffer: the first wrap's rows must not
    // read the buffer's later contents when the same text comes again.
    char[] buffer = "alpha beta gamma delta".dup;
    cast(void) wrapSpans([TextSpan(buffer)], 11);
    buffer[] = "omega omega omega omega"[0 .. buffer.length];
    auto again = wrapSpans([TextSpan("alpha beta gamma delta")], 11);
    string row;
    foreach (ref span; again[0])
        row ~= span.text;
    assert(row == "alpha beta", row);
}
