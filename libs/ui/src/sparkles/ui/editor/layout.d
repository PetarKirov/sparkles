/**
A cell-grid paragraph layout and the editor context that answers from it
(`EDT7`; editor application `EAP17`–`EAP18`).

`ParagraphLayout` lays out one logical line — a bidi paragraph — as grapheme
clusters on terminal cells: base resolves the paragraph's levels (UAX #9),
its line opportunities (UAX #14) and each cluster's width, and the layout
wraps greedily at the opportunities, resolves each visual row's levels and
orders its clusters (L1, L2). It owns no Unicode algorithm of its own.

`LayoutContext` is an `isEditContext` that answers every editor query —
visual rows, vertical columns, visual Left/Right, Home/End and the input
method's caret area — from that one layout. A view draws the same rows with
`visualRowSpans` (`sparkles.ui.components.editor`) and hit-tests through
`caretAtColumn`, so drawing, hits and motion share one result for a revision.
Layouts are a pure function of the text's bytes and the options, so a result
is reused only for byte-equal text: a stale layout cannot direct an edit.

Cells are the toolkit's cell grid. Proportional shaped flow belongs to
`sparkles:text-layout` and is not attempted here; within a cluster, a font
still shapes, but joining across clusters on the grid is the renderer's.

Specification: `docs/specs/editor/SPEC.md` §5, `docs/specs/ui/editor.md` §2.
*/
module sparkles.ui.editor.layout;

import core.time : MonoTime;

import std.algorithm.mutation : swap;

import sparkles.base.buffer : SharedBuffer, UniqueBuffer;
import sparkles.base.text.bidi : BidiCell, BidiDirection, BidiLineWorkspace, BidiParagraph, BidiWorkspace,
    bidiRemovedLevel, resolveBidiLine, resolveBidiParagraph;
import sparkles.base.text.line_break : LineBreakWorkspaceEntry, lineOpportunities;
import sparkles.base.text.seek : nextGraphemeBoundary;
import sparkles.base.text.unicode_algorithm : UnicodeBoundary, UnicodeBoundaryKind;
import sparkles.base.text.unicode_tables : BidiClass, LineBreakClass, bidiClass, bidiMirror;
import sparkles.base.text.utf : UtfMode, UtfToken, UtfTokenKind, decodeToken;
import sparkles.base.text.width : ClusterWidthState;
import sparkles.text_buffer.summary : Affinity;
import sparkles.text_buffer.text : Text;
import sparkles.ui.editor.command : Boundary;
import sparkles.ui.editor.context : CaretTarget, VisualLine, isEditContext;
import sparkles.ui.editor.selection : EditRange;
import sparkles.ui.geometry : Rect;

/// One grapheme cluster of a paragraph, in logical order.
struct LayoutCluster
{
    /// Source bytes `[start, end)`.
    size_t start;
    /// ditto
    size_t end;
    /// Terminal cells it occupies.
    uint cells;
    /// Its resolved bidi level on its row: odd is right-to-left.
    ubyte level;
    /// Its index in its row's visual order, from the left.
    uint visual;
    /// The L4 mirrored glyph a right-to-left single scalar draws, or 0.
    dchar mirrored;
    /// It is white space a soft wrap may leave hanging past the row's end.
    bool space;
    /// A row may end after it (UAX #14); never after the paragraph's last.
    bool breakAfter;

@safe pure nothrow @nogc:
    /// Whether it reads right to left.
    bool rtl() const scope => (level & 1) != 0;
    /// The caret at its visual left edge.
    CaretTarget leftEdge() const scope
        => rtl ? CaretTarget(end, Affinity.before) : CaretTarget(start, Affinity.after);
    /// The caret at its visual right edge.
    CaretTarget rightEdge() const scope
        => rtl ? CaretTarget(start, Affinity.after) : CaretTarget(end, Affinity.before);
}

/// One visual row: the clusters `[first, last)` of its paragraph.
struct LayoutRow
{
    /// Source bytes `[start, end)`; `end` is before any line break.
    size_t start;
    /// ditto
    size_t end;
    /// Logical cluster indices `[first, last)`.
    size_t first;
    /// ditto
    size_t last;
    /// Total cells.
    uint cells;
    /// Where its first cluster starts, past the paragraph's left edge.
    uint indent;
    /// Whether any cluster on the row reads right to left.
    bool mixed;

@safe pure nothrow @nogc:
    /// Caret stops: one more than the clusters.
    size_t stops() const scope => last - first + 1;
    /// As the step's visual line.
    VisualLine line() const scope => VisualLine(start, end);
}

/// A cluster where another layout shows it (`ParagraphLayout.ofPlaced`).
struct PlacedCluster
{
    /// Source bytes `[start, end)`.
    size_t start;
    /// ditto
    size_t end;
    /// Its visual row, from 0.
    uint row;
    /// Its edges, from the paragraph's left, in the layout's unit.
    uint left;
    /// ditto
    uint right;
    /// It reads right to left.
    bool rtl;
    /// It is white space.
    bool space;
}

/// How paragraphs are laid out.
struct LayoutOptions
{
    /// Wrap rows at this many cells; 0 never wraps.
    size_t wrapCells;
    /// The paragraph direction (UAX #9 P2–P3 when `automatic`).
    BidiDirection direction = BidiDirection.automatic;
}

/**
One paragraph laid out in visual rows. Buffers are reference-counted and
copied on write, so a layout copies cheaply and a context holding one stays
copyable.
*/
struct ParagraphLayout
{
    /// The logical line, `[start, end)` before its break.
    size_t start;
    /// ditto
    size_t end;
    /// The logical line's index.
    size_t line;
    /// The paragraph embedding level: 1 for a right-to-left paragraph.
    ubyte baseLevel;
    /// Its levels were resolved (UAX #9): it holds right-to-left or explicit
    /// bidi text, or was asked to read right to left. An edit lays such a
    /// paragraph out whole (`edit`).
    bool bidi;
    SharedBuffer!(LayoutCluster, 8) clusters;
    SharedBuffer!(LayoutRow, 1) rows;
    /// Per row, logical cluster indices from the left: row `r`'s are
    /// `order[r.first .. r.last]`.
    SharedBuffer!(uint, 8) order;

@safe pure nothrow @nogc:

    /// Lay out logical line `line` of `text`.
    static ParagraphLayout of(in Text text, size_t line, in LayoutOptions options)
    {
        ParagraphLayout p;
        p.line = line;
        p.start = text.lineStart(line);
        p.end = text.lineEnd(line);
        UniqueBuffer!(char, 256) bytes;
        bytes.length = p.end - p.start;
        text.copyTo(p.start, p.end, bytes[]);
        p.build(bytes[], options);
        return p;
    }

    /// Lay out `bytes`, one paragraph with no break, at source offset `start`.
    static ParagraphLayout ofBytes(scope const(char)[] bytes, in LayoutOptions options,
        size_t start = 0)
    {
        ParagraphLayout p;
        p.start = start;
        p.end = start + bytes.length;
        p.build(bytes, options);
        return p;
    }

    /**
    A paragraph laid out elsewhere: `placed`, its clusters in logical order,
    where they are shown. The graphemes of `bytes`, the line's, that none of
    them holds (white space hanging at a row's end) are clusters of no width
    there.
    */
    static ParagraphLayout ofPlaced(scope const(char)[] bytes, size_t start, size_t line, bool rtl,
        scope const(PlacedCluster)[] placed)
    {
        const end = start + bytes.length;
        ParagraphLayout p;
        p.start = start;
        p.end = end;
        p.line = line;
        p.baseLevel = rtl;
        UniqueBuffer!(uint, 64) lefts;
        size_t first;
        void add(size_t from, size_t to, bool reversed, bool space, uint left, uint right)
        {
            LayoutCluster c = {start: from, end: to, cells: right - left, level: reversed, space: space};
            p.clusters.put(c);
            lefts.put(left);
        }
        void hang(size_t from, size_t to, bool reversed, uint at)
        {
            while (from < to)
            {
                const next = start + nextGraphemeBoundary(bytes, from - start);
                add(from, next < to ? next : to, reversed, true, at, at);
                from = next;
            }
        }
        // The row's hanging end, its summary and its visual order.
        void finish(size_t to)
        {
            uint low = uint.max, high;
            foreach (i; first .. p.clusters.length)
            {
                low = lefts[i] < low ? lefts[i] : low;
                high = lefts[i] + p.clusters[i].cells > high ? lefts[i] + p.clusters[i].cells : high;
            }
            if (low == uint.max)
                low = 0;
            const at = p.clusters.length > first ? p.clusters[p.clusters.length - 1].end
                : p.rows.length ? p.rows[p.rows.length - 1].end : start;
            hang(at, to, rtl, rtl ? low : high);
            p.addRow(first, p.clusters.length);
            ref row = p.rows[p.rows.length - 1];
            row.indent = low;
            row.cells = high - low;
            auto order = p.order[row.first .. row.last];
            import std.algorithm.sorting : sort;

            // Of those at one place, which way they read orders them.
            order.sort!((a, b) {
                if (lefts[a] != lefts[b])
                    return lefts[a] < lefts[b];
                const ra = p.clusters[a].rtl, rb = p.clusters[b].rtl;
                return ra != rb ? ra : ra ? a > b : a < b;
            });
            foreach (k, c; order)
            {
                p.clusters[c].visual = cast(uint) k;
                row.mixed |= p.clusters[c].rtl;
            }
            first = p.clusters.length;
        }
        foreach (i, ref const c; placed)
        {
            if (i && c.row != placed[i - 1].row)
                finish(c.start);
            const at = p.clusters.length ? p.clusters[p.clusters.length - 1].end : start;
            hang(at, c.start, c.rtl, c.rtl ? c.right : c.left);
            add(c.start, c.end, c.rtl, c.space, c.left, c.right);
        }
        finish(end);
        return p;
    }

    /// Whether it reads right to left.
    bool rtl() const scope => (baseLevel & 1) != 0;

    /// The row holding the caret `position` with `affinity`: at a soft wrap,
    /// `before` is the earlier row's end and `after` the later row's start.
    size_t rowOf(size_t position, Affinity affinity) const scope
    {
        size_t lo = 0, hi = rows.length;
        while (hi - lo > 1)
        {
            const mid = (lo + hi) / 2;
            if (rows[mid].start <= position) lo = mid;
            else hi = mid;
        }
        if (lo > 0 && rows[lo].start == position && affinity == Affinity.before)
            --lo;
        return lo;
    }

    /// The row whose start is `start`, or the nearest before it.
    size_t rowStarting(size_t start) const scope => rowOf(start, Affinity.after);

    /// The cluster index with `end == position` (`before`) or
    /// `start == position` (`after`) on row `row`, or `size_t.max`.
    private size_t clusterAt(in LayoutRow row, size_t position, Affinity affinity) const scope
    {
        size_t lo = row.first, hi = row.last;
        while (lo < hi)
        {
            const mid = (lo + hi) / 2;
            const at = affinity == Affinity.before ? clusters[mid].end : clusters[mid].start;
            if (at < position) lo = mid + 1;
            else hi = mid;
        }
        if (lo < row.last)
        {
            const at = affinity == Affinity.before ? clusters[lo].end : clusters[lo].start;
            if (at == position) return lo;
        }
        return size_t.max;
    }

    /// The caret stop, from 0 at the row's left edge, of `position` and
    /// `affinity` on row `r`; the other affinity answers when its own has no
    /// cluster on the row.
    size_t stopOf(size_t r, size_t position, Affinity affinity) const scope
    {
        const row = rows[r];
        foreach (attempt; 0 .. 2)
        {
            const a = attempt == 0 ? affinity : affinity == Affinity.before ? Affinity.after : Affinity.before;
            const c = clusterAt(row, position, a);
            if (c == size_t.max) continue;
            const cluster = clusters[c];
            const rightSide = cluster.rtl ? a == Affinity.after : a == Affinity.before;
            return cluster.visual + (rightSide ? 1 : 0);
        }
        return 0;
    }

    /**
    The source bytes `[from, to]` of up to `limit` rows from row `first`: a
    row covers a contiguous logical range, whatever its visual order. The
    whole paragraph when it has no such rows.
    */
    size_t[2] rowBytes(size_t first, size_t limit) const scope
    {
        const count = rows.length;
        if (first >= count || limit == 0)
            return [start, end];
        const last = limit < count - first ? first + limit - 1 : count - 1;
        return [rows[first].start, last + 1 == count ? end : rows[last].end];
    }

    /// The cluster `k` places from the left on row `r`.
    ref const(LayoutCluster) visualCluster(size_t r, size_t k) const return scope
        => clusters[order[rows[r].first + k]];

    /// The caret at stop `k` of row `r`: the right edge of the cluster before
    /// it, or at the left edge the first cluster's left edge.
    CaretTarget stopTarget(size_t r, size_t k) const scope
    {
        const row = rows[r];
        if (row.first == row.last)
            return CaretTarget(row.start, Affinity.before);
        return k == 0 ? visualCluster(r, 0).leftEdge : visualCluster(r, k - 1).rightEdge;
    }

    /// The cells left of stop `k` on row `r`.
    size_t stopCells(size_t r, size_t k) const scope
    {
        size_t x = rows[r].indent;
        foreach (i; 0 .. k)
            x += visualCluster(r, i).cells;
        return x;
    }

    /// The stop on row `r` nearest `column` cells from its left; past a
    /// cluster's middle counts as after it.
    size_t stopAtColumn(size_t r, size_t column) const scope
    {
        const count = rows[r].last - rows[r].first;
        size_t x = rows[r].indent;
        if (column <= x)
            return 0;
        foreach (k; 0 .. count)
        {
            const cells = visualCluster(r, k).cells;
            if (x + cells > column)
                return cells && 2 * (column - x) >= cells ? k + 1 : k;
            x += cells;
        }
        return count;
    }

    /// The stop where row `r` begins in reading order: its left edge in a
    /// left-to-right paragraph, its right edge otherwise.
    size_t readingStart(size_t r) const scope => rtl ? rows[r].last - rows[r].first : 0;
    /// The stop where row `r` ends in reading order.
    size_t readingEnd(size_t r) const scope => rtl ? 0 : rows[r].last - rows[r].first;

    private void build(scope const(char)[] bytes, in LayoutOptions options)
    {
        Analysis analysis;
        const isLong = bytes.length >= reflowMinimum;
        bool needsBidi = options.direction == BidiDirection.rtl;
        if (isLong && !needsBidi)
        {
            // A long line is edited in place (`edit`): room for what typing
            // adds, so a keystroke does not copy every cluster to grow by one.
            clusters.reserve(withRoom(scalarsIn(bytes)));
            needsBidi = analysePieces(bytes, start, options, pieceBytes, clusters, analysis);
            if (needsBidi)
                clusters.clear(releaseStorage: false);
        }
        // Bidi text needs every token at once.
        if (!isLong || needsBidi)
            needsBidi = analyse(bytes, start, options, clusters, analysis);
        if (isLong)
            order.reserve(withRoom(clusters.length));
        bidi = needsBidi;
        // Rows, and resolving levels, take as much storage again: done with this.
        analysis.breaks.clear();
        analysis.entries.clear();
        if (!needsBidi)
        {
            analysis.tokens.clear();
            analysis.firstToken.clear();
        }
        wrapRows!((size_t first) => false)(this, 0, options.wrapCells);
        if (!needsBidi)
        {
            // Left to right, a row's visual order is its logical one.
            auto all = clusters[];
            foreach (ref row; rows[])
            {
                uint cells;
                foreach (k, ref cluster; all[row.first .. row.last])
                {
                    cluster.mirrored = 0;
                    cluster.visual = cast(uint) k;
                    cells += cluster.cells;
                }
                row.cells = cells;
            }
            return;
        }
        ref tokens = analysis.tokens;
        ref firstToken = analysis.firstToken;

        // Levels (UAX #9). A paragraph separator (B) inside the line — a lone
        // CR, NEL, U+2029 — ends a bidi paragraph, so each piece is resolved
        // on its own; the first sets the line's reading direction.
        BidiWorkspace bidi;
        UniqueBuffer!(BidiCell, 1) bidiCells;
        UniqueBuffer!(size_t, 1) bidiSequence, bidiOrder;
        bidiCells.length = tokens.length;
        bidiSequence.length = tokens.length;
        bidiOrder.length = tokens.length;
        BidiLineWorkspace lineScratch;
        UniqueBuffer!(ubyte, 64) lineLevels;
        UniqueBuffer!(size_t, 64) lineForward, lineBackward;
        lineLevels.length = tokens.length;
        lineForward.length = tokens.length;
        lineBackward.length = tokens.length;
        if (options.direction == BidiDirection.rtl) baseLevel = 1;
        foreach (ref cluster; clusters[]) cluster.level = bidiRemovedLevel;

        size_t s0;
        bool first = true;
        while (s0 < tokens.length)
        {
            size_t s1 = s0;
            while (s1 < tokens.length && bidiClass(tokens[s1].scalar) != BidiClass.B) ++s1;
            if (s1 < tokens.length) ++s1; // the separator ends its paragraph
            bidi.cells = bidiCells[s0 .. s1];
            bidi.sequence = bidiSequence[s0 .. s1];
            bidi.visualToLogical = bidiOrder[s0 .. s1];
            const result = resolveBidiParagraph(tokens[s0 .. s1], options.direction, bidi);
            if (result.outcome.succeeded)
            {
                if (first) baseLevel = result.paragraph.baseLevel;
                foreach (r; 0 .. rows.length)
                {
                    const t0 = firstToken[rows[r].first], t1 = firstToken[rows[r].last];
                    const from = t0 > s0 ? t0 : s0, to = t1 < s1 ? t1 : s1;
                    if (from >= to) continue;
                    lineScratch.levels = lineLevels[0 .. to - from];
                    lineScratch.logicalToVisual = lineForward[0 .. to - from];
                    lineScratch.visualToLogical = lineBackward[0 .. to - from];
                    const line = resolveBidiLine(result.paragraph, from - s0, to - s0, lineScratch);
                    if (!line.outcome.succeeded) continue;
                    foreach (c; rows[r].first .. rows[r].last)
                    {
                        if (firstToken[c] < from || firstToken[c] >= to) continue;
                        foreach (t; firstToken[c] .. firstToken[c + 1])
                            if (t < to && line.line.levels[t - from] != bidiRemovedLevel)
                            {
                                clusters[c].level = line.line.levels[t - from];
                                break;
                            }
                    }
                }
            }
            first = false;
            s0 = s1;
        }
        // X9-removed clusters (BN, explicit embeddings) take the level of
        // the cluster before them on their row, else after, so they never
        // split a run (UAX #9 §5.2).
        foreach (r; 0 .. rows.length)
        {
            ubyte carry = bidiRemovedLevel;
            foreach (c; rows[r].first .. rows[r].last)
                if (clusters[c].level == bidiRemovedLevel) clusters[c].level = carry;
                else carry = clusters[c].level;
            carry = baseLevel;
            foreach_reverse (c; rows[r].first .. rows[r].last)
                if (clusters[c].level == bidiRemovedLevel) clusters[c].level = carry;
                else carry = clusters[c].level;
        }

        // Row summaries and visual order (L2) at cluster granularity.
        foreach (r; 0 .. rows.length)
        {
            ref row = rows[r];
            foreach (c; row.first .. row.last)
            {
                if (!clusters[c].rtl) clusters[c].mirrored = 0;
                row.mixed |= clusters[c].rtl;
                row.cells += clusters[c].cells;
            }
            reorderRow(row);
        }
    }

    /*
    The clusters of `bytes`, at source offset `at`, appended to `clusters`,
    each with whether a row may end after it; the tokens they hold
    in `analysis.tokens`, cluster `c`'s first at `firstToken[c]` and their
    count last. Whether any token needs the bidi algorithm, or `options` asks
    for a right-to-left paragraph. `shortcuts` off takes the general steps
    for every scalar: the tests' oracle.
    */
    private static bool analyse(bool shortcuts = true, Clusters)(scope const(char)[] bytes, size_t at,
        in LayoutOptions options, ref Clusters clusters, ref Analysis analysis)
    {
        ref tokens = analysis.tokens;
        ref firstToken = analysis.firstToken;
        tokens.clear(releaseStorage: false);
        firstToken.clear(releaseStorage: false);
        const n = bytes.length, before = clusters.length;
        bool needsBidi = options.direction == BidiDirection.rtl;
        for (size_t i = 0; i < n;)
        {
            if (shortcuts && bytes[i] < 0x80)
            {
                tokens.put(UtfToken(kind: UtfTokenKind.scalar, scalar: bytes[i], start: at + i, end: at + i + 1));
                ++i;
                continue;
            }
            const decoded = decodeToken(bytes[i .. $], UtfMode.replacement, true, at + i);
            const consumed = decoded.result.consumed ? decoded.result.consumed : 1;
            UtfToken token = decoded.token;
            token.start = at + i;
            token.end = at + i + consumed;
            tokens.put(token);
            if (!needsBidi && token.scalar >= 0x0590)
                needsBidi = strongOrExplicit(bidiClass(token.scalar));
            i += consumed;
        }

        // Clusters, with the first token of each so levels and breaks map back.
        size_t t;
        for (size_t from = 0; from < n;)
        {
            // Printable ASCII before ASCII is a cluster of one cell: nothing
            // below U+0300 but CR LF joins what precedes it (UAX #29).
            if (shortcuts && bytes[from] >= 0x20 && bytes[from] < 0x7F
                && (from + 1 == n || bytes[from + 1] < 0x80))
            {
                const ascii = asciiClusters[bytes[from]];
                firstToken.put(t++);
                clusters.put(LayoutCluster(start: at + from, end: at + from + 1, cells: 1,
                    mirrored: ascii.mirrored, space: ascii.space));
                ++from;
                continue;
            }
            const next = nextGraphemeBoundary(bytes, from);
            ClusterWidthState width;
            firstToken.put(t);
            size_t scalars;
            dchar first;
            while (t < tokens.length && tokens[t].start < at + next)
            {
                if (scalars == 0) first = tokens[t].scalar;
                width.push(tokens[t].scalar, false);
                ++scalars;
                ++t;
            }
            LayoutCluster cluster;
            cluster.start = at + from;
            cluster.end = at + next;
            cluster.cells = width.width < 0 ? 0 : width.width;
            const cls = bidiClass(first);
            cluster.space = cls == BidiClass.WS || cls == BidiClass.S;
            cluster.mirrored = scalars == 1 && bidiMirror(first) != first ? bidiMirror(first) : 0;
            clusters.put(cluster);
            from = next;
        }
        firstToken.put(tokens.length);

        // Where a row may end (UAX #14), wherever it wraps.
        if (options.wrapCells && clusters.length > before)
        {
            const count = tokens.length;
            if (analysis.entries.length < count)
                analysis.entries.length = count;
            if (analysis.breaks.length < count + 1)
                analysis.breaks.length = count + 1;
            auto breaks = analysis.breaks[0 .. count + 1];
            if (lineOpportunities(tokens[], breaks, analysis.entries[0 .. count]).succeeded)
            {
                auto all = clusters[][before .. $];
                auto firsts = firstToken[];
                foreach (c; 0 .. all.length - 1)
                    all[c].breakAfter = breaks[firsts[c + 1]].kind != UnicodeBoundaryKind.prohibited;
            }
        }
        return needsBidi;
    }

    /*
    `analyse`, a piece of at least `least` bytes at a time, so a long line's
    working storage is a piece's and not the line's. Pieces meet where
    neither side's analysis depends on the other's (`joinOf`), so the clusters
    are `analyse`'s. Stops and returns true at a piece that needs the bidi
    algorithm; `analysis` holds the last piece's tokens only.
    */
    private static bool analysePieces(Clusters)(scope const(char)[] bytes, size_t at, in LayoutOptions options,
        size_t least, ref Clusters clusters, ref Analysis analysis)
    {
        for (size_t from = 0; from < bytes.length;)
        {
            Join join;
            const to = pieceEnd(bytes, from, least, join);
            if (analyse(bytes[from .. to], at + from, options, clusters, analysis))
                return true;
            if (options.wrapCells && join == Join.allowed)
                clusters[clusters.length - 1].breakAfter = true;
            from = to;
        }
        return false;
    }

    /**
    Makes `layout`, of a line of `before`, the layout of line `line` of `text`
    when that line is the same one moved: edits elsewhere left its bytes as
    they were, and the two texts share them (`EDR9`). Only offsets change,
    so this costs no layout. `false`, and `layout` as it was, when it is not.
    */
    static bool move(ref ParagraphLayout layout, in Text before, in Text text, size_t line)
    {
        const from = layout.start, to = layout.end;
        const start = text.lineStart(line);
        if (text.lineEnd(line) - start != to - from)
            return false;
        const delta = cast(long) start - cast(long) from;
        if (before.slice(from, to) != text.slice(start, start + (to - from)))
            return false;
        layout.line = line;
        if (delta == 0)
            return true;
        layout.start = start;
        layout.end = moved(to, delta);
        foreach (ref c; layout.clusters[])
        {
            c.start = moved(c.start, delta);
            c.end = moved(c.end, delta);
        }
        foreach (ref r; layout.rows[])
        {
            r.start = moved(r.start, delta);
            r.end = moved(r.end, delta);
        }
        return true;
    }

    /**
    Lays `layout`, line `layout.line` of `before` at `options`, out again for
    `text`, which differs from `before` only inside that line (`EDR9`). The
    clusters and rows the edit cannot reach stay, moved by the change in
    length, and the rest is laid out again from context taken before the
    edit, which must reproduce the old layout there. The result equals
    `of(text, layout.line, options)`; buffers `layout` shares with a copy
    are copied first.

    The line is laid out whole where the edit's reach has no bound to find:
    a short line, a paragraph holding or reading right to left, an edit
    across the line's break, or context that does not reproduce the layout.
    */
    static void edit(ref ParagraphLayout layout, in Text before, in Text text, in LayoutOptions options)
    {
        bool reused;
        edit(layout, before, text, options, reused);
    }

    // ditto; `reused` says whether the layout was, or the line laid out whole.
    private static void edit(ref ParagraphLayout layout, in Text before, in Text text,
        in LayoutOptions options, out bool reused)
    {
        // Read through `const` until the splice, so reading copies nothing.
        ref const ParagraphLayout old = layout;
        const line = old.line;
        void whole()
        {
            layout = of(text, line, options);
        }
        if (old.bidi || old.baseLevel || options.direction == BidiDirection.rtl
            || old.end - old.start < reflowMinimum || old.clusters.length == 0
            || line >= before.lineCount || line >= text.lineCount
            || before.lineStart(line) != old.start || before.lineEnd(line) != old.end)
            return whole();
        const long delta = cast(long) text.length - cast(long) before.length;
        const newEnd = text.lineEnd(line);
        if (text.lineStart(line) != old.start || newEnd != moved(old.end, delta))
            return whole();
        const front = before.commonPrefix(text);
        const shorter = before.length < text.length ? before.length : text.length;
        size_t back = before.commonSuffix(text);
        if (back > shorter - front)
            back = shorter - front;
        const oldEditEnd = before.length - back, newEditEnd = text.length - back;
        if (front < old.start || oldEditEnd > old.end)
            return whole();

        // Context: from well before the edit, and before any run that carries
        // line-break or grapheme context (spaces, marks, digits, regional
        // indicators) into it.
        const n = old.clusters.length;
        const ci = firstIndex!(c => old.clusters[c].end > front)(n);
        // The clusters before the edit whose breaks it may change: a break
        // looks ahead at most `reachTokens` tokens, past any marks and
        // joiners, which do not count (UAX #14 LB9).
        size_t editStart = ci;
        for (size_t seen; editStart > 0 && seen < reachTokens;)
        {
            --editStart;
            if (ci - editStart > contextLimit)
                return whole();
            if (significant(firstScalar(text, old.clusters[editStart])))
                ++seen;
        }
        // The window's first cluster is analysed as the paragraph's first:
        // a quote there would look back to the start instead of to what
        // stands before it, and carry that across its spaces (LB15a, LB19a);
        // marks and controls there would hide what they continue (LB9).
        size_t c0 = editStart > warmClusters ? editStart - warmClusters : 0;
        while (c0 > 0 && (carriesContext(text, old.clusters[c0 - 1])
            || startsFromBefore(firstScalar(text, old.clusters[c0]))))
        {
            if (ci - c0 >= contextLimit)
                return whole();
            --c0;
        }
        const skip = c0 ? warmSkip : 0;
        const cj = firstIndex!(c => old.clusters[c].end > oldEditEnd)(n);

        UniqueBuffer!(LayoutCluster, 64) fresh;
        Analysis analysis;
        size_t a, b = size_t.max, bj;
        for (size_t reach = 4 * (settleClusters + lookClusters); b == size_t.max; reach *= 4)
        {
            const e = reach < n - cj ? cj + reach : n;
            const atEnd = e == n;
            const windowStart = old.clusters[c0].start;
            const windowEnd = atEnd ? newEnd : moved(old.clusters[e].start, delta);
            UniqueBuffer!(char, 256) bytes;
            bytes.length = windowEnd - windowStart;
            text.copyTo(windowStart, windowEnd, bytes[]);
            fresh.clear();
            if (analyse(bytes[], windowStart, options, fresh, analysis))
                return whole(); // right-to-left text arrived
            ref tokens = analysis.tokens;
            ref firstToken = analysis.firstToken;
            const m = fresh.length;
            foreach (ref c; fresh[])
                c.mirrored = 0;

            // The window agrees with the layout up to what the edit
            // reaches, past its warm-up.
            a = skip;
            while (a < m && a < ci - c0 && sameCluster(fresh[a], old.clusters[c0 + a], 0))
                ++a;
            if (c0 + a < editStart)
                return whole();

            // And again past it: there the layout holds the rest, moved.
            if (atEnd)
            {
                b = m;
                bj = n;
            }
            else
                foreach (k; a .. m)
                {
                    if (k + settleClusters + lookClusters > m)
                        break;
                    // Past the edit, where both texts hold the same bytes,
                    // and after no cluster, in either, whose run carries
                    // what precedes it further than the clusters compared.
                    // A cluster that counts starts it, and enough more
                    // follow it that what came before reaches no break
                    // past the compared clusters, nor its last break past
                    // them.
                    if (fresh[k].start < newEditEnd || k == 0
                        || !significant(tokens[firstToken[k]].scalar)
                        || carriesContext(tokens[firstToken[k] - 1].scalar))
                        continue;
                    size_t counted;
                    foreach (s; 0 .. settleClusters)
                        counted += significant(tokens[firstToken[k + s]].scalar);
                    if (counted < reachTokens)
                        continue;
                    const target = moved(fresh[k].start, -delta);
                    const j = firstIndex!(c => old.clusters[c].start >= target)(n);
                    // The line's start carries context too (UAX #14 sot).
                    if (j == 0 || j + settleClusters > n || old.clusters[j].start != target
                        || carriesContext(before, old.clusters[j - 1]))
                        continue;
                    bool agree = true;
                    foreach (s; 0 .. settleClusters)
                        if (!sameCluster(fresh[k + s], old.clusters[j + s], delta))
                        {
                            agree = false;
                            break;
                        }
                    if (agree)
                    {
                        b = k;
                        bj = j;
                        break;
                    }
                }
            // Not settled within the window: widen it.
        }

        // A row's end is decided by the cluster that overflows it, at most
        // the first of the row after next (when what followed its break did
        // not fit either). Rows wrap again from three before the first
        // changed cluster's, which may be that cluster, until one starts
        // where an old row starts in the moved tail: from there they are the
        // old ones.
        const firstChanged = c0 + a;
        const holding = firstIndex!(r => old.rows[r].first > firstChanged)(old.rows.length);
        const r0 = holding > 3 ? holding - 4 : 0;
        const restart = old.rows[r0].first;
        UniqueBuffer!(LayoutRow, 16) oldRows;
        oldRows.put(old.rows[r0 .. $]);

        // The window's clusters in place of the old ones, the tail moved.
        const added = b - a, removed = bj - firstChanged;
        const total = n - removed + added, tailFrom = firstChanged + added;
        if (total > layout.clusters.capacity)
            layout.clusters.reserve(withRoom(total));
        if (total > layout.order.capacity)
            layout.order.reserve(withRoom(total));
        if (added > removed)
        {
            layout.clusters.length = total;
            auto clusters = layout.clusters[];
            foreach_reverse (i; bj .. n)
                clusters[i + added - removed] = clusters[i];
        }
        else if (added < removed)
        {
            auto clusters = layout.clusters[];
            foreach (i; bj .. n)
                clusters[i + added - removed] = clusters[i];
            layout.clusters.length = total;
        }
        {
            auto clusters = layout.clusters[];
            clusters[firstChanged .. tailFrom] = fresh[a .. b];
            // Offsets are absolute: the tail moves by the edit's change in
            // length, a pass over the rest of the line unless that is none.
            if (delta)
                foreach (ref c; clusters[tailFrom .. total])
                {
                    c.start = moved(c.start, delta);
                    c.end = moved(c.end, delta);
                }
        }
        layout.end = newEnd;
        layout.rows.length = r0;
        layout.order.length = restart;

        const long shift = cast(long) tailFrom - cast(long) bj;
        size_t oldRow;
        bool settled(size_t first)
        {
            if (first < tailFrom)
                return false;
            const j = moved(first, -shift);
            oldRow = firstIndex!(r => oldRows[r].first >= j)(oldRows.length);
            return oldRow < oldRows.length && oldRows[oldRow].first == j && oldRows[oldRow].last > j;
        }
        const at = wrapRows!settled(layout, restart, options.wrapCells);
        const wrapped = layout.rows.length;
        if (at < total)
        {
            foreach (ref const r; oldRows[oldRow .. $])
            {
                LayoutRow row = r;
                row.first = moved(r.first, shift);
                row.last = moved(r.last, shift);
                row.start = moved(r.start, delta);
                row.end = moved(r.end, delta);
                layout.rows.put(row);
            }
            layout.order.length = total;
            foreach (c, ref o; layout.order[at .. total])
                o = cast(uint)(at + c);
        }
        // Left to right, a row's visual order is its logical one.
        foreach (r; r0 .. wrapped)
        {
            ref row = layout.rows[r];
            foreach (c; row.first .. row.last)
            {
                row.cells += layout.clusters[c].cells;
                layout.clusters[c].visual = cast(uint)(c - row.first);
            }
        }
        reused = true;
    }


    private void addRow(size_t first, size_t last)
    {
        LayoutRow row;
        row.first = first;
        row.last = last;
        row.start = first < last ? clusters[first].start
            : rows.length ? rows[rows.length - 1].end : start;
        row.end = first < last ? clusters[last - 1].end : row.start;
        if (rows.length == 0) row.start = start;
        rows.put(row);
        const from = order.length;
        order.length = from + last - first;
        foreach (k, ref o; order[from .. from + last - first])
            o = cast(uint)(first + k);
    }

    /// L2: from the highest level down to the lowest odd one, reverse every
    /// run at or above it.
    private void reorderRow(in LayoutRow row)
    {
        auto map = order[row.first .. row.last];
        ubyte highest, lowestOdd = ubyte.max;
        foreach (c; row.first .. row.last)
        {
            const level = clusters[c].level;
            if (level > highest) highest = level;
            if ((level & 1) && level < lowestOdd) lowestOdd = level;
        }
        if (lowestOdd != ubyte.max)
            for (int level = highest; level >= lowestOdd; --level)
            {
                size_t i;
                while (i < map.length)
                {
                    if (clusters[map[i]].level < level) { ++i; continue; }
                    size_t j = i;
                    while (j < map.length && clusters[map[j]].level >= level) ++j;
                    for (size_t a = i, b = j - 1; a < b; ++a, --b)
                    {
                        const swap = map[a];
                        map[a] = map[b];
                        map[b] = swap;
                    }
                    i = j;
                }
            }
        foreach (k, c; map)
            clusters[c].visual = cast(uint) k;
    }
}

// `ParagraphLayout.edit`: a line shorter than this is laid out whole; a
// break looks ahead or back at most this many tokens that count (UAX #14
// LB25 and LB28a look two ahead), marks and joiners aside; the edit's
// context starts this many clusters before what it reaches, the first of
// them only warming the analysis up, and at most `contextLimit` before the
// edit; and the window settles where this many clusters agree with the old
// layout, followed by as many of lookahead.
private enum size_t reflowMinimum = 4096, reachTokens = 3, warmClusters = 64, warmSkip = 16,
    contextLimit = 4096, settleClusters = 32, lookClusters = 32;

// A long line is analysed in pieces of at least this many bytes: their
// working storage, some 110 bytes a scalar, stays in a core's cache.
private enum size_t pieceBytes = 4096;

// What `ParagraphLayout.analyse` works in, kept from one piece to the next.
private struct Analysis
{
    UniqueBuffer!(UtfToken, 64) tokens;
    UniqueBuffer!(size_t, 64) firstToken;
    UniqueBuffer!(UnicodeBoundary, 64) breaks;
    UniqueBuffer!(LineBreakWorkspaceEntry, 1) entries;
}

// What `ParagraphLayout.analyse` finds for an ASCII scalar on its own.
private struct AsciiCluster
{
    dchar mirrored = 0;
    bool space;
}

private static immutable AsciiCluster[0x80] asciiClusters = () {
    AsciiCluster[0x80] table;
    foreach (dchar c; 0 .. 0x80)
    {
        const cls = bidiClass(c);
        table[c] = AsciiCluster(bidiMirror(c) != c ? bidiMirror(c) : 0, cls == BidiClass.WS || cls == BidiClass.S);
    }
    return table;
}();

// Whether two scalars may end one piece and start the next, and if so
// whether a row may end between them.
private enum Join : ubyte { none, prohibited, allowed }

/*
Two cased letters, or two unified ideographs, side by side. The second starts
a cluster: neither joins the other (UAX #29 GB999). Between them LB28
prohibits a break and LB31 allows one, whatever surrounds them. No other
break depends on what is across them: a rule looks back past the character
before the break, or ahead past the one after it, only over spaces, marks,
quotes, hyphens, brackets, numbers, regional indicators or aksaras (UAX #14
LB8, LB9, LB14-LB17, LB19a-LB21a, LB25, LB28a, LB30a), and a letter or an
ideograph ends each such run.
*/
private Join joinOf(dchar a, dchar b) @safe pure nothrow @nogc
{
    static bool ideograph(dchar c) => c >= 0x4E00 && c <= 0x9FFF;
    static bool letter(dchar c)
    {
        import sparkles.base.text.unicode_tables : GeneralCategory, generalCategory, lineBreakClass;

        if (c < 0x80)
            return (c | 0x20) >= 'a' && (c | 0x20) <= 'z';
        const category = generalCategory(c);
        return (category == GeneralCategory.Lu || category == GeneralCategory.Ll)
            && lineBreakClass(c) == LineBreakClass.AL;
    }
    if (ideograph(a) && ideograph(b))
        return Join.allowed;
    return letter(a) && letter(b) ? Join.prohibited : Join.none;
}

// Where the piece of `bytes` from `from` ends: the first join at least
// `least` bytes on, or the end.
private size_t pieceEnd(scope const(char)[] bytes, size_t from, size_t least, out Join join)
    @safe pure nothrow @nogc
in (least)
{
    if (bytes.length - from <= least)
        return bytes.length;
    dchar before = 0;
    // From the scalar before the first place the piece may end.
    size_t i = from + least - 1;
    while (i > from && (bytes[i] & 0xC0) == 0x80)
        --i;
    while (i < bytes.length)
    {
        // A scalar starts at any byte but a continuation, however malformed
        // what precedes it is.
        if ((bytes[i] & 0xC0) == 0x80)
        {
            before = 0;
            ++i;
            continue;
        }
        const decoded = decodeToken(bytes[i .. $], UtfMode.replacement, true, i);
        join = i < from + least ? Join.none : joinOf(before, decoded.token.scalar);
        if (join != Join.none)
            return i;
        before = decoded.token.scalar;
        i += decoded.result.consumed ? decoded.result.consumed : 1;
    }
    return bytes.length;
}

// How many scalars well-formed `bytes` hold: at least their clusters.
private size_t scalarsIn(scope const(char)[] bytes) @safe pure nothrow @nogc
{
    size_t count;
    foreach (char c; bytes)
        count += (c & 0xC0) != 0x80;
    return count;
}

/*
Rows of `p` from cluster `from`, greedy over the break opportunities with
white space hanging. A row holds the same clusters however far back wrapping
began, so it may begin at any row's first cluster. Stops before a row whose
first cluster `settled` accepts and returns that cluster, else adds rows to
the end and returns the cluster count.
*/
private size_t wrapRows(alias settled)(ref ParagraphLayout p, size_t from, size_t wrapCells)
{
    // Read through `const`, and once: indexing a shared buffer checks each
    // time whether it must be copied.
    ref const ParagraphLayout read = p;
    scope const all = read.clusters[];
    size_t rowFirst = from;
    size_t width;
    size_t lastBreak = size_t.max;
    foreach (c; from .. all.length)
    {
        const cells = all[c].cells;
        if (wrapCells && c > rowFirst && !all[c].space && width + cells > wrapCells)
        {
            const stop = lastBreak != size_t.max && lastBreak > rowFirst ? lastBreak : c;
            p.addRow(rowFirst, stop);
            rowFirst = stop;
            if (settled(rowFirst))
                return rowFirst;
            width = 0;
            foreach (k; stop .. c) width += all[k].cells;
            lastBreak = size_t.max;
            // What followed the opportunity may itself not fit with this cluster.
            if (c > rowFirst && width + cells > wrapCells)
            {
                p.addRow(rowFirst, c);
                rowFirst = c;
                if (settled(rowFirst))
                    return rowFirst;
                width = 0;
            }
        }
        width += cells;
        if (all[c].breakAfter)
            lastBreak = c + 1;
    }
    p.addRow(rowFirst, all.length);
    return all.length;
}

// The first of `[0, n)` that `pred` holds for, which holds for all after it;
// `n` when none.
private size_t firstIndex(alias pred)(size_t n)
{
    size_t low, high = n;
    while (low < high)
    {
        const middle = low + (high - low) / 2;
        if (pred(middle))
            high = middle;
        else
            low = middle + 1;
    }
    return low;
}

// Capacity for `count` elements and a sixteenth more, for edits to grow into.
private size_t withRoom(size_t count) @safe pure nothrow @nogc => count + count / 16 + 64;

private size_t moved(size_t offset, long delta) @safe pure nothrow @nogc
    => cast(size_t)(cast(long) offset + delta);

// Cluster `a` is `b` moved by `delta` bytes, its row order aside.
private bool sameCluster(in LayoutCluster a, in LayoutCluster b, long delta) @safe pure nothrow @nogc
    => a.start == moved(b.start, delta) && a.end == moved(b.end, delta) && a.cells == b.cells
        && a.level == b.level && a.mirrored == b.mirrored && a.space == b.space
        && a.breakAfter == b.breakAfter;

// Whether `cluster` of `text` ends in a scalar whose run carries context
// arbitrarily far into what follows: white space, marks and joiners,
// regional indicators, the parts of a number, and what an opening quote
// looks back to across its spaces (UAX #14 LB9, LB14–LB17, LB15a, LB25,
// LB30a; UAX #29 GB11–GB13).
private bool carriesContext(in Text text, in LayoutCluster cluster) @safe pure nothrow @nogc
{
    UniqueBuffer!(char, 32) bytes;
    bytes.length = cluster.end - cluster.start;
    text.copyTo(cluster.start, cluster.end, bytes[]);
    dchar last;
    for (size_t i = 0; i < bytes.length;)
    {
        const decoded = decodeToken(bytes[i .. $], UtfMode.replacement, true, i);
        last = decoded.token.scalar;
        i += decoded.result.consumed ? decoded.result.consumed : 1;
    }
    return carriesContext(last);
}

// ditto, of the scalar ending a cluster.
private bool carriesContext(dchar last) @safe pure nothrow @nogc
{
    import sparkles.base.text.unicode_tables : LineBreakClass;

    with (LineBreakClass) switch (resolvedClass(last))
    {
    // And what an opening quote looks back to before its spaces (LB15a).
    case SP, CM, ZWJ, RI, NU, SY, IS, ZW, OP, QU, CL, CP, B2, GL, BK, CR, LF, NL:
        return true;
    default:
        return false;
    }
}

// Whether a window may not start on a cluster starting with `first`: a
// quote looks back to what stands before it, and a mark or joiner continues it.
private bool startsFromBefore(dchar first) @safe pure nothrow @nogc
    => !significant(first) || resolvedClass(first) == LineBreakClass.QU;

// Whether a cluster starting with `first` counts as a token a break looks
// past to, or may be a mark or joiner, which does not (UAX #14 LB9).
private bool significant(dchar first) @safe pure nothrow @nogc
{
    import sparkles.base.text.unicode_tables : LineBreakClass;

    const resolved = resolvedClass(first);
    return resolved != LineBreakClass.CM && resolved != LineBreakClass.ZWJ;
}

// The first scalar of `cluster` of `text`.
private dchar firstScalar(in Text text, in LayoutCluster cluster) @safe pure nothrow @nogc
{
    char[4] bytes;
    const to = cluster.end - cluster.start < bytes.length ? cluster.end : cluster.start + bytes.length;
    text.copyTo(cluster.start, to, bytes[0 .. to - cluster.start]);
    return decodeToken(bytes[0 .. to - cluster.start], UtfMode.replacement, true, 0).token.scalar;
}

// `c`'s line-break class as UAX #14 LB1 resolves it, as
// `sparkles.base.text.line_break` does: a Thai mark is a combining mark.
private LineBreakClass resolvedClass(dchar c) @safe pure nothrow @nogc
{
    import sparkles.base.text.unicode_tables : GeneralCategory, generalCategory, lineBreakClass;

    with (LineBreakClass) switch (lineBreakClass(c))
    {
    case AI, SG, XX:
        return AL;
    case CJ:
        return NS;
    case SA:
        const category = generalCategory(c);
        return category == GeneralCategory.Mn || category == GeneralCategory.Mc ? CM : AL;
    default:
        return lineBreakClass(c);
    }
}

/// Classes that make a paragraph need the full algorithm: anything else
/// resolves to level 0 in left-to-right order.
private bool strongOrExplicit(BidiClass c) @safe pure nothrow @nogc
{
    with (BidiClass) switch (c)
    {
    case R, AL, AN, RLE, RLO, RLI, LRE, LRO, LRI, FSI, PDF, PDI:
        return true;
    default:
        return false;
    }
}

/**
An edit context that answers from `ParagraphLayout` (`EAP17`): soft-wrapped
visual rows, visual Left/Right and Home/End, and caret columns with affinity.

The few most recently used paragraphs are kept, keyed by their bytes'
revision: a cached layout answers only while the text is byte-equal.

`Layouts` lays them out: on the cell grid ($(LREF CellLayouts)), or as a host
sets them in its own faces (`sparkles.ui.editor.prose`), where every column and
area is in that layout's unit.
*/
struct LayoutContextOf(Layouts)
{
    MonoTime now;
    size_t viewportLines = 24;
    /// The host answers clipboard reads (`INP25`).
    bool clipboardRead;
    /// The host writes the clipboard.
    bool clipboardWrite;
    /// How paragraphs are laid out; a change discards cached layouts.
    LayoutOptions options;
    /// Where its paragraphs' layouts come from.
    Layouts layouts;
    /// The logical line and row `caretArea` measures from: the view's top.
    size_t originLine;
    /// ditto
    size_t originRow;

    // The first slots keep short lines and the rest long ones, each replaced
    // by its own kind only: a screen of short lines lays out again in
    // microseconds and must not push out a long line's layout beside them.
    private enum shortSlots = 4, cacheSize = 2 * shortSlots;
    private Text[cacheSize] cachedText;
    private ParagraphLayout[cacheSize] cached;
    private LayoutOptions[cacheSize] cachedOptions;
    private bool[cacheSize] cachedValid;
    // When each slot was last used; the least recently used is replaced.
    private ulong[cacheSize] cachedUse;
    private ulong uses;

@safe:

    /// Forgets the layouts kept: what `layouts` answers by (its fonts) changed.
    void forget()
    {
        cachedValid[] = false;
    }

    static if (is(typeof(Layouts.init.extentOf(Text.init, size_t(0))) : size_t))
        /// How far the first `upTo` bytes of `run`, a preedit, reach, in
        /// `caretArea`'s unit.
        size_t extentOf(in Text run, size_t upTo) => layouts.extentOf(run, upTo);

    /// Logical line `line`'s layout for `text`.
    ref const(ParagraphLayout) paragraph(in Text text, size_t line) return
    {
        foreach (i; 0 .. cacheSize)
            if (cachedValid[i] && cached[i].line == line && cachedOptions[i] == options
                && cachedText[i] == text)
            {
                cachedUse[i] = ++uses;
                return cached[i];
            }
        const isLong = text.lineEnd(line) - text.lineStart(line) >= reflowMinimum;
        // The slot of the line's kind to replace: an unused one, or the least
        // recently used.
        size_t replaceable()
        {
            const from = isLong ? shortSlots : 0;
            size_t slot = from;
            foreach (i; from + 1 .. from + shortSlots)
                if (!cachedValid[i] && cachedValid[slot] || cachedValid[i] == cachedValid[slot]
                    && cachedUse[i] < cachedUse[slot])
                    slot = i;
            return slot;
        }
        // A long line an edit only moved keeps its layout (`EDR9`); a short
        // one costs less to lay out than to look for.
        static if (is(typeof(layouts.move(cached[0], cachedText[0], text, line)) : bool))
            if (isLong)
                foreach (i; shortSlots .. cacheSize)
                    // One of this text is another line's, of the same bytes.
                    if (cachedValid[i] && cachedOptions[i] == options && cachedText[i] != text
                        && layouts.move(cached[i], cachedText[i], text, line))
                    {
                        cachedText[i] = Text(text);
                        cachedUse[i] = ++uses;
                        return cached[i];
                    }
        // The line as an earlier text laid it out becomes the edited text's,
        // where `layouts` can lay it out again in place (`EDR9`).
        // The one used last is the likeliest to be one edit away.
        static if (is(typeof(layouts.edit(cached[0], cachedText[0], text, options))))
        {
            // A long one only when nothing but this line changed: else there
            // is nothing to keep of it, while its own line may stand unchanged
            // at another index and be asked for next. Nor for a short line,
            // which costs less to lay out.
            bool sameLine(size_t i)
            {
                const old = &cachedText[i];
                const start = cached[i].start, rest = old.length - cached[i].end;
                return text.lineStart(line) == start && text.length - text.lineEnd(line) == rest
                    && old.slice(0, start) == text.slice(0, start)
                    && old.slice(cached[i].end, old.length) == text.slice(text.length - rest, text.length);
            }

            size_t latest = cacheSize;
            foreach (i; 0 .. isLong ? cacheSize : shortSlots)
                if (cachedValid[i] && cached[i].line == line && cachedOptions[i] == options
                    && (latest == cacheSize || cachedUse[i] > cachedUse[latest])
                    && (i < shortSlots || sameLine(i)))
                    latest = i;
            if (latest != cacheSize)
            {
                layouts.edit(cached[latest], cachedText[latest], text, options);
                if (isLong && latest < shortSlots)
                {
                    // The edit made a short line long: it moves among those.
                    const other = replaceable();
                    swap(cached[other], cached[latest]);
                    cachedOptions[other] = options;
                    cachedValid[other] = true;
                    cachedValid[latest] = false;
                    latest = other;
                }
                cachedText[latest] = Text(text);
                cachedUse[latest] = ++uses;
                return cached[latest];
            }
        }
        const slot = replaceable();
        cachedUse[slot] = ++uses;
        cached[slot] = layouts.of(text, line, options);
        cachedText[slot] = Text(text);
        cachedOptions[slot] = options;
        cachedValid[slot] = true;
        return cached[slot];
    }

    VisualLine lineAt(in Text text, size_t position, Affinity affinity)
    {
        ref p = paragraph(text, text.lineOf(position));
        return p.rows[p.rowOf(position, affinity)].line;
    }

    bool lineAbove(in Text text, VisualLine line, out VisualLine above)
    {
        const index = text.lineOf(line.start);
        ref p = paragraph(text, index);
        const r = p.rowStarting(line.start);
        if (r > 0)
        {
            above = p.rows[r - 1].line;
            return true;
        }
        if (index == 0)
            return false;
        ref q = paragraph(text, index - 1);
        above = q.rows[q.rows.length - 1].line;
        return true;
    }

    bool lineBelow(in Text text, VisualLine line, out VisualLine below)
    {
        const index = text.lineOf(line.start);
        ref p = paragraph(text, index);
        const r = p.rowStarting(line.start);
        if (r + 1 < p.rows.length)
        {
            below = p.rows[r + 1].line;
            return true;
        }
        if (index + 1 >= text.lineCount)
            return false;
        below = paragraph(text, index + 1).rows[0].line;
        return true;
    }

    /// The column of `position` on `line`, attached to the row's own side.
    size_t columnOf(in Text text, VisualLine line, size_t position)
        => caretColumn(text, line, CaretTarget(position,
            position == line.start ? Affinity.after : Affinity.before));

    /// The column of `caret` on `line`, honouring its affinity.
    size_t caretColumn(in Text text, VisualLine line, CaretTarget caret)
    {
        ref p = paragraph(text, text.lineOf(line.start));
        const r = p.rowStarting(line.start);
        return p.stopCells(r, p.stopOf(r, caret.position, caret.affinity));
    }

    size_t positionAt(in Text text, VisualLine line, size_t column)
        => caretAt(text, line, column).position;

    /**
    The caret nearest `column` on `line`, with the affinity that draws it there.
    Where two carets share a stop (a bidi boundary), the click's side decides:
    a column on the cluster right of the stop takes that cluster's left edge.
    */
    CaretTarget caretAt(in Text text, VisualLine line, size_t column)
    {
        ref p = paragraph(text, text.lineOf(line.start));
        const r = p.rowStarting(line.start);
        const count = p.rows[r].last - p.rows[r].first;
        const k = p.stopAtColumn(r, column);
        CaretTarget target;
        if (count == 0)
            target = p.stopTarget(r, 0);
        else if (k < count && (k == 0 || column >= p.stopCells(r, k)))
            target = p.visualCluster(r, k).leftEdge;
        else
            target = p.visualCluster(r, k - 1).rightEdge;
        // A row's logical edges belong to the row itself.
        if (target.position == line.start && line.start != p.start)
            target.affinity = Affinity.after;
        else if (target.position == line.end && line.end != p.end)
            target.affinity = Affinity.before;
        return target;
    }

    /// A row's width in cells.
    size_t lineCells(in Text text, VisualLine line)
    {
        ref p = paragraph(text, text.lineOf(line.start));
        return p.rows[p.rowStarting(line.start)].cells;
    }

    /**
    Visual Left/Right (`EAD9`): collapse a nonempty selection to its visual
    edge, else cross the adjacent cluster.

    Past a row's edge the caret continues on the paragraph's next row in
    reading order. Past the paragraph, Right goes to the next logical line's
    first row at its left edge and Left to the previous line's last row at
    its right edge, so held keys always progress through mixed-direction
    paragraphs. A landing on the byte just left is skipped; a byte at a bidi
    soft wrap may still be visited at two different cells.
    */
    CaretTarget horizontalCaret(in Text text, in EditRange range, int direction, bool extend)
    {
        const head = CaretTarget(range.head, range.affinity);
        if (!extend && !range.empty)
        {
            // Each endpoint on the selection's inner side: what it draws next to.
            const anchor = CaretTarget(range.anchor, range.forward ? Affinity.after : Affinity.before);
            const inner = CaretTarget(range.head, range.forward ? Affinity.before : Affinity.after);
            const start = range.forward ? anchor : inner;
            const end = range.forward ? inner : anchor;
            const ls = text.lineOf(start.position), le = text.lineOf(end.position);
            if (ls == le)
            {
                ref p = paragraph(text, ls);
                const rs = p.rowOf(start.position, start.affinity);
                const re = p.rowOf(end.position, end.affinity);
                if (rs == re)
                {
                    const ks = p.stopOf(rs, start.position, start.affinity);
                    const ke = p.stopOf(re, end.position, end.affinity);
                    if (ks != ke)
                        return (direction < 0) == (ks < ke) ? start : end;
                }
            }
            return (direction < 0) != paragraph(text, ls).rtl ? start : end;
        }
        size_t line = text.lineOf(head.position);
        size_t r;
        size_t landing;
        bool crossed;
        {
            ref p = paragraph(text, line);
            r = p.rowOf(head.position, head.affinity);
            const k = p.stopOf(r, head.position, head.affinity);
            const count = p.rows[r].last - p.rows[r].first;
            if (direction > 0 ? k < count : k > 0)
                return direction > 0 ? p.visualCluster(r, k).rightEdge : p.visualCluster(r, k - 1).leftEdge;

            // Past the edge: the paragraph's next row in reading order...
            const forward = (direction > 0) != p.rtl;
            if (forward ? r + 1 < p.rows.length : r > 0)
            {
                r = forward ? r + 1 : r - 1;
                landing = forward ? p.readingStart(r) : p.readingEnd(r);
            }
            // ... else the next or previous logical line, in document order.
            else if (direction > 0 ? line + 1 < text.lineCount : line > 0)
            {
                line = direction > 0 ? line + 1 : line - 1;
                crossed = true;
            }
            else
                return head;
        }
        ref p = paragraph(text, line);
        if (crossed)
        {
            r = direction > 0 ? 0 : p.rows.length - 1;
            landing = direction > 0 ? 0 : p.rows[r].last - p.rows[r].first;
        }
        const target = p.stopTarget(r, landing);
        if (target.position != head.position)
            return target;
        const rowCount = p.rows[r].last - p.rows[r].first;
        if (direction > 0 ? landing < rowCount : landing > 0)
            return direction > 0 ? p.visualCluster(r, landing).rightEdge
                : p.visualCluster(r, landing - 1).leftEdge;
        return target;
    }

    /**
    Home and End (`EAD9`): the visual left and right edge of the caret's
    row. A row with no right-to-left text keeps the logical smart Home:
    from the row's start, the first non-blank, and an all-blank row's end.
    */
    CaretTarget lineBoundaryCaret(in Text text, size_t position, Affinity affinity, Boundary boundary)
    {
        ref p = paragraph(text, text.lineOf(position));
        const r = p.rowOf(position, affinity);
        const row = p.rows[r];
        if (!row.mixed && !p.rtl)
        {
            CaretTarget target;
            if (boundary == Boundary.end)
                target = CaretTarget(row.end, Affinity.before);
            else if (position != row.start)
                target = CaretTarget(row.start, Affinity.after);
            else
            {
                size_t c = row.first;
                while (c < row.last && p.clusters[c].space) ++c;
                target = c < row.last ? CaretTarget(p.clusters[c].start, Affinity.after)
                    : CaretTarget(row.end, Affinity.before);
            }
            // Staying put is not a motion (`EDT5`): keep the caret's own side.
            if (target.position == position && p.rowOf(position, affinity) == r)
                target.affinity = affinity;
            return target;
        }
        return p.stopTarget(r, boundary == Boundary.start ? 0 : row.last - row.first);
    }

    /// The caret at `position`, before any boundary; see the `CaretTarget` overload.
    Rect caretArea(in Text text, size_t position, size_t extra)
        => caretArea(text, CaretTarget(position, Affinity.before), extra);

    /**
    The caret `caret`, `extra` cells further right (a preedit's cursor), in
    cells and visual rows from `originLine`/`originRow`: where `visualRows`
    draws it. An origin past the text is read as its last line. Rows are
    exact within `viewportLines` logical lines of the origin; farther away,
    each line counts one row, as the caret is off screen either way.
    */
    Rect caretArea(in Text text, CaretTarget caret, size_t extra)
    {
        const line = text.lineOf(caret.position);
        size_t x;
        size_t r;
        {
            ref p = paragraph(text, line);
            r = p.rowOf(caret.position, caret.affinity);
            x = p.stopCells(r, p.stopOf(r, caret.position, caret.affinity)) + extra;
        }
        const last = text.lineCount - 1;
        const fromLine = originLine > last ? last : originLine;
        const fromRow = originLine > last ? 0 : originRow;
        const y = rowsBetween(text, fromLine, fromRow, line, r, viewportLines + 1);
        return Rect(cast(int) x, cast(int) y, 1, 1);
    }

    /**
    Visual rows from (`fromLine`, `fromRow`) to (`toLine`, `toRow`), negative
    when before. Lines past `exactLines` from the start count one row each.
    */
    long rowsBetween(in Text text, size_t fromLine, size_t fromRow, size_t toLine, size_t toRow,
        size_t exactLines = size_t.max)
    {
        if (toLine < fromLine || toLine == fromLine && toRow < fromRow)
            return -rowsBetween(text, toLine, toRow, fromLine, fromRow, exactLines);
        long rows = cast(long) toRow - cast(long) fromRow;
        foreach (line; fromLine .. toLine)
            rows += line - fromLine < exactLines ? rowCount(text, line) : 1;
        return rows;
    }

    /// Rows of logical line `line` (0 past the text): a cached layout's, a short
    /// line's without a layout, and otherwise the line's layout, cached in a slot.
    size_t rowCount(in Text text, size_t line)
    {
        if (line >= text.lineCount) return 0;
        foreach (i; 0 .. cacheSize)
            if (cachedValid[i] && cached[i].line == line && cachedOptions[i] == options
                && cachedText[i] == text)
                return cached[i].rows.length;
        if (!options.wrapCells) return 1;
        static if (Layouts.oneCellAByte)
        {
        // No grapheme is wider than two cells or shorter than one byte, so a
        // line of at most `wrapCells / 2` bytes is one row, without a layout.
        const start = text.lineStart(line), length = text.lineEnd(line) - start;
        if (2 * length <= options.wrapCells) return 1;
        // Printable ASCII is one cell a byte: its rows are mostly countable
        // from the bytes around their ends. A long line is laid out to be kept.
        if (length < reflowMinimum && printableAscii(text, start, start + length))
            if (const rows = asciiRows(text, start, start + length, options.wrapCells))
                return rows;
        }
        // Kept: the line counted is the one about to be drawn or measured
        // (a long line costs its layout once, not once per question).
        return paragraph(text, line).rows.length;
    }
}

/// Layouts on the cell grid.
struct CellLayouts
{
    /// Printable ASCII is a cell a byte, and nothing is wider than its bytes.
    enum oneCellAByte = true;

    /// Logical line `line` of `text`.
    ParagraphLayout of(in Text text, size_t line, in LayoutOptions options) const @safe pure nothrow @nogc
        => ParagraphLayout.of(text, line, options);

    /// `layout`, of a line of `before`, laid out again for `text`
    /// (`ParagraphLayout.edit`).
    void edit(ref ParagraphLayout layout, in Text before, in Text text, in LayoutOptions options)
        const @safe pure nothrow @nogc
        => ParagraphLayout.edit(layout, before, text, options);

    /// `layout`, of a line of `before`, as line `line` of `text` when an edit
    /// only moved it (`ParagraphLayout.move`).
    bool move(ref ParagraphLayout layout, in Text before, in Text text, size_t line)
        const @safe pure nothrow @nogc
        => ParagraphLayout.move(layout, before, text, line);
}

/// An edit context on the cell grid.
alias LayoutContext = LayoutContextOf!CellLayouts;

/// A long line counted for its rows is laid out once: the count keeps the
/// layout that drawing and caret queries then read.
@("editor.layout.rowCountKeepsTheLayout")
@safe pure nothrow @nogc unittest
{
    static struct Counting
    {
        enum oneCellAByte = true;
        size_t calls;
        ParagraphLayout of(in Text text, size_t line, in LayoutOptions options)
        {
            ++calls;
            return ParagraphLayout.of(text, line, options);
        }
    }
    LayoutContextOf!Counting context;
    context.options.wrapCells = 10;
    // Not plain ASCII, whose rows are counted without a layout.
    const text = Text("short\nalpha beta gamma délta epsilon zeta\nend");
    const count = context.rowCount(text, 1);
    assert(count > 1 && context.layouts.calls == 1, "counting this line takes its layout");
    assert(context.paragraph(text, 1).rows.length == count);
    assert(context.layouts.calls == 1, "the count's layout was thrown away and built again");
    assert(context.rowCount(text, 0) == 1 && context.layouts.calls == 1, "a short line needs no layout");
}

/// A long line's layout stays while a screen of short lines is drawn beside
/// it, frame after frame: short lines replace only each other.
@("editor.layout.context.shortLinesKeepTheLongOne")
@safe pure nothrow unittest
{
    import std.array : replicate;

    static struct Counting
    {
        enum oneCellAByte = true;
        size_t longLines;
        ParagraphLayout of(in Text text, size_t line, in LayoutOptions options)
        {
            longLines += text.lineEnd(line) - text.lineStart(line) >= reflowMinimum;
            return ParagraphLayout.of(text, line, options);
        }
    }
    LayoutContextOf!Counting context;
    context.options.wrapCells = 40;
    const text = Text("a\nb\nc\nd\n" ~ "word ".replicate(reflowMinimum / 5 + 1) ~ "\ne\nf\ng\nh\ni");
    foreach (frame; 0 .. 3)
        foreach (line; 0 .. text.lineCount)
            cast(void) context.paragraph(text, line);
    assert(context.layouts.longLines == 1, "the long line was laid out again");
}

/// An edit that makes a line long moves its layout among the long ones, and
/// one that makes it short leaves those alone.
@("editor.layout.context.editedAcrossTheLength")
@safe pure nothrow unittest
{
    import std.array : replicate;

    static struct Counting
    {
        enum oneCellAByte = true;
        CellLayouts cells;
        size_t[3] calls;
        ParagraphLayout of(in Text text, size_t line, in LayoutOptions options)
        {
            if (line < calls.length)
                ++calls[line];
            return ParagraphLayout.of(text, line, options);
        }
        void edit(ref ParagraphLayout layout, in Text before, in Text text, in LayoutOptions options)
        {
            cells.edit(layout, before, text, options);
        }
    }
    LayoutContextOf!Counting context;
    context.options.wrapCells = 40;
    const filler = "b".replicate(reflowMinimum);
    auto text = Text("a".replicate(reflowMinimum - 1) ~ "\nc\nd\ne\nf\ng\n" ~ (filler ~ "\n").replicate(4));
    cast(void) context.paragraph(text, 0);
    text = text.replace(0, 0, "x");
    cast(void) context.paragraph(text, 0);
    foreach (line; 1 .. 6)
        cast(void) context.paragraph(text, line);
    assert(context.paragraph(text, 0).end == reflowMinimum);
    assert(context.layouts.calls[0] == 1, "short lines pushed out a line that had become long");
    // Short again: laid out among the short ones, where long lines do not reach.
    text = text.replace(0, 1, "");
    cast(void) context.paragraph(text, 0);
    foreach (line; 6 .. 10)
        cast(void) context.paragraph(text, line);
    assert(context.paragraph(text, 0).end == reflowMinimum - 1);
    assert(context.layouts.calls[0] == 2, "long lines pushed out a line that had become short");
}

/// A line put before a long one, short or long, takes its index and not its
/// layout, which moves with it.
@("editor.layout.context.displacedLineKeepsItsLayout")
@safe pure nothrow unittest
{
    import std.array : replicate;

    static struct Counting
    {
        enum oneCellAByte = true;
        CellLayouts cells;
        size_t laidOut, edited, moved;
        ParagraphLayout of(in Text text, size_t line, in LayoutOptions options)
        {
            ++laidOut;
            return ParagraphLayout.of(text, line, options);
        }
        void edit(ref ParagraphLayout layout, in Text before, in Text text, in LayoutOptions options)
        {
            ++edited;
            cells.edit(layout, before, text, options);
        }
        bool move(ref ParagraphLayout layout, in Text before, in Text text, size_t line)
        {
            const done = cells.move(layout, before, text, line);
            moved += done;
            return done;
        }
    }
    const long_ = Text("x".replicate(2 * reflowMinimum));
    foreach (added; ["漢".replicate(100) ~ "\n", "y".replicate(reflowMinimum) ~ "\n", "a\nb\n"])
    {
        LayoutContextOf!Counting context;
        context.options.wrapCells = 80;
        cast(void) context.paragraph(long_, 0);
        const text = long_.replace(0, 0, added);
        foreach (line; 0 .. text.lineCount)
            cast(void) context.paragraph(text, line);
        with (context.layouts)
            assert(laidOut == text.lineCount && moved == 1 && edited == 0);
    }
    // Also between two edits at once, its index a short line's or a long one's.
    foreach (added; ["\n", "y".replicate(reflowMinimum) ~ "\n"])
    {
        LayoutContextOf!Counting context;
        context.options.wrapCells = 80;
        const before = long_.append(Text("\nb"));
        cast(void) context.paragraph(before, 0);
        const text = Text(added).append(before).append(Text("\n"));
        context.layouts = Counting.init;
        foreach (line; 0 .. text.lineCount)
            cast(void) context.paragraph(text, line);
        with (context.layouts)
            assert(moved == 1 && edited == 0, "the line between the edits was laid out again");
    }
    // Two lines of the same bytes keep a layout each, and edits are their own.
    {
        LayoutContextOf!Counting context;
        context.options.wrapCells = 80;
        auto text = long_.append(Text("\r\n")).append(long_);
        foreach (round; 0 .. 4)
            foreach (line; 0 .. 2)
                assert(context.paragraph(text, line).line == line);
        assert(context.layouts.laidOut == 2 && context.layouts.moved == 0);
        text = text.replace(0, 1, "y");
        foreach (line; 0 .. 2)
            cast(void) context.paragraph(text, line);
        with (context.layouts)
            assert(laidOut == 2 && edited == 1 && moved == 1);
    }
    // Typed at its start, the line is the same one, edited.
    LayoutContextOf!Counting context;
    context.options.wrapCells = 80;
    cast(void) context.paragraph(long_, 0);
    cast(void) context.paragraph(long_.replace(0, 0, "y"), 0);
    assert(context.layouts.laidOut == 1 && context.layouts.edited == 1);
}

/// Edits around a long line move its layout: they add and remove lines and
/// bytes before and after it, and the layout stays the one laid out whole,
/// left to right or not. An edit that reaches the line does not.
@("editor.layout.movedIsTheWholeLayout")
@safe pure nothrow unittest
{
    import std.array : replicate;

    static bool same(in ParagraphLayout a, in ParagraphLayout b)
        => a.start == b.start && a.end == b.end && a.line == b.line && a.baseLevel == b.baseLevel
            && a.bidi == b.bidi && a.clusters[] == b.clusters[] && a.rows[] == b.rows[]
            && a.order[] == b.order[];

    const options = LayoutOptions(wrapCells: 40);
    foreach (content; ["alpha, beta 漢字 ".replicate(260), "שלום alpha ".replicate(260)])
    {
        const text = Text("one\ntwo\n" ~ content ~ "\nlast\n");
        const start = 8, end = 8 + content.length;
        static struct Case { size_t from, to; string inserted; size_t line; bool moves; }
        const Case[] cases = [Case(1, 1, "x", 2, true), Case(1, 1, "\n\n", 4, true), Case(0, 4, "", 1, true),
            Case(3, 4, " ", 1, true), Case(start, start, "\n", 3, true), Case(end + 1, end + 3, "longer", 2, true),
            Case(end, end, "\nmore", 2, true), Case(start, start, "x", 2, false), Case(end, end, "x", 2, false),
            Case(start + 9, start + 9, "\n", 2, false), Case(start - 1, start, "", 1, false),
            Case(start + 9, start + 10, "y", 2, false)];
        foreach (ref c; cases)
        {
            const after = text.replace(c.from, c.to, c.inserted);
            auto layout = ParagraphLayout.of(text, 2, options);
            assert(ParagraphLayout.move(layout, text, after, c.line) == c.moves);
            const expected = ParagraphLayout.of(c.moves ? after : text, c.moves ? c.line : 2, options);
            assert(same(layout, expected));
        }
    }
}

/// An edited line's layout is the one laid out whole, while what the edit
/// cannot reach is reused: through marks, joined emoji, flags, numbers,
/// runs of spaces, wide text, tabs and bad bytes, wrapped or not.
@("editor.layout.editedIsTheWholeLayout")
@safe pure nothrow unittest
{
    // The last two make a paragraph bidi or split it: laid out whole.
    static immutable string[] pieces = ["alpha ", "beta", "  ", "                                        ",
        "1,234.56", "$100 ", "e\u0301", "\u0301", "👩\u200D👩\u200D👧", "\u200D", "🇩🇪", "🇫🇷🇩", "漢字かな",
        "(", ") ", "\"quoted\" ", "\u00AB ", "\u00BB", "\u00A0\u00AB", "-", "\u00A0", "\xff", "\t", "\r",
        "\u2028", "\u0E01\u0E31", "\u0E31", "\x01\x01\x01", "\u00BB", "x", "",
        "a.b,c ", "\u05D0", "\n"];
    enum plain = pieces.length - 2;
    uint seed = 12_345;
    uint next(size_t bound)
    {
        seed = seed * 1_103_515_245 + 12_345;
        return cast(uint)((seed >> 8) % bound);
    }
    static bool same(in ParagraphLayout a, in ParagraphLayout b)
        => a.start == b.start && a.end == b.end && a.line == b.line && a.baseLevel == b.baseLevel
            && a.bidi == b.bidi && a.clusters[] == b.clusters[] && a.rows[] == b.rows[]
            && a.order[] == b.order[];

    foreach (wrap; [0, 1, 7, 40, 116])
    {
        string base = "head\n";
        while (base.length < 6000)
            base ~= pieces[next(plain)];
        base ~= "\ntail";
        const options = LayoutOptions(wrapCells: wrap);
        auto text = Text(base);
        auto layout = ParagraphLayout.of(text, 1, options);
        size_t reused, edits;
        foreach (step; 0 .. 200)
        {
            const lineStart = text.lineStart(1), lineEnd = text.lineEnd(1);
            // The line's first byte often: what an edit there settles after is
            // the line's start.
            const from = lineStart + (next(8) ? next(lineEnd - lineStart + 1) : 0);
            const cut = next(4) ? next(12) : 0;
            const to = from + cut <= lineEnd ? from + cut : lineEnd;
            const special = next(30) == 0;
            const piece = special ? pieces[plain + next(2)] : pieces[next(plain)];
            auto after = text.replace(from, to, piece);
            bool wasReused;
            auto incremental = layout; // shares its buffers until edited
            ParagraphLayout.edit(incremental, text, after, options, wasReused);
            assert(same(layout, ParagraphLayout.of(text, 1, options)), "the copy edited changed the original");
            assert(same(incremental, ParagraphLayout.of(after, 1, options)), "differs from the whole layout");
            if (special)
                continue; // a paragraph that is laid out whole from here on
            reused += wasReused;
            ++edits;
            text = after;
            layout = incremental;
        }
        assert(reused * 10 >= edits * 9, "the old layout was rarely reused");
    }
}

/// A line analysed in pieces has the clusters and breaks of one analysed
/// whole, and the shortcuts for ASCII those of the general steps: over random
/// text of every class a break or a cluster looks across, cut at every join.
@("editor.layout.piecesAreTheWholeAnalysis")
@safe pure nothrow unittest
{
    static immutable string[] pieces = ["ab", "x", "Zz", "яд", "Ωm", "漢字", "漢", "か", "ー", " ", "   ", "(", ")",
        "[", "\"", "'", "\u00AB", "\u00BB", "\u201C", "1", "2,3", ".", ":", "-", "\u2010", "/", "!", "%", "$",
        "\t", "\r", "\r\n", "\x01", "\x7F", "\u0301", "\u200D", "\u200B", "\u2060", "\u00A0", "\u00AD", "\u2014",
        "\u0E01\u0E31", "\u0915\u094D\u0937", "\u1B05\u1B44", "\u25CC", "👩\u200D👧", "👍🏽", "🏽", "🇩🇪", "🇫", "각", "\u1100",
        "\u0600", "\xff", "\xE6\xBC", "\xF0", "\u2028"];
    uint seed = 2_027;
    uint next(size_t bound)
    {
        seed = seed * 1_103_515_245 + 12_345;
        return cast(uint)((seed >> 8) % bound);
    }
    // The least piece ends at its least byte when that is a join.
    Join join;
    assert(pieceEnd("ab1", 0, 1, join) == 1 && join == Join.prohibited);
    assert(pieceEnd("漢字1", 0, 3, join) == 3 && join == Join.allowed);
    assert(pieceEnd("漢字1ab", 0, 4, join) == 8 && join == Join.prohibited);
    size_t cut;
    foreach (round; 0 .. 20_000)
    {
        string bytes;
        foreach (_; 0 .. 1 + next(16))
            bytes ~= pieces[next(3) ? next(pieces.length) : next(7)];
        const options = LayoutOptions(wrapCells: round % 8 ? 10 : 0);
        Analysis general, quick, cuts;
        UniqueBuffer!(LayoutCluster, 8) expected, whole, joined;
        const bidi = ParagraphLayout.analyse!false(bytes, 5, options, expected, general);
        assert(ParagraphLayout.analyse(bytes, 5, options, whole, quick) == bidi);
        assert(whole[] == expected[] && quick.tokens[] == general.tokens[]
            && quick.firstToken[] == general.firstToken[], bytes);
        // At every join, then at some.
        foreach (least; [1, 2 + next(4)])
        {
            joined.clear();
            assert(ParagraphLayout.analysePieces(bytes, 5, options, least, joined, cuts) == bidi);
            assert(bidi || joined[] == expected[], bytes);
        }
        if (bidi)
            continue;
        cut += cuts.tokens.length < general.tokens.length;
    }
    assert(cut > 10_000, "the lines were rarely cut");
}

/// Edits whose effect on breaks reaches past runs a window must look across,
/// each found once to differ from the whole layout:
/// - an opening quote looks back one character across its spaces (UAX #14
///   LB15a): after a no-break space no row ends past them, after a letter
///   one may, 40 spaces on;
/// - a Thai mark is a combining mark (LB1), so it carries the bracket before
///   it across 40 spaces (LB9, LB14);
/// - a closing quote looks ahead past 100 ignored controls (LB9, LB15b): the
///   edit after them changes the break before the quote.
@("editor.layout.editedContextReaches")
@safe pure nothrow unittest
{
    import std.array : replicate;

    static struct Case { string before, removed, inserted, after; size_t wrap; }
    static immutable Case[] cases = [
        Case("alpha beta ".replicate(450), "\u00A0", "a",
            "\u00AB" ~ " ".replicate(40) ~ "x" ~ " gamma delta".replicate(330), 40),
        Case("a".replicate(4500), "(", "a", "\u0E31" ~ " ".replicate(40) ~ "x" ~ "beta ".replicate(150), 45),
        Case("a".replicate(4500) ~ " \u00BB" ~ "\x01".replicate(100), " ", "a", "xyz" ~ "beta ".replicate(150), 8),
        Case("a".replicate(4500) ~ "\u00AB" ~ " ".replicate(100), "x", "y", "b".replicate(200), 150),
        // Ordinary text alternating with what carries context is still
        // edited, not laid out whole.
        Case("a ".replicate(3500), "a", "b", "a ".replicate(1500), 80),
        Case("a,".replicate(3500), "a", "b", "a,".replicate(1500), 80),
        // A quote looks back past the controls before it (LB9) to the
        // East Asian character before them (LB19a).
        Case("a".replicate(4500) ~ "\u6F22" ~ "\x01".replicate(64) ~ "\u00BB\u6F22a", "x", "y", "b".replicate(400), 8),
    ];
    foreach (c; cases)
        foreach (wrap; [c.wrap, 7, 116])
        {
            const options = LayoutOptions(wrapCells: wrap);
            const text = Text("head\n" ~ c.before ~ c.removed ~ c.after ~ "\ntail");
            const at = 5 + c.before.length;
            auto layout = ParagraphLayout.of(text, 1, options);
            const after = text.replace(at, at + c.removed.length, c.inserted);
            bool reused;
            ParagraphLayout.edit(layout, text, after, options, reused);
            const whole = ParagraphLayout.of(after, 1, options);
            assert(reused && layout.clusters[] == whole.clusters[] && layout.rows[] == whole.rows[]);
        }
}

/// A line laid out for an earlier text is where an edit's layout starts,
/// where the layouts can start from one.
@("editor.layout.context.startsFromTheEarlierLayout")
@safe pure nothrow @nogc unittest
{
    static struct Editing
    {
        enum oneCellAByte = true;
        size_t whole, edits;
        ParagraphLayout of(in Text text, size_t line, in LayoutOptions options)
        {
            ++whole;
            return ParagraphLayout.of(text, line, options);
        }
        void edit(ref ParagraphLayout layout, in Text before, in Text text, in LayoutOptions options)
        {
            ++edits;
            ParagraphLayout.edit(layout, before, text, options);
        }
    }
    LayoutContextOf!Editing context;
    context.options.wrapCells = 10;
    const text = Text("short\nalpha beta gamma delta epsilon zeta\nend");
    const end = context.paragraph(text, 1).end;
    const typed = text.replace(12, 12, "x");
    assert(context.paragraph(typed, 1).end == end + 1);
    assert(context.layouts.whole == 1 && context.layouts.edits == 1);
    assert(context.paragraph(typed, 0).end == 5);
    assert(context.layouts.whole == 2 && context.layouts.edits == 1, "another line: from that line's layout only");

    // The four lines used last are kept: one edited or read again stays when
    // a fifth is laid out, in place of the one used least recently.
    LayoutContextOf!Editing lru;
    lru.options.wrapCells = 10;
    const many = Text("a b c\nd e f\ng h i\nj k l\nm n o\np q r");
    foreach (line; 0 .. 4)
        lru.paragraph(many, line);
    const edited = many.replace(1, 1, "x");
    lru.paragraph(edited, 0);
    assert(lru.layouts.whole == 4 && lru.layouts.edits == 1);
    lru.paragraph(edited, 4);
    lru.paragraph(edited, 0);
    assert(lru.layouts.whole == 5, "the line edited last was replaced");
}

static assert(isEditContext!LayoutContext);

/// Whether `[from, to)` of `text` is printable ASCII, a cell per byte.
private bool printableAscii(in Text text, size_t from, size_t to) @safe pure nothrow @nogc
{
    while (from < to)
    {
        const chunk = text.chunkAt(from);
        const end = chunk.start + chunk.bytes.length < to ? chunk.start + chunk.bytes.length : to;
        foreach (c; chunk.bytes[from - chunk.start .. end - chunk.start])
            if (c < 0x20 || c > 0x7e) return false;
        from = end;
    }
    return true;
}

/*
The rows of printable ASCII `[from, to)` of `text`, a whole line, at
`wrapCells`, as `wrapRows` would wrap it; 0 when the bytes around a row's end
do not settle where it ends. Only those bytes are looked at: a row ends at the
last break that is not past the first cluster that does not fit.
*/
private size_t asciiRows(in Text text, size_t from, size_t to, size_t wrapCells) @safe pure nothrow @nogc
in (wrapCells)
{
    UniqueBuffer!(char, 512) buffer;
    buffer.length = to - from;
    text.copyTo(from, to, buffer[]);
    return asciiRows(buffer[], wrapCells);
}

/// ditto
private size_t asciiRows(scope const(char)[] line, size_t wrapCells) @safe pure nothrow @nogc
{
    size_t rows = 1;
    for (size_t first;;)
    {
        if (line.length - first <= wrapCells)
            return rows;
        // White space hangs: the first other cluster past the width.
        size_t over = first + wrapCells;
        while (over < line.length && line[over] == ' ')
            ++over;
        if (over == line.length)
            return rows;
        size_t stop = over;
        Break found = Break.prohibited;
        while (stop > first && (found = asciiBreak(line, stop)) == Break.prohibited)
            --stop;
        if (found == Break.unknown)
            return 0;
        if (stop == first)
            stop = over; // nowhere to break: the row ends where it is full
        else if (over - stop >= wrapCells)
            return 0; // what follows the break does not fit either
        first = stop;
        ++rows;
    }
}

private enum Break : ubyte { prohibited, allowed, unknown }

/*
Whether a row may end before byte `at` of printable ASCII, where the
characters around it decide that alone (UAX #14). The rest is `unknown`.
*/
private Break asciiBreak(scope const(char)[] line, size_t at) @safe pure nothrow @nogc
in (at > 0 && at < line.length)
{
    static bool word(char c) => c >= '0' && c <= '9' || (c | 0x20) >= 'a' && (c | 0x20) <= 'z';
    static bool opens(char c) => c == '(' || c == '[' || c == '{';
    static bool closes(char c) => c == ')' || c == ']' || c == '}' || c == '!' || c == '?' || c == '/';
    static bool infix(char c) => c == ',' || c == '.' || c == ':' || c == ';';
    static bool quote(char c) => c == '"' || c == '\'';

    const a = line[at - 1], b = line[at];
    if (b == ' ' || closes(b))
        return Break.prohibited; // LB7, LB13
    if (a == ' ')
    {
        if (!word(b) && !opens(b) && !quote(b))
            return Break.unknown;
        size_t before = at - 1;
        while (before && line[before - 1] == ' ')
            --before;
        return before && opens(line[before - 1]) ? Break.prohibited : Break.allowed; // LB14, LB18
    }
    if (opens(a) || infix(b) || quote(a) || quote(b))
        return Break.prohibited; // LB14, LB15d, LB19
    return word(a) && word(b) ? Break.prohibited : Break.unknown; // LB23, LB25, LB28
}

/// The rows counted from the bytes are the layout's, over random ASCII lines;
/// ordinary prose is nearly always counted so.
@("editor.layout.asciiRows")
@safe pure nothrow unittest
{
    static immutable string[] pieces = ["word ", "a", "Two words, ", "(aside) ", "\"said\" ", "it's ", "  ",
        "            ", "1,234.5 ", "e.g. ", "x-y ", "-", "/usr/lib ", "{ [", "] }", "!", "?", ".5 ", ", ", ":", "$9 ", "50% ",
        "https://a.b/c?d=e&f ", "|", "=", "--flag ", "<b>", "\\", "averyveryverylongword", "%", "~", "+1 "];
    uint seed = 90_210;
    uint next(size_t bound)
    {
        seed = seed * 1_103_515_245 + 12_345;
        return cast(uint)((seed >> 8) % bound);
    }
    size_t counted, proseLines, proseCounted;
    foreach (round; 0 .. 20_000)
    {
        const prose = round % 4 == 0;
        string line;
        foreach (_; 0 .. 1 + next(prose ? 60 : 24))
            line ~= pieces[next(prose ? 6 : pieces.length)];
        const wrap = 1 + next(prose ? 116 : 30);
        const rows = asciiRows(line, wrap);
        counted += rows != 0;
        proseLines += prose;
        proseCounted += prose && rows;
        assert(!rows || rows == ParagraphLayout.ofBytes(line, LayoutOptions(wrapCells: wrap)).rows.length, line);
    }
    assert(counted > 7_000, "few lines were counted");
    assert(proseCounted * 10 >= proseLines * 8, "prose was laid out to be counted");
}

private bool before(size_t lineA, size_t rowA, size_t lineB, size_t rowB) @safe pure nothrow @nogc
    => lineA < lineB || lineA == lineB && rowA < rowB;

/**
The top (`line`, `row`) that keeps the primary caret's row in a view of
`visible` rows (`EDR2`), moving as little as possible. It lays out at most
the `visible` rows above the caret, wherever the top was.
*/
void scrollToCaret(ref LayoutContext context, in Text text, CaretTarget caret, size_t visible,
    ref size_t line, ref size_t row) @safe pure nothrow @nogc
{
    if (visible == 0) return;
    const caretLine = text.lineOf(caret.position);
    size_t caretRow;
    {
        ref p = context.paragraph(text, caretLine);
        caretRow = p.rowOf(caret.position, caret.affinity);
    }
    if (line >= text.lineCount) { line = text.lineCount - 1; row = 0; }
    if (row >= context.rowCount(text, line)) row = 0;
    if (before(caretLine, caretRow, line, row))
    {
        line = caretLine;
        row = caretRow;
        return;
    }
    // The highest top that still shows the caret: `visible - 1` rows above it.
    size_t topLine = caretLine, topRow = caretRow, budget = visible - 1;
    while (budget)
    {
        if (topRow >= budget) { topRow -= budget; break; }
        if (topLine == 0) { topRow = 0; break; }
        budget -= topRow + 1;
        --topLine;
        topRow = context.rowCount(text, topLine) - 1;
    }
    if (before(line, row, topLine, topRow))
    {
        line = topLine;
        row = topRow;
    }
}

/**
The visual rows before each logical line of a text, at a layout context's
wrap width (`EDR6`): the scroll position and length of a long document in
rows are lookups, not a walk over its lines. A new wrap width recounts every
line; a new text recounts only the lines between the bytes it shares with
the counted one at its front and at its back, and shifts the rest.
*/
struct RowIndex
{
    private UniqueBuffer!long prefix;
    private Text counted;
    private size_t countedWrap = size_t.max;
    // Lines whose rows were counted, for the tests of what a refresh recounts.
    debug private size_t linesCounted;

@safe pure nothrow @nogc:

    /// Recount what changed since the last call: `text`, or `context`'s wrap width.
    void refresh(ref LayoutContext context, in Text text)
    {
        if (countedWrap == context.options.wrapCells && prefix.length)
        {
            if (counted == text || recountChanged(context, text))
                return;
        }
        const count = text.lineCount;
        prefix.length = count + 1;
        prefix[count] = countLines(context, text, 0, count, 0);
        counted = Text(text);
        countedWrap = context.options.wrapCells;
    }

    /*
    Count the rows of lines `[line, last)` from `total`, the rows before them,
    and return those before `last`. One pass over the text's chunks answers as
    `rowCount` does for a line short enough to be one row, without finding
    each in the tree and reading it again; only the others are asked for.
    */
    private long countLines(ref LayoutContext context, in Text text, size_t line, size_t last, long total)
    {
        import sparkles.base.text.grapheme : printableAsciiPrefix;

        const wrap = context.options.wrapCells;
        auto before = prefix[];
        size_t start = text.lineStart(line);
        debug linesCounted += last - line;
        // The line's first byte that is not printable ASCII, and whether the
        // last byte read was a CR, which the line break after it takes.
        size_t exception = size_t.max;
        bool cr;
        void finish(size_t end)
        {
            before[line] = total;
            const length = end - start;
            total += !wrap || 2 * length <= wrap || length <= wrap && exception >= end ? 1
                : cast(long) context.rowCount(text, line);
            ++line;
        }
        foreach (chunk; text.chunks(start))
            for (size_t i = start > chunk.start ? start - chunk.start : 0; i < chunk.bytes.length; ++i)
            {
                const plain = printableAsciiPrefix(chunk.bytes[i .. $]);
                i += plain;
                cr = cr && !plain;
                if (i == chunk.bytes.length)
                    break;
                const at = chunk.start + i;
                const c = chunk.bytes[i];
                if (c == '\n')
                {
                    finish(cr ? at - 1 : at);
                    if (line == last)
                        return total;
                    start = at + 1;
                    exception = size_t.max;
                }
                else if (exception == size_t.max)
                    exception = at;
                cr = c == '\r';
            }
        finish(text.length);
        assert(line == last);
        return total;
    }

    /*
    Recount only the lines `text` changed from `counted`, at the same wrap
    width. A line's rows depend on its bytes alone, so the lines wholly inside
    the shared front keep their counts, and the lines wholly inside the shared
    back keep theirs, shifted by the change in rows and lines.
    */
    private bool recountChanged(ref LayoutContext context, in Text text)
    {
        const oldCount = counted.lineCount, newCount = text.lineCount;
        if (prefix.length != oldCount + 1)
            return false;
        const oldLength = counted.length, newLength = text.length;
        const front = counted.commonPrefix(text);
        const shorter = oldLength < newLength ? oldLength : newLength;
        size_t back = counted.commonSuffix(text);
        if (back > shorter - front)
            back = shorter - front;
        // The line holding the first changed byte; a line's end (its LF, or
        // a CR an inserted LF joins) belongs to it, so none before it changed.
        const first = counted.lineOf(front);
        const oldLast = counted.lineOf(oldLength - back);
        const newLast = text.lineOf(newLength - back);
        // The entries past the changed lines, the total last, move to their new lines.
        const tail = oldCount - oldLast;
        const oldAfter = prefix[][oldLast + 1];
        if (newLast > oldLast)
        {
            prefix.length = newCount + 1;
            auto p = prefix[];
            foreach_reverse (k; 0 .. tail)
                p[newLast + 1 + k] = p[oldLast + 1 + k];
        }
        else if (newLast < oldLast)
        {
            auto p = prefix[];
            foreach (k; 0 .. tail)
                p[newLast + 1 + k] = p[oldLast + 1 + k];
            prefix.length = newCount + 1;
        }
        auto p = prefix[];
        const total = countLines(context, text, first, newLast + 1, p[first]);
        const delta = total - oldAfter;
        if (delta)
            foreach (ref entry; p[newLast + 1 .. $])
                entry += delta;
        counted = Text(text);
        return true;
    }

    /// Visual rows before logical line `line`; the total past the last line.
    long rowsBefore(size_t line) const
        => !prefix.length ? 0 : line + 1 < prefix.length ? prefix[line] : prefix[prefix.length - 1];

    /// The index of visual row `row` of logical line `line`, from the top of the text.
    long rowOf(size_t line, size_t row) const => rowsBefore(line) + cast(long) row;

    /// The text's visual rows.
    long total() const => rowsBefore(size_t.max - 1);
}

/// A wrapped line counts its rows; the index follows the text and the width.
@("editor.layout.rowIndex")
@safe pure nothrow @nogc unittest
{
    LayoutContext context;
    context.options.wrapCells = 10;
    auto text = Text("short\nalpha beta gamma delta\nend");
    RowIndex index;
    index.refresh(context, text);
    const wrapped = cast(long) context.rowCount(text, 1);
    assert(wrapped > 1);
    assert(index.rowsBefore(0) == 0 && index.rowsBefore(1) == 1 && index.rowsBefore(2) == 1 + wrapped);
    assert(index.rowOf(2, 0) == 1 + wrapped && index.total == 2 + wrapped);
    assert(index.rowsBefore(99) == index.total);
    context.options.wrapCells = 0;
    index.refresh(context, text);
    assert(index.total == 3, "unwrapped: a row a line");
    text = Text("one");
    index.refresh(context, text);
    assert(index.total == 1);
}

/// The count's one pass agrees with asking for each line: short, wrapped and
/// empty lines, CR, LF and CR LF, controls and wide text, across chunks.
@("editor.layout.rowIndex.wholeCount")
@safe pure nothrow @nogc unittest
{
    static immutable string[12] pieces = ["alpha beta ", "x", "\n", "\r", "\r\n", "\r\r\n", "漢字",
        "\t", "0123456789", "e\u0301", "\xff", "\n\n"];
    static immutable size_t[6] wraps = [0, 1, 7, 10, 24, 40];
    ulong seed = 0x2545F4914F6CDD1D;
    size_t next(size_t bound)
    {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        return cast(size_t)(seed % bound);
    }

    foreach (round; 0 .. 60)
    {
        LayoutContext context;
        context.options.wrapCells = wraps[round % wraps.length];
        UniqueBuffer!(char, 256) bytes;
        foreach (_; 0 .. next(400))
            bytes ~= pieces[next(pieces.length)];
        const text = Text(bytes[]);
        RowIndex index;
        index.refresh(context, text);
        long rows;
        foreach (line; 0 .. text.lineCount)
        {
            assert(index.rowsBefore(line) == rows);
            rows += context.rowCount(text, line);
        }
        assert(index.total == rows);
    }
}

/// After any edit the index recounts only what changed and agrees with a
/// full count: lines added and removed, wrapped lines, CR LF split and joined.
@("editor.layout.rowIndex.incremental")
@safe pure nothrow @nogc unittest
{
    static immutable string[8] pieces = ["alpha beta gamma delta ", "x", "\n", "\r", "\r\n",
        "a long line that wraps past the width more than once ", "", "\n\n"];
    ulong seed = 0x9E3779B97F4A7C15;
    size_t next(size_t bound)
    {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        return bound ? cast(size_t)(seed % bound) : 0;
    }

    LayoutContext context;
    context.options.wrapCells = 12;
    auto text = Text("start\n");
    foreach (_; 0 .. 60)
        text = text.append(Text(pieces[next(pieces.length)]));
    RowIndex index;
    index.refresh(context, text);
    foreach (step; 0 .. 400)
    {
        const from = next(text.length + 1);
        const span = text.length - from < 30 ? text.length - from : 30;
        const to = from + next(span + 1);
        const inserted = pieces[next(pieces.length)];
        text = text.replace(from, to, Text(inserted));
        debug const before = index.linesCounted;
        index.refresh(context, text);
        // Only the lines the edit reaches are recounted: from the line before
        // the edit (a CR an inserted LF joins) to the line its end is on.
        debug
        {
            const reach = text.lineOf(from + inserted.length) - text.lineOf(from ? from - 1 : 0) + 1;
            assert(index.linesCounted - before <= reach, "a refresh recounted lines the edit left alone");
        }
        RowIndex fresh;
        fresh.refresh(context, text);
        assert(index.total == fresh.total, "the total drifted from a full count");
        foreach (line; 0 .. text.lineCount + 1)
            assert(index.rowsBefore(line) == fresh.rowsBefore(line), "a line's rows drifted");
    }
}

/// Move the top (`line`, `row`) by `delta` visual rows (a wheel), within the text.
void scrollRows(ref LayoutContext context, in Text text, long delta, ref size_t line, ref size_t row)
    @safe pure nothrow @nogc
{
    if (line >= text.lineCount) { line = text.lineCount - 1; row = 0; }
    for (; delta > 0; --delta)
    {
        if (row + 1 < context.rowCount(text, line)) ++row;
        else if (line + 1 < text.lineCount) { ++line; row = 0; }
        else break;
    }
    for (; delta < 0; ++delta)
    {
        if (row > 0) --row;
        else if (line > 0) { --line; row = context.rowCount(text, line) - 1; }
        else break;
    }
}

version (unittest)
{
    import sparkles.base.text.seek : isGraphemeBoundary;

    /// A layout of `s` at `wrap` cells.
    private ParagraphLayout layoutOf(string s, size_t wrap = 0,
        BidiDirection direction = BidiDirection.automatic) @safe pure nothrow @nogc
        => ParagraphLayout.ofBytes(s, LayoutOptions(wrap, direction));

    /// Row `r`'s clusters left to right, as their start offsets.
    private size_t[16] visualStarts(in ParagraphLayout p, size_t r, out size_t n) @safe pure nothrow @nogc
    {
        size_t[16] result;
        n = p.rows[r].last - p.rows[r].first;
        foreach (k; 0 .. n)
            result[k] = p.visualCluster(r, k).start;
        return result;
    }
}

/// Worked example: in `ab אב` (Alef 3–5, Bet 5–7), Bet is drawn left of Alef.
@("editor.layout.mixedRowOrder")
@safe pure nothrow @nogc unittest
{
    const p = layoutOf("ab אב");
    assert(p.rows.length == 1 && !p.rtl && p.rows[0].mixed);
    size_t n;
    const starts = visualStarts(p, 0, n);
    assert(n == 5 && starts[0 .. 5] == [0, 1, 2, 5, 3]);
    // Byte 5 sits between the two letters, at stop 4, whichever side it attaches to.
    assert(p.stopOf(0, 5, Affinity.before) == 4 && p.stopOf(0, 5, Affinity.after) == 4);
    // Byte 3 is ambiguous: after the space (stop 3) or before Alef (stop 5).
    assert(p.stopOf(0, 3, Affinity.before) == 3 && p.stopOf(0, 3, Affinity.after) == 5);
    // EOF follows Bet logically and so draws at Bet's left edge, stop 3.
    assert(p.stopOf(0, 7, Affinity.before) == 3);
}

/// Worked example: an RTL paragraph places its first letter at the right.
@("editor.layout.rtlParagraph")
@safe pure nothrow @nogc unittest
{
    const p = layoutOf("אב");
    assert(p.rtl);
    size_t n;
    const starts = visualStarts(p, 0, n);
    assert(n == 2 && starts[0 .. 2] == [2, 0]);
    assert(p.stopTarget(0, 0) == CaretTarget(4, Affinity.before));
    assert(p.stopTarget(0, 2) == CaretTarget(0, Affinity.after));
}

/// L4: a paired bracket in a right-to-left run draws mirrored.
@("editor.layout.mirroredBrackets")
@safe pure nothrow @nogc unittest
{
    const p = layoutOf("א(ב)");
    assert(p.rtl);
    assert(p.clusters[1].mirrored == ')' && p.clusters[3].mirrored == '(');
    const ltr = layoutOf("a(b)");
    assert(ltr.clusters[1].mirrored == 0);
}

/// Numbers inside an RTL run keep left-to-right order (W/N/I rules, L2).
@("editor.layout.digitsInRtl")
@safe pure nothrow @nogc unittest
{
    // Alef, space, 1, 2: the digits read left to right, left of Alef.
    const p = layoutOf("א 12");
    size_t n;
    const starts = visualStarts(p, 0, n);
    assert(n == 4 && starts[0 .. 4] == [3, 4, 2, 0]);
}

/// Greedy soft wrap at UAX #14 opportunities; trailing spaces hang.
@("editor.layout.softWrap")
@safe pure nothrow @nogc unittest
{
    const p = layoutOf("aaa bbb ccc", 7);
    assert(p.rows.length == 2);
    assert(p.rows[0].start == 0 && p.rows[0].end == 8);
    assert(p.rows[1].start == 8 && p.rows[1].end == 11);
    // A word longer than a row breaks at a grapheme.
    const long_ = layoutOf("abcdefgh", 3);
    assert(long_.rows.length == 3 && long_.rows[2].start == 6);
    // At the wrap, `before` is the first row's end and `after` the second's start.
    assert(p.rowOf(8, Affinity.before) == 0 && p.rowOf(8, Affinity.after) == 1);
}

/// Wide clusters wrap by cells, not bytes; whole graphemes stay together.
@("editor.layout.wideAndCombining")
@safe pure nothrow @nogc unittest
{
    const p = layoutOf("世界世界", 5);
    assert(p.rows.length == 2 && p.rows[0].cells == 4 && p.rows[1].cells == 4);
    const marks = layoutOf("ééé", 2);
    assert(marks.rows.length == 2 && marks.rows[0].end == 6);
    foreach (r; 0 .. marks.rows.length)
        assert(isGraphemeBoundary("ééé", marks.rows[r].start));
}

/// Worked motion: the step's queries through the layout context.
@("editor.layout.context.visualMotion")
@safe pure nothrow @nogc unittest
{
    const text = Text("ab אב");
    LayoutContext c;
    // Rightwards from byte 2: space, Bet, Alef; the row's right edge stops.
    auto at = c.horizontalCaret(text, EditRange.caret(2), 1, false);
    assert(at == CaretTarget(3, Affinity.before));
    at = c.horizontalCaret(text, EditRange(3, 3, Affinity.before), 1, false);
    assert(at == CaretTarget(5, Affinity.after));
    at = c.horizontalCaret(text, EditRange(5, 5, Affinity.after), 1, false);
    assert(at == CaretTarget(3, Affinity.after));
    at = c.horizontalCaret(text, EditRange(3, 3, Affinity.after), 1, false);
    assert(at == CaretTarget(3, Affinity.after), "no row past the right edge");
    // And back.
    at = c.horizontalCaret(text, EditRange(3, 3, Affinity.after), -1, false);
    assert(at == CaretTarget(5, Affinity.before));
    at = c.horizontalCaret(text, EditRange(5, 5, Affinity.before), -1, false);
    assert(at == CaretTarget(7, Affinity.before));
    at = c.horizontalCaret(text, EditRange(7, 7, Affinity.before), -1, false);
    assert(at == CaretTarget(2, Affinity.after));
}

/// Collapse goes to the selection's visual edge on its row.
@("editor.layout.context.collapse")
@safe pure nothrow @nogc unittest
{
    const text = Text("ab אב");
    LayoutContext c;
    // Alef selected forwards, [3, 5): visually Alef's left edge is byte 5.
    const range = EditRange(3, 5, Affinity.before);
    assert(c.horizontalCaret(text, range, -1, false).position == 5);
    assert(c.horizontalCaret(text, range, 1, false).position == 3);
}

/// Soft-wrapped rows: Right crosses the wrap without resting twice on one byte.
@("editor.layout.context.wrapCrossing")
@safe pure nothrow @nogc unittest
{
    const text = Text("aaa bbb\nc");
    LayoutContext c;
    c.options.wrapCells = 4;
    // Rows: "aaa " [0,4), "bbb" [4,7); then line 1 "c".
    const end = CaretTarget(4, Affinity.before);
    assert(c.horizontalCaret(text, EditRange(4, 4, Affinity.before), 1, false)
        == CaretTarget(5, Affinity.before));
    assert(c.lineAt(text, 4, Affinity.before) == VisualLine(0, 4));
    assert(c.lineAt(text, 4, Affinity.after) == VisualLine(4, 7));
    // Across the logical break, Right lands on the next line's start.
    assert(c.horizontalCaret(text, EditRange(7, 7), 1, false) == CaretTarget(8, Affinity.after));
    // End and Home on the second row.
    assert(c.lineBoundaryCaret(text, 5, Affinity.before, Boundary.end) == CaretTarget(7, Affinity.before));
    assert(c.lineBoundaryCaret(text, 6, Affinity.before, Boundary.start) == CaretTarget(4, Affinity.after));
    cast(void) end;
    // Rows below and above cross paragraphs.
    VisualLine below;
    assert(c.lineBelow(text, VisualLine(4, 7), below) && below == VisualLine(8, 9));
    VisualLine above;
    assert(c.lineAbove(text, VisualLine(8, 9), above) && above == VisualLine(4, 7));
    // A goal column on the next row keeps the row's own side of the wrap.
    assert(c.caretAt(text, VisualLine(4, 7), 0) == CaretTarget(4, Affinity.after));
    assert(c.caretAt(text, VisualLine(0, 4), 9) == CaretTarget(4, Affinity.before));
}

/// Home/End on an RTL row are its visual left and right edges.
@("editor.layout.context.rtlHomeEnd")
@safe pure nothrow @nogc unittest
{
    const text = Text("אב");
    LayoutContext c;
    assert(c.lineBoundaryCaret(text, 2, Affinity.before, Boundary.start) == CaretTarget(4, Affinity.before));
    assert(c.lineBoundaryCaret(text, 2, Affinity.before, Boundary.end) == CaretTarget(0, Affinity.after));
    // An LTR row keeps smart Home.
    const indented = Text("  x");
    assert(c.lineBoundaryCaret(indented, 0, Affinity.before, Boundary.start).position == 2);
    assert(c.lineBoundaryCaret(indented, 3, Affinity.before, Boundary.start).position == 0);
}

/// Scrolling counts visual rows and moves the top as little as possible.
@("editor.layout.scrollToCaret")
@safe pure nothrow @nogc unittest
{
    const text = Text("aaaa bbbb cccc\nd");
    LayoutContext c;
    c.options.wrapCells = 5;
    size_t line, row;
    scrollToCaret(c, text, CaretTarget(15, Affinity.before), 2, line, row);
    assert(line == 0 && row == 2);
    scrollToCaret(c, text, CaretTarget(0, Affinity.before), 2, line, row);
    assert(line == 0 && row == 0);
    c.originLine = 0;
    assert(c.caretArea(text, 15, 0) == Rect(0, 3, 1, 1));
}

// ------------------------------------------------- review regressions (agy, 2026-11-14)

/// An origin past the text (lines deleted while scrolled) is read as its last line.
@("editor.layout.review.caretAreaOriginPastText")
@safe pure nothrow @nogc unittest
{
    const text = Text("a");
    LayoutContext c;
    c.options.wrapCells = 10;
    c.originLine = 3;
    c.originRow = 2;
    assert(c.caretArea(text, 0, 0) == Rect(0, 0, 1, 1));
}

/// X9-removed clusters (ZWSP, word joiner) do not split a right-to-left run.
@("editor.layout.review.removedClustersKeepRun")
@safe pure nothrow @nogc unittest
{
    size_t n;
    auto p = layoutOf("ab א​ב");
    auto starts = visualStarts(p, 0, n);
    assert(n == 6 && starts[0 .. 6] == [0, 1, 2, 8, 5, 3]);
    p = layoutOf("ab א⁠ב");
    starts = visualStarts(p, 0, n);
    assert(n == 6 && starts[0 .. 6] == [0, 1, 2, 8, 5, 3]);
}

/// A paragraph separator inside the line (a lone CR) ends a bidi paragraph
/// rather than disabling bidi for the line.
@("editor.layout.review.separatorInsideLine")
@safe pure nothrow @nogc unittest
{
    const p = layoutOf("אב\rגד");
    assert(p.rtl);
    size_t n;
    const starts = visualStarts(p, 0, n);
    assert(n == 5 && starts[0 .. 5] == [7, 5, 4, 2, 0]);
}

/// A click on the cluster right of an ambiguous stop takes its left edge:
/// the logical end of `ab אב` is reachable.
@("editor.layout.review.clickSideAtBidiStop")
@safe pure nothrow @nogc unittest
{
    const text = Text("ab אב");
    LayoutContext c;
    const row = VisualLine(0, 7);
    assert(c.caretAt(text, row, 3) == CaretTarget(7, Affinity.before), "on Bet");
    assert(c.caretAt(text, row, 2) == CaretTarget(2, Affinity.after), "on the space");
    assert(c.caretAt(text, row, 9) == CaretTarget(3, Affinity.after), "past the row");
}

/// Collapse uses each endpoint's inner side, whichever way the selection runs.
@("editor.layout.review.collapseBackwardSelection")
@safe pure nothrow @nogc unittest
{
    const text = Text("ab אב");
    LayoutContext c;
    // [3, 7) selected backwards: visually stops 3 (byte 7) to 5 (byte 3).
    const backward = EditRange(7, 3, Affinity.before);
    assert(c.horizontalCaret(text, backward, 1, false) == CaretTarget(3, Affinity.after));
    assert(c.horizontalCaret(text, backward, -1, false) == CaretTarget(7, Affinity.before));
    // Across lines the same bytes collapse alike in either direction.
    const lines = Text("abc\nאב");
    assert(c.horizontalCaret(lines, EditRange(1, 6), -1, false).position
        == c.horizontalCaret(lines, EditRange(6, 1), -1, false).position);
}

/// Held Right progresses from an LTR line into an RTL one without bouncing.
@("editor.layout.review.noParagraphBounce")
@safe pure nothrow @nogc unittest
{
    const text = Text("abc\nאב");
    LayoutContext c;
    auto at = CaretTarget(3, Affinity.before);
    size_t[4] seen;
    foreach (i; 0 .. 4)
    {
        at = c.horizontalCaret(text, EditRange(at.position, at.position, at.affinity), 1, false);
        seen[i] = at.position;
    }
    // Bet's left edge (EOF), Alef's left edge, then the row's right edge, then stay.
    assert(seen == [8, 6, 4, 4]);
    // And Left from the RTL line's left edge returns to the line above.
    assert(c.horizontalCaret(text, EditRange(8, 8, Affinity.before), -1, false).position == 3);
}

/// A row after a break is checked again: no multi-cluster row exceeds the width.
@("editor.layout.review.wrapRecheck")
@safe pure nothrow @nogc unittest
{
    foreach (s; [" ((世", "​aaaaa"])
    {
        const p = layoutOf(s, s[0] == ' ' ? 3 : 4);
        foreach (r; 0 .. p.rows.length)
            assert(p.rows[r].cells <= (s[0] == ' ' ? 3 : 4) || p.rows[r].last - p.rows[r].first == 1);
    }
}

/// The IME area follows the caret's affinity across a soft wrap and a bidi boundary.
@("editor.layout.review.caretAreaAffinity")
@safe pure nothrow @nogc unittest
{
    LayoutContext c;
    c.options.wrapCells = 4;
    assert(c.caretArea(Text("aaa bbb"), CaretTarget(4, Affinity.after), 0) == Rect(0, 1, 1, 1));
    LayoutContext d;
    assert(d.caretArea(Text("ab אב"), CaretTarget(3, Affinity.after), 0) == Rect(5, 0, 1, 1));
}

/// Smart Home stays on an all-blank row and keeps the caret's side when it does not move.
@("editor.layout.review.homeEdges")
@safe pure nothrow @nogc unittest
{
    LayoutContext c;
    c.options.wrapCells = 4;
    const blank = Text("     abc");
    assert(c.lineBoundaryCaret(blank, 0, Affinity.after, Boundary.start) == CaretTarget(5, Affinity.before));
    LayoutContext d;
    assert(d.lineBoundaryCaret(Text("abc"), 0, Affinity.before, Boundary.start)
        == CaretTarget(0, Affinity.before));
}

/// Scrolling far lays out only the rows above the caret; the wheel moves by rows.
@("editor.layout.review.scrollByRows")
@safe pure nothrow @nogc unittest
{
    const text = Text("aaaa bbbb cccc\nd");
    LayoutContext c;
    c.options.wrapCells = 5;
    size_t line, row;
    scrollRows(c, text, 2, line, row);
    assert(line == 0 && row == 2);
    scrollRows(c, text, 5, line, row);
    assert(line == 1 && row == 0);
    scrollRows(c, text, -2, line, row);
    assert(line == 0 && row == 1);
}

/// A short line counts as one row without a layout, and agrees with one: wide
/// and combining clusters included, at the bound and either side of it.
@("editor.layout.rowCountShortLines")
@safe pure nothrow unittest
{
    foreach (content; ["ab", "日本", "éé", "a\tb", "👍🏽x", "abcd ef", "int x = 1; // y", "a\x01b c"])
        foreach (wrap; [1, 2, 3, 4, 6, 8, 12, 16])
        {
            const text = Text(content);
            LayoutContext c;
            c.options.wrapCells = wrap;
            assert(c.rowCount(text, 0) == ParagraphLayout.of(text, 0, c.options).rows.length, content);
        }
}
