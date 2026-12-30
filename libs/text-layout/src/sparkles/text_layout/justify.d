/**
Optimal line breaking: a prepared paragraph broken by Knuth and Plass's
total-fit algorithm, the one TeX uses, instead of line by line.

`OptimalBreaker.breakLines` lowers a $(REF Prepared, sparkles,text_layout,prepare)
paragraph to boxes, glue and penalties and hands it to base's exact
Knuth–Plass solver (`sparkles.base.text.wrap_solver`, `WrapSolver.knuthPlass`):
$(UL
    $(LI a text segment or an inline object is a box;)
    $(LI a collapsible space is glue that stretches by `spaceStretch` and
    shrinks by `spaceShrink` of its width (TeX's ½ and ⅓ by default);)
    $(LI a soft hyphen is a discretionary break: a flagged penalty of
    `hyphenPenalty` whose pre-break material is a hyphen in its item's font;)
    $(LI any other break opportunity is a penalty of 0; a forced break ends a
    paragraph-like run whose last line is set ragged.)
)
Each line's demerits are `(linePenalty + badness)² + penalty²` (`− penalty²`
for a negative penalty, which rewards the break), plus
`adjacentDemerits` between lines whose fitness classes are not adjacent,
`doubleHyphenDemerits` for two hyphenated lines in a row and
`finalHyphenDemerits` for a hyphen on the next-to-last line; badness is
`100·|r|³` of the line's adjustment ratio `r`, capped at 10 000. The search
minimizes the paragraph's total. A first pass admits lines up to
`tolerance` badness, as TeX's `\tolerance` does; if no paragraph fits, looser
passes follow (a ratio of twice the first, at least 2.5, then 10), and an
emergency pass admits any ratio. A unit wider than its line on its own (a
word or object) is set overfull rather than broken between clusters; a line
with no space to stretch is set underfull only where a unit cannot share its
line (in the emergency pass, wherever it helps). Bounding the passes bounds
the search: the solver keeps a state per line count, which multiplies when
every short line is admissible. As in greedy layout, a line shows something
or ends at a forced break: a break before anything visible (a soft hyphen,
whose line would show a hyphen alone, a zero-width space, or a space) ends
no line.

The lines come back as $(REF LineRange, sparkles,text_layout,layout)s that
$(REF lineRuns, sparkles,text_layout,paint) justifies with
`PaintOptions(justify: width)`, stretching or shrinking inner spaces, with
each line's ratio, badness, fitness and demerits beside it.

The solver measures each candidate line through a provider that reads
prefix sums of the paragraph's widths, so trying a line costs O(1) and a
line that cannot fit is skipped before the solver assembles it. A line's
width ends at its last visible segment: spaces hanging before a zero-width
space, or before a soft hyphen whose break the line does not take, are not
its content, as they are not for `lineText`.

Everything is `nothrow @nogc`; the breaker keeps its storage between calls,
and the lowered paragraph too: breaking the same prepared paragraph again
(by $(REF Prepared.revision, sparkles,text_layout,prepare)) at other widths
lowers it once. Keep a breaker per paragraph to keep each one lowered.
*/
module sparkles.text_layout.justify;

import sparkles.base.text.utf : UtfMode;
import sparkles.base.text.wrap_solver;

import sparkles.text_layout.alternatives : AlternativeList, AlternativeRequest, costPolicy, LayoutAlternative;
import sparkles.text_layout.errors : LayoutErrorKind, LayoutResult, layoutErr, layoutOk;
import sparkles.text_layout.layout : Cursor, LineRange;
import sparkles.text_layout.prepare : Prepared, SegmentFlag, SegmentKind, WhiteSpace;
import sparkles.text_layout.run_cache : Vec;

/// Fitness classes, from TeX: how much a line is stretched or shrunk.
alias Fitness = WrapFitness;

/// What the optimum costs: TeX's parameters, with TeX's defaults.
struct JustifyOptions
{
    /// How far a space may stretch and shrink, as fractions of its width.
    float spaceStretch = 0.5f, spaceShrink = 1.0f / 3;
    /// The largest badness a line may have in the first pass (`\tolerance`).
    float tolerance = 200;
    /// The penalty for breaking at a soft hyphen (`\hyphenpenalty`).
    int hyphenPenalty = 50;
    /// Added to every line's badness before squaring (`\linepenalty`).
    uint linePenalty = 10;
    /// Between lines whose fitness classes are not adjacent (`\adjdemerits`).
    uint adjacentDemerits = 10_000;
    /// For two hyphenated lines in a row (`\doublehyphendemerits`).
    uint doubleHyphenDemerits = 10_000;
    /// For a hyphenated next-to-last line (`\finalhyphendemerits`).
    uint finalHyphenDemerits = 5_000;
}

/// One line of an optimal paragraph.
struct OptimalLine
{
    /// The line, as `nextLine` would report it: `width` is its natural width
    /// (hyphen included), `forced` marks a paragraph's last line.
    LineRange range;
    /// The adjustment ratio: positive stretches the spaces (1 = by
    /// `spaceStretch`), negative shrinks them (−1 = by `spaceShrink`); 0 on a
    /// ragged last line.
    float ratio = 0;
    /// `100·|ratio|³`, capped at 10 000; 0 on a ragged last line.
    float badness = 0;
    /// The line's fitness class.
    Fitness fitness = Fitness.decent;
    /// What the line adds to the paragraph's total.
    double demerits = 0;
    /// The line is wider than its width (a unit too wide to fit at all).
    bool overfull;
}

/// The breaker's report on its last paragraph.
struct OptimalStats
{
    /// The paragraph's total demerits.
    double demerits = 0;
    /// Whether the first pass found nothing within `tolerance`.
    bool secondPass;
    /// Passes run: 1 within `tolerance`, 2 within twice its ratio (at
    /// least 2.5), 3 within a ratio of 10, 4 the emergency pass that
    /// admits any ratio.
    uint passes;
    /// Solver states explored, and candidate lines measured, in the pass
    /// that set the lines.
    size_t states, measurements;
}

/**
Breaks paragraphs optimally. Holds the lowered paragraph, the solver's
scratch and the lines; move-only. Reuse one across calls to reuse storage.
*/
struct OptimalBreaker
{
    private enum double unit = 4096; // fixed-point steps per pixel
    // The widest width, or sum of widths, stretch or shrink, the breaker
    // takes: 2⁵² steps, exact in a double and far inside a `long` and the
    // solver's checked sums of them.
    private enum double maxPixels = 2.0 ^^ 40;

    // The lowered paragraph.
    private Vec!WrapPrimitive primitives_;
    private Vec!WrapEndpoint endpoints_;
    private Vec!SourceRecord records_;
    private Vec!WrapPrimitive hyphens_;     // each soft-hyphen endpoint's pre-break hyphen
    private Vec!uint endpointSegment_;      // segment count consumed by each endpoint
    // Each endpoint's visible end: its segment count less the spaces, zero-width
    // breaks and soft hyphens hanging at its end (what `lineText` shows).
    private Vec!uint visibleEnd_;
    // Each endpoint's shown end: the boundary after the last segment before
    // it that shows something (a text segment of hidden scalars does not).
    private Vec!uint shownEnd_;
    private Vec!uint itemFirstContent_;    // each item's first text or box segment
    // Prefix sums per segment boundary: natural width, stretch, shrink.
    private Vec!double width_, space_, stretch_, shrink_;
    // Each endpoint's last hanging space separator (U+3000) past its visible
    // end that opens a padded item, or `uint.max`: only the glyph hangs, so
    // a line counts what comes before it and its padding.
    private Vec!uint paddedEnd_;
    private Vec!uint nextContent_;          // first segment ≥ i that is not a space
    private Vec!uint nextVisible_;          // first segment ≥ i that is text or a box
    private Vec!uint firstEndpoint_;        // first endpoint a line from i can end at
    private Vec!WrapGeometry geometry_;
    private Vec!WrapGeometrySequence sequences_;
    // Solver storage.
    private Vec!WrapSearchState states_;
    private Vec!size_t selected_, ranked_, ordering_, temporary_;
    private Vec!ulong ids_, temporaryIds_;
    private Vec!WrapPrimitive candidatePrimitives_;
    private Vec!MeasuredGlue candidateGlues_, glues_;
    private Vec!long glueWidths_;
    private Vec!SourceRecord sourceTransforms_, projectionRecords_, planRecords_;
    private Vec!WrapLine projectionLines_, planLines_;
    private Vec!WrapFragment projectionFragments_, planFragments_;
    private Vec!CellStyleSnapshot projectionStyles_, planStyles_;
    private size_t gluesUsed_;
    private bool emergency_;
    private bool gluesFull_;
    private Vec!OptimalLine lines_;
    // Alternatives: the solver's plans, and the last list with its lines.
    private Vec!WrapPlan prepared_, plans_;
    private Vec!OptimalLine alternativeLines_;
    private Vec!LayoutAlternative alternatives_;
    private const(Prepared)* p_;
    private OptimalStats stats_;
    // What the lowered paragraph was lowered from (`Prepared.revision`, 0 for none).
    private ulong loweredRevision_;
    private JustifyOptions loweredOptions_;

    @disable this(this);

    /// The report on the last paragraph broken.
    OptimalStats stats() const @safe pure nothrow @nogc => stats_;

    /**
    Breaks `p` into lines `maxWidth` wide. The lines borrow the breaker's
    storage until its next call.
    */
    LayoutResult!(const(OptimalLine)[]) breakLines(ref const Prepared p, float maxWidth,
        in JustifyOptions options = JustifyOptions.init) return @safe nothrow @nogc
    {
        float[1] one = [maxWidth];
        return breakLines(p, one[], options);
    }

    /**
    Breaks `p` into lines as wide as `widths`, one per line, the last
    repeating: how a paragraph flows around an obstacle. The widths count
    every line the call returns, across forced breaks.

    Fails with `invalidArgument` for no widths, a negative or non-finite
    one, options outside their domains or a `pre-wrap` paragraph, and with
    `outOfRange` for a width, or a paragraph's total width, stretch or
    shrink, past 2⁴⁰ px: past what the breaker's fixed point represents;
    and for a negative advance (a segment, padding or hyphen narrowed past
    zero by letter spacing), which boxes and glue cannot carry.
    */
    LayoutResult!(const(OptimalLine)[]) breakLines(ref const Prepared p, scope const(float)[] widths,
        in JustifyOptions options = JustifyOptions.init) return @safe nothrow @nogc
    {
        lines_.clear(releaseStorage: false);
        stats_ = OptimalStats.init;
        if (!widths.length)
            return layoutErr!(const(OptimalLine)[])(LayoutErrorKind.invalidArgument);
        const domain = checkDomain(p, widths, options);
        if (domain.hasError)
            return layoutErr!(const(OptimalLine)[])(domain.error.kind);
        if (!p.length)
            return layoutOk!(const(OptimalLine)[])(lines_[]);

        p_ = () @trusted { return &p; }();
        scope (exit) p_ = null;
        if (!lowerOnce(p, options))
            return layoutErr!(const(OptimalLine)[])(LayoutErrorKind.outOfRange);
        geometry_.clear(releaseStorage: false);
        foreach (w; widths)
            geometry_ ~= WrapGeometry(capacity: units(w));

        WrapPlan plan;
        // One width per output line: a forced break resets the scoring,
        // never the width schedule.
        const result = climb(options, (WrapRatio tolerance) @safe nothrow @nogc {
            const geometry = WrapGeometrySequence(geometry_[], true, byTotalLine: true);
            return solve(plan, options, tolerance, geometry);
        });
        if (!result.succeeded)
            return layoutErr!(const(OptimalLine)[])(LayoutErrorKind.noFeasibleBreaks, result.status);
        stats_.demerits = total(plan);
        appendLines(lines_, plan, options);
        return layoutOk!(const(OptimalLine)[])(lines_[]);
    }

    /**
    The `request.count` cheapest ways to set `p`, best first, over every
    width schedule in `request.geometries` and within its line-count bounds:
    what a page builder chooses from when the one optimum does not fit.

    Every distinct sequence of breaks counts as its own way, equal costs
    included, so the search keeps far more than `breakLines` does; it stops
    at `request.maximumStates` with `searchBudget`. The list is ranked
    within one pass of the tolerance ladder, the first with any way at all
    (`AlternativeList.passes`): `exhaustive` counts the ways that pass
    admits. An `exhaustive` request with more ways than `count` fails with
    `tooManyAlternatives` (`at` is a lower bound on the ways). No way within
    the bounds is an empty, exhaustive list.

    The list borrows the breaker's storage until the next call that
    succeeds: a failed call leaves the previous list as it was.
    */
    LayoutResult!AlternativeList alternatives(ref const Prepared p, in AlternativeRequest request)
        return @safe nothrow @nogc
    {
        if (!request.geometries.length || !request.count || request.minimumLines > request.maximumLines
            || !(request.lineHeight >= 0 && request.lineHeight < float.infinity))
            return layoutErr!AlternativeList(LayoutErrorKind.invalidArgument);
        foreach (ref const g; request.geometries)
        {
            if (!g.widths.length)
                return layoutErr!AlternativeList(LayoutErrorKind.invalidArgument);
            const domain = checkDomain(p, g.widths, request.cost);
            if (domain.hasError)
                return layoutErr!AlternativeList(domain.error.kind);
        }
        stats_ = OptimalStats.init;
        AlternativeList list;
        list.paragraph = p.revision;
        list.policy = costPolicy(request.cost);
        if (!p.length)
        {
            list.exhaustive = true;
            return layoutOk(list);
        }

        p_ = () @trusted { return &p; }();
        scope (exit) p_ = null;
        if (!lowerOnce(p, request.cost))
            return layoutErr!AlternativeList(LayoutErrorKind.outOfRange);
        geometry_.clear(releaseStorage: false);
        foreach (ref const g; request.geometries)
            foreach (w; g.widths)
                geometry_ ~= WrapGeometry(capacity: units(w));
        sequences_.clear(releaseStorage: false);
        size_t at;
        foreach (i, ref const g; request.geometries)
        {
            sequences_ ~= WrapGeometrySequence(geometry_[][at .. at + g.widths.length], true, i, byTotalLine: true);
            at += g.widths.length;
        }

        WrapAlternativePlans found;
        const result = climb(request.cost, (WrapRatio tolerance) @safe nothrow @nogc {
            auto r = solveRanked(found, request, tolerance);
            if (r.succeeded && !found.plans.length)
                r.status = WrapStatus.noFeasiblePlan; // a looser pass may have some
            return r;
        });
        list.passes = stats_.passes;
        if (result.status == WrapStatus.needResults)
            return layoutErr!AlternativeList(LayoutErrorKind.tooManyAlternatives, result.required);
        if (result.status == WrapStatus.budgetExhausted || result.status == WrapStatus.needScratch)
            return layoutErr!AlternativeList(LayoutErrorKind.searchBudget, request.maximumStates);
        if (result.status != WrapStatus.noFeasiblePlan && !result.succeeded)
            return layoutErr!AlternativeList(LayoutErrorKind.noFeasibleBreaks, result.status);

        alternativeLines_.clear(releaseStorage: false);
        alternatives_.clear(releaseStorage: false);
        size_t lineCount;
        foreach (ref const plan; found.plans)
            lineCount += plan.lines.length;
        alternativeLines_.reserve(lineCount); // the summaries slice it: it must not move
        foreach (ref const plan; found.plans)
        {
            const from = alternativeLines_.length;
            appendLines(alternativeLines_, plan, request.cost);
            alternatives_ ~= LayoutAlternative.summarize(alternativeLines_[][from .. $], total(plan),
                plan.geometryAlternative, request.geometries[plan.geometryAlternative].revision, request.lineHeight);
        }
        list.items = alternatives_[];
        list.exhaustive = !found.moreAlternatives;
        list.moreAlternatives = found.moreAlternatives;
        return layoutOk(list);
    }

    // Whether the paragraph, widths and options are ones the breaker takes.
    private static LayoutResult!bool checkDomain(ref const Prepared p, scope const(float)[] widths,
        in JustifyOptions options) @safe pure nothrow @nogc
    {
        foreach (w; widths)
            if (!(w >= 0 && w < float.infinity))
                return layoutErr!bool(LayoutErrorKind.invalidArgument);
            else if (w > maxPixels)
                return layoutErr!bool(LayoutErrorKind.outOfRange);
        if (p.options.whiteSpace != WhiteSpace.normal)
            return layoutErr!bool(LayoutErrorKind.invalidArgument);
        if (!(options.spaceStretch >= 0 && options.spaceShrink >= 0 && options.spaceShrink <= 1
                && options.tolerance >= 0 && options.hyphenPenalty >= -10_000 && options.hyphenPenalty <= 10_000))
            return layoutErr!bool(LayoutErrorKind.invalidArgument);
        return layoutOk(true);
    }

    // The lowered paragraph depends on the paragraph and the spacing options,
    // never on the widths: a paragraph broken again at another width (a
    // resize) is lowered once. False when it is past the fixed point's range.
    private bool lowerOnce(ref const Prepared p, in JustifyOptions options) @safe nothrow @nogc
    {
        if (p.revision && p.revision == loweredRevision_ && options.spaceStretch == loweredOptions_.spaceStretch
            && options.spaceShrink == loweredOptions_.spaceShrink
            && options.hyphenPenalty == loweredOptions_.hyphenPenalty)
            return true;
        loweredRevision_ = 0; // until lowering completes
        if (!lower(p, options))
            return false;
        loweredRevision_ = p.revision;
        loweredOptions_ = options;
        return true;
    }

    // Runs `pass` at each tolerance of the ladder until one finds a plan.
    private WrapResult climb(in JustifyOptions options,
        scope WrapResult delegate(WrapRatio tolerance) @safe nothrow @nogc pass) @safe nothrow @nogc
    {
        // TeX's tolerance is a badness, 100·r³: the ratio it allows is its cube root.
        import std.math : cbrt;
        const r = cbrt(options.tolerance / 100.0);
        // Then looser passes before the emergency one: a looser bound lets
        // more lines through, and the solver's search grows with them.
        const double[4] ladder = [r, r * 2 > 2.5 ? r * 2 : 2.5, r > 10 ? r : 10, double.infinity];
        WrapResult result;
        foreach (i, bound; ladder)
        {
            stats_.passes = cast(uint) i + 1;
            stats_.secondPass = i > 0;
            emergency_ = bound == double.infinity;
            const tolerance = bound == double.infinity ? WrapRatio(1UL << 40, 1)
                : WrapRatio(cast(ulong) (bound * 1_000_000 + 0.5), 1_000_000);
            result = pass(tolerance);
            if (result.status != WrapStatus.noFeasiblePlan)
                break;
        }
        return result;
    }

    // A plan's total demerits.
    private static double total(ref const WrapPlan plan) @safe pure nothrow @nogc
        => plan.objective.negativeCost ? -cast(double) plan.objective.costLow
            : cast(double) plan.objective.costLow + plan.objective.costHigh * 18_446_744_073_709_551_616.0;

    // Appends the plan's lines to `lines`, back as cursors.
    private void appendLines(ref Vec!OptimalLine lines, ref const WrapPlan plan, in JustifyOptions options)
        const @safe nothrow @nogc
    {
        uint from = 0;
        Fitness previous;
        bool previousFlagged, hasPrevious;
        foreach (ref const pl; plan.lines)
        {
            const e = endpoints_[pl.endpointOrdinal];
            const endSeg = endpointSegment_[pl.endpointOrdinal];
            OptimalLine line;
            const start = nextContent_[from] < endSeg ? nextContent_[from] : from;
            line.range.start = Cursor(start, 0);
            line.range.end = Cursor(endSeg, 0);
            line.range.width = cast(float) naturalWidth(from, pl.endpointOrdinal);
            line.range.hyphenated = e.flagged;
            line.range.forced = e.tag == OpportunityTag.forced;
            line.overfull = pl.overfull;
            line.fitness = pl.fitness;
            const ratio = pl.adjustment.denominator ? cast(double) pl.adjustment.numerator / pl.adjustment.denominator : 0;
            line.ratio = cast(float) (pl.adjustment.negative ? -ratio : ratio);
            const ragged = e.paragraphEnd && !pl.overfull && pl.adjustment.numerator == 0;
            double badness = pl.overfull ? 10_000 : ragged ? 0 : 100 * ratio * ratio * ratio;
            if (badness > 10_000)
                badness = 10_000;
            line.badness = cast(float) badness;
            // TeX's demerits, as the solver charges them: from the badness it
            // computed exactly from the same ratio (rounded up, so a line
            // stretched by one step costs 1), not the rounded float.
            ulong exact = pl.overfull ? 10_000 : 0;
            if (!pl.overfull && !ragged && !wrapBadness(pl.adjustment, exact).succeeded)
                exact = 10_000; // unreachable: the solver computed it from this ratio
            const b = cast(double) exact;
            double d = (options.linePenalty + b) * (options.linePenalty + b);
            if (e.tag == OpportunityTag.optional) // a negative penalty's square is a credit
                d += (e.penalty < 0 ? -1.0 : 1.0) * e.penalty * e.penalty;
            if (hasPrevious)
            {
                const diff = cast(int) line.fitness - cast(int) previous;
                if (diff > 1 || diff < -1)
                    d += options.adjacentDemerits;
                if (previousFlagged && e.flagged)
                    d += options.doubleHyphenDemerits;
                if (previousFlagged && e.paragraphEnd)
                    d += options.finalHyphenDemerits;
            }
            line.demerits = d;
            previous = line.fitness;
            previousFlagged = e.flagged;
            hasPrevious = !e.paragraphEnd;
            lines ~= line;
            from = endSeg;
        }
    }

    // Lowers `p` to primitives and endpoints, and the prefix sums the provider
    // reads. False when an advance, coefficient or sum the provider converts
    // to fixed point is negative, past `maxPixels` or not a number: nothing
    // lowered may be used then. Every advance being nonnegative is what makes
    // the widths grow with a line's end (the tail certificate in `measure`).
    private bool lower(ref const Prepared p, in JustifyOptions o) @safe nothrow @nogc
    {
        static bool representable(double px) => px >= 0 && px <= maxPixels;
        const n = p.length;
        primitives_.clear(releaseStorage: false);
        endpoints_.clear(releaseStorage: false);
        records_.clear(releaseStorage: false);
        hyphens_.clear(releaseStorage: false);
        endpointSegment_.clear(releaseStorage: false);
        visibleEnd_.clear(releaseStorage: false);
        shownEnd_.clear(releaseStorage: false);
        itemFirstContent_.clear(releaseStorage: false);
        itemFirstContent_.length = p.itemInfo.length;
        itemFirstContent_[][] = uint.max;
        width_.clear(releaseStorage: false);
        space_.clear(releaseStorage: false);
        stretch_.clear(releaseStorage: false);
        shrink_.clear(releaseStorage: false);
        paddedEnd_.clear(releaseStorage: false);
        nextContent_.clear(releaseStorage: false);
        nextVisible_.clear(releaseStorage: false);
        firstEndpoint_.clear(releaseStorage: false);

        // Soft hyphens first: endpoints borrow their hyphens, so this array must not move later.
        size_t softBreaks;
        foreach (i; 0 .. n)
            if (p.kinds[i] == SegmentKind.softHyphen && p.flags[i] & SegmentFlag.breakAfter && i + 1 < n)
                ++softBreaks;
        hyphens_.reserve(softBreaks);

        // Every array sized once and written by index: this runs per call.
        primitives_.length = n;
        records_.length = n;
        width_.length = n + 1;
        space_.length = n + 1;
        stretch_.length = n + 1;
        shrink_.length = n + 1;
        paddedEnd_.length = n;
        endpoints_.length = n;
        endpointSegment_.length = n;
        width_[0] = space_[0] = stretch_[0] = shrink_[0] = 0;
        visibleEnd_.length = n;
        shownEnd_.length = n;
        size_t endpointCount;
        size_t lastItem = size_t.max;
        uint lastVisible; // the boundary after the last segment a line shows
        uint lastShown;   // the same, a text segment of hidden scalars left out
        uint lastPadded = uint.max; // the last hanging separator that opens a padded item
        // What a line's natural width may add to the prefix sums: an item's
        // padding paid again, and a hyphen.
        double reserve = 0;
        foreach (i; 0 .. n)
        {
            const kind = p.kinds[i];
            const start = p.starts[i], end = p.starts[i + 1];
            const w = p.widths[i];
            WrapPrimitive prim;
            prim.id = i + 1;
            prim.dimension = WrapDimension.physical;
            prim.fragment = WrapFragment(kind: FragmentKind.bytes, sourceStart: start,
                sourceEnd: end, provenance: ProvenanceKind.original);
            double dw = 0, ds = 0, dk = 0;
            final switch (kind)
            {
            case SegmentKind.text:
            case SegmentKind.box:
                prim.kind = PrimitiveKind.box;
                dw = w;
                // An item's padding, charged where it starts (a line that starts
                // inside the item pays it again: see `naturalWidth`). Each is
                // checked on its own: padding must not hide a negative advance.
                if (!representable(w))
                    return false;
                const item = p.itemOf(i);
                if (item != lastItem)
                {
                    const extra = p.itemInfo[item].extraWidth;
                    if (!representable(extra))
                        return false;
                    dw += extra;
                    if (p.flags[i] & SegmentFlag.hangs && extra != 0)
                        lastPadded = cast(uint) i;
                    reserve = extra > reserve ? extra : reserve;
                }
                lastItem = item;
                if (itemFirstContent_[item] == uint.max)
                    itemFirstContent_[item] = cast(uint) i;
                break;
            case SegmentKind.space:
                prim.kind = PrimitiveKind.glue;
                prim.fragment.kind = FragmentKind.glue;
                dw = w;
                ds = w * o.spaceStretch;
                dk = w * o.spaceShrink;
                break;
            case SegmentKind.softHyphen:
                prim.kind = PrimitiveKind.discretionary;
                const hyphen = p.itemInfo[p.itemOf(i)].hyphenWidth;
                if (!representable(hyphen))
                    return false;
                reserve = hyphen > reserve ? hyphen : reserve;
                break;
            case SegmentKind.zeroWidthBreak:
            case SegmentKind.hardBreak: // a separator: always a forced break
                prim.kind = PrimitiveKind.penalty;
                break;
            case SegmentKind.preservedSpace:
            case SegmentKind.tab:
                assert(false, "pre-wrap is refused before lowering");
            }
            // No advance or coefficient is negative (a letter spacing tighter
            // than its glyphs): boxes and glue have none, and each sum below
            // then bounds every term in it.
            if (!(representable(dw) && representable(ds) && representable(dk)))
                return false;
            width_[i + 1] = width_[i] + dw;
            space_[i + 1] = space_[i] + (kind == SegmentKind.space ? dw : 0);
            stretch_[i + 1] = stretch_[i] + ds;
            shrink_[i + 1] = shrink_[i] + dk;
            // Every width converted to fixed point, here or in `measure`, is at
            // most one of these sums (with the reserve, twice): checked before
            // any is converted. A NaN fails the check too.
            if (!(width_[i + 1] + 2 * reserve <= maxPixels && stretch_[i + 1] <= maxPixels
                    && shrink_[i + 1] <= maxPixels))
                return false;
            // A soft hyphen shows only as the hyphen of an endpoint that
            // takes it; a hanging space separator (U+3000), only once
            // something follows it on the line.
            if ((kind == SegmentKind.text || kind == SegmentKind.box) && !(p.flags[i] & SegmentFlag.hangs))
                lastVisible = cast(uint) (i + 1);
            // Nor does a text segment of hidden scalars (bidi controls), ever.
            if (kind == SegmentKind.text && !(p.flags[i] & (SegmentFlag.hangs | SegmentFlag.hidden))
                || kind == SegmentKind.box)
                lastShown = cast(uint) (i + 1);
            prim.advance = units(dw);
            if (kind == SegmentKind.space)
            {
                prim.stretch = units(ds);
                prim.shrink = units(dk) < prim.advance ? units(dk) : prim.advance;
            }
            primitives_[i] = prim;
            records_[i] = SourceRecord(start, end, ProvenanceKind.original, i);

            const f = p.flags[i];
            const last = i + 1 == n;
            if (!(f & SegmentFlag.breakAfter) && !last)
                continue;
            WrapEndpoint e;
            e.end = i + 1;
            e.contentEnd = kind == SegmentKind.space ? i : i + 1;
            e.sourceEnd = end;
            e.alternativeId = endpointCount + 1;
            if (last || f & SegmentFlag.mandatory)
            {
                e.tag = OpportunityTag.forced;
                e.paragraphEnd = true;
                e.terminal = last;
            }
            else if (kind == SegmentKind.softHyphen)
            {
                e.origin = OpportunityOrigin.discretionary;
                e.flagged = true;
                e.penalty = o.hyphenPenalty;
                WrapPrimitive hyphen;
                hyphen.kind = PrimitiveKind.box;
                hyphen.id = n + 1 + hyphens_.length;
                hyphen.dimension = WrapDimension.physical;
                hyphen.advance = units(p.itemInfo[p.itemOf(i)].hyphenWidth);
                hyphen.fragment = WrapFragment(kind: FragmentKind.bytes, bytes: "-", sourceStart: end, sourceEnd: end,
                    anchor: end, provenance: ProvenanceKind.synthetic, reason: SyntheticReason.hyphen);
                hyphens_ ~= hyphen;
                e.pre = hyphens_[][$ - 1 .. $];
            }
            // A penalty or discretionary at a forced endpoint is that endpoint's.
            if ((kind == SegmentKind.softHyphen || kind == SegmentKind.zeroWidthBreak || kind == SegmentKind.hardBreak)
                && (last || f & SegmentFlag.mandatory))
                primitives_[i].opportunity = OpportunityTag.forced;
            endpoints_[endpointCount] = e;
            visibleEnd_[endpointCount] = lastVisible;
            shownEnd_[endpointCount] = lastShown;
            paddedEnd_[endpointCount] = lastPadded != uint.max && lastPadded >= lastVisible ? lastPadded : uint.max;
            endpointSegment_[endpointCount++] = cast(uint) (i + 1);
        }
        endpoints_.length = endpointCount;
        endpointSegment_.length = endpointCount;
        visibleEnd_.length = endpointCount;
        shownEnd_.length = endpointCount;
        paddedEnd_.length = endpointCount;
        // A discretionary or penalty with no endpoint of its own cannot be taken.
        {
            size_t k;
            foreach (i; 0 .. n)
            {
                while (k < endpoints_.length && endpoints_[k].end < i + 1)
                    ++k;
                auto prim = &primitives_[i];
                if ((prim.kind == PrimitiveKind.penalty || prim.kind == PrimitiveKind.discretionary)
                    && !(k < endpoints_.length && endpoints_[k].end == i + 1))
                    prim.opportunity = OpportunityTag.forbidden;
            }
        }
        // The first content segment at or after each boundary, and the first endpoint past it.
        nextContent_.length = n + 1;
        nextContent_[n] = cast(uint) n;
        nextVisible_.length = n + 1;
        nextVisible_[n] = cast(uint) n;
        foreach_reverse (i; 0 .. n)
        {
            const kind = p.kinds[i];
            nextContent_[i] = kind == SegmentKind.space ? nextContent_[i + 1] : cast(uint) i;
            nextVisible_[i] = kind == SegmentKind.text || kind == SegmentKind.box ? cast(uint) i : nextVisible_[i + 1];
        }
        // A line that shows nothing (or only a hyphen) ends only at a forced
        // break: the first endpoint a line from `i` can end at is past `i` and
        // forced or past something visible. Both bounds grow with `i`, so an
        // endpoint that fails for one boundary fails for every later one.
        firstEndpoint_.length = n + 1;
        {
            size_t k;
            foreach (i; 0 .. n + 1)
            {
                while (k < endpoints_.length && (endpoints_[k].end <= i
                        || !endpoints_[k].paragraphEnd && shownEnd_[k] <= i))
                    ++k;
                firstEndpoint_[i] = cast(uint) k;
            }
        }
        return true;
    }

    private static long units(double px) @safe pure nothrow @nogc => cast(long) (px * unit + 0.5);

    // The natural width of the line from boundary `from` to endpoint `e`: its
    // content up to its visible end, the padding of an item it starts inside,
    // and a hyphen. O(1).
    private double naturalWidth(size_t from, size_t e) const @safe nothrow @nogc
    {
        const ep = endpoints_[e];
        const start = nextContent_[from];
        const end = visibleEnd_[e];
        const stop = endpointSegment_[e];
        const p = p_;
        // A hanging space separator past the visible end that opens a padded
        // item: only its glyph hangs, the padding and all before it count.
        const padded = paddedEnd_[e];
        // An item whose first text or box on the line comes after the item's
        // first (where lowering charged its padding) pays its padding on this
        // line too: the item of what the line shows first, not of an
        // invisible segment (a soft hyphen not taken) it starts on.
        const first = nextVisible_[start];
        const reopened = p !is null && first < stop && itemFirstContent_[p.itemOf(first)] < first
            ? p.itemInfo[p.itemOf(first)].extraWidth : 0;
        double w = 0;
        if (p !is null && padded != uint.max && padded >= start)
            w = width_[padded] - width_[start] + p.itemInfo[p.itemOf(padded)].extraWidth;
        else if (end > start)
            w = width_[end] - width_[start];
        // A line that shows only hanging separators, the first inside an
        // item that started before the line (after a forced break, say):
        // that separator opens the item's padding on this line, which
        // `paddedEnd_` (an item's first content alone) cannot see. Only its
        // glyph hangs: the white space before it counts, as the padding does.
        else if (reopened != 0 && p.flags[first] & SegmentFlag.hangs)
            w = width_[first] - width_[start];
        w += reopened;
        if (ep.pre.length)
            w += ep.pre[0].advance / unit;
        return w;
    }

    private WrapResult solve(ref WrapPlan plan, in JustifyOptions o, WrapRatio tolerance,
        WrapGeometrySequence geometry) @safe nothrow @nogc
    {
        enum all = size_t.max;
        const limits = WrapLimits(all, all, all, all, all, all, all, all);
        const r = attempt(1, (const ref MeasurableInput input, scope WrapProvider provider, WrapSolverScratch scratch,
            WrapPlanStorage storage) @safe nothrow @nogc
            => trySolveWrap(input, geometry, provider, solverOptions(o, tolerance), limits, scratch, storage, plan));
        if (r.succeeded)
        {
            stats_.states = plan.usage.states;
            stats_.measurements = plan.usage.measurements;
        }
        return r;
    }

    private WrapResult solveRanked(ref WrapAlternativePlans found, in AlternativeRequest request,
        WrapRatio tolerance) @safe nothrow @nogc
    {
        enum all = size_t.max;
        const limits = WrapLimits(all, all, all, request.maximumStates, all, all, all, all);
        // No more ways than states, however many are asked for.
        const count = request.count < request.maximumStates ? request.count : request.maximumStates;
        auto options = solverOptions(request.cost, tolerance);
        options.minimumLines = request.minimumLines;
        options.maximumLines = request.maximumLines;
        const r = attempt(count, (const ref MeasurableInput input, scope WrapProvider provider, WrapSolverScratch scratch,
            WrapPlanStorage storage) @safe nothrow @nogc {
            found = WrapAlternativePlans.init;
            const room = storage.lines.length / (endpoints_.length + 1);
            if (prepared_.length < room)
                prepared_.length = room;
            if (plans_.length < room)
                plans_.length = room;
            return trySolveWrapAlternatives(input, sequences_[], provider, options, limits, count,
                request.exhaustive, scratch, prepared_[], WrapAlternativeStorage(plans_[], storage), found);
        });
        if (r.succeeded && found.plans.length)
        {
            stats_.states = found.plans[0].usage.states;
            stats_.measurements = found.plans[0].usage.measurements;
        }
        return r;
    }

    // How many plans the storage holds.
    package size_t planRoom() const => plans_.length;

    private static WrapSolverOptions solverOptions(in JustifyOptions o, WrapRatio tolerance) @safe pure nothrow @nogc
        => WrapSolverOptions(solver: WrapSolver.knuthPlass, stretchTolerance: tolerance,
            terminal: TerminalAdjustment.ragged, linePenalty: o.linePenalty, fitnessDemerit: o.adjacentDemerits,
            consecutiveDiscretionaryDemerit: o.doubleHyphenDemerits,
            terminalDiscretionaryDemerit: o.finalHyphenDemerits);

    // Runs `run` with the breaker's storage, growing it until it is enough
    // for the search and for the plans it finds, `most` of them at most: what
    // is asked for may be far more than there are.
    private WrapResult attempt(size_t most, scope WrapResult delegate(const ref MeasurableInput, scope WrapProvider,
        WrapSolverScratch, WrapPlanStorage) @safe nothrow @nogc run) @safe nothrow @nogc
    {
        const records = primitives_.length + hyphens_.length + 4;
        // Labels no longer multiply by line count: a few per endpoint is
        // ample, and storage a pass outgrew stays for the next.
        size_t stateCap = endpoints_.length * 8 + 256;
        if (states_.length > stateCap)
            stateCap = states_.length;
        size_t glueCap = stateCap * 4 > glues_.length ? stateCap * 4 : glues_.length;
        size_t plans = most < 8 ? most : 8;
        WrapResult r;
        foreach (_; 0 .. 32)
        {
            grow(records, stateCap, glueCap, plans);
            gluesUsed_ = 0;
            gluesFull_ = false;
            // Malformed UTF-8 as preparation decoded it: each bad byte a
            // replacement, never an encoding error here.
            const input = MeasurableInput(SourceSnapshot(p_.text), primitives_[], endpoints_[], records_[],
                WrapDimension.physical, malformed: UtfMode.replacement);
            WrapProvider provider;
            provider.exact = true;
            provider.lineIndependent = true; // a line's measure is its start and end alone
            provider.measure = &measure;
            WrapSolverScratch scratch;
            scratch.states = states_[];
            scratch.selected = selected_[];
            scratch.ranked = ranked_[];
            scratch.ordering = ordering_[];
            scratch.temporary = temporary_[];
            scratch.ids = ids_[];
            scratch.temporaryIds = temporaryIds_[];
            scratch.candidatePrimitives = candidatePrimitives_[];
            scratch.candidateGlues = candidateGlues_[];
            scratch.glueWidths = glueWidths_[];
            scratch.sourceTransforms = sourceTransforms_[];
            scratch.projection = WrapProjectionScratch(projectionLines_[], projectionFragments_[],
                projectionRecords_[], projectionStyles_[]);
            r = run(input, provider, scratch, WrapPlanStorage(planLines_[], planFragments_[], planRecords_[],
                planStyles_[]));
            if (r.status == WrapStatus.callbackFailure && gluesFull_)
                glueCap *= 2;
            else if (plans < most && (r.status == WrapStatus.needResults
                || r.status == WrapStatus.needPlanStorage || r.status == WrapStatus.needScratch))
            {
                if (r.status == WrapStatus.needScratch)
                    stateCap *= 2;
                const wanted = r.status == WrapStatus.needResults && r.required > plans ? r.required : plans * 2;
                plans = wanted < most ? wanted : most;
            }
            else if (r.status == WrapStatus.needScratch)
                stateCap *= 2;
            else
                return r;
        }
        return r;
    }

    private void grow(size_t records, size_t states, size_t glues, size_t plans) @safe nothrow @nogc
    {
        static void size(V)(ref V v, size_t n)
        {
            if (v.length < n)
                v.length = n;
        }
        size(states_, states);
        size(ranked_, states);
        size(ordering_, states);
        size(temporary_, states);
        size(selected_, records);
        size(ids_, records);
        size(temporaryIds_, records);
        size(candidatePrimitives_, 4);
        size(candidateGlues_, 4);
        size(glueWidths_, 8);
        size(sourceTransforms_, records);
        size(projectionLines_, (endpoints_.length + 1) * plans);
        size(projectionFragments_, 4 * plans);
        size(projectionRecords_, records * 2 * plans);
        size(projectionStyles_, 1);
        size(planLines_, (endpoints_.length + 1) * plans);
        size(planFragments_, 4 * plans);
        size(planRecords_, records * 2 * plans);
        size(planStyles_, 1);
        size(glues_, glues);
    }

    // The solver's measure: one candidate line, from prefix sums.
    private WrapResult measure(const ref MeasurableInput input, WrapCandidate key, WrapGeometry geometry,
        size_t remainingWork, ref WrapMeasurement m) @safe nothrow @nogc
    {
        const from = key.start.primitive;
        const e = key.endpoint;
        const ep = endpoints_[e];
        const start = nextContent_[from];
        const end = visibleEnd_[e] > start ? visibleEnd_[e] : start;
        const natural = units(naturalWidth(from, e));
        long glue = units(space_[end] - space_[start]);
        long stretch = units(stretch_[end] - stretch_[start]);
        long shrink = units(shrink_[end] - shrink_[start]);
        if (glue < 0)
            glue = 0;
        if (shrink > glue)
            shrink = glue;
        m = WrapMeasurement.init;
        m.work = 1;
        m.opaqueMaterialization = true;
        m.materializationId = 1;
        // A line that would show nothing, or a hyphen alone, is no line.
        if (e < firstEndpoint_[start])
        {
            m.safeBreak = false;
            return WrapResult.init;
        }
        // A paragraph's last line is set ragged, so it must fit unshrunk.
        if ((ep.paragraphEnd ? natural : natural - shrink) > geometry.capacity)
        {
            // Too wide even shrunk: a single unit is set overfull; a longer
            // candidate is no line at all, skipped before the solver costs it.
            if (firstEndpoint_[start] != e)
            {
                m.safeBreak = false;
                // Every later endpoint holds this one's content and more, each
                // segment adding more width than it can shrink: once the content
                // alone (this endpoint's hyphen aside) cannot shrink into the
                // line, no later line can, and the solver's scan of this start
                // ends here instead of at the paragraph's end. The margin
                // absorbs the fixed-point rounding of the sums.
                const hyphen = ep.pre.length ? ep.pre[0].advance : 0;
                if (natural - hyphen - shrink > geometry.capacity + 4)
                {
                    m.noFollowingFit = true;
                    m.noOverfullTail = true;
                }
                return WrapResult.init;
            }
            m.allowOverfull = true;
            // Set ragged, a last line is not shrunk by paint either: offered
            // shrink, the solver would count it fitting at a width it is
            // never drawn at.
            if (ep.paragraphEnd)
                shrink = 0;
        }
        // A line with nothing to stretch can still be set, as underfull, when
        // it must be: a single unit too wide to share its line with the next
        // (in the emergency pass, any single unit: so that pass always succeeds).
        // One unit of stretch makes its ratio finite and its badness the worst.
        // (Admitting every underfull line would let the solver's states, one
        // per line count, multiply.)
        if (stretch == 0 && natural < geometry.capacity && firstEndpoint_[start] == e)
        {
            const next = e + 1;
            if (emergency_ || next >= endpoints_.length || ep.paragraphEnd || units(naturalWidth(from, next))
                    - units(shrink_[visibleEnd_[next] > start ? visibleEnd_[next] : start] - shrink_[start])
                    > geometry.capacity)
                stretch = 1;
        }
        if (gluesUsed_ == glues_.length)
        {
            gluesFull_ = true;
            return WrapResult(status: WrapStatus.callbackFailure);
        }
        auto g = &glues_[gluesUsed_];
        *g = MeasuredGlue(glue, stretch, shrink, glue - shrink, long.max, 0);
        m.natural = natural;
        m.stretch = stretch;
        m.shrink = shrink;
        m.glues = glues_[][gluesUsed_ .. gluesUsed_ + 1];
        ++gluesUsed_;
        return WrapResult.init;
    }
}

version (unittest)
{
    import sparkles.text_layout.font : fixedSetup, Font, TextEngine;
    import sparkles.text_layout.layout : lineText, nextLine;
    import sparkles.text_layout.paint : lineRuns, LineRun, PaintOptions;
    import sparkles.text_layout.prepare : prepare;
}

///
@("text_layout.justify.breakLines.shrinks")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, spaces too
    Prepared p;
    assert(prepare(e, p, "aaaa bbbb cc", f).hasValue);
    OptimalBreaker kp;
    // 44 px: "aaaa bbbb" is 45 px, and fits with its space shrunk by 1 px.
    const lines = kp.breakLines(p, 44).value;
    assert(lines.length == 2);
    assert(lineText(p, lines[0].range) == "aaaa bbbb" && lineText(p, lines[1].range) == "cc");
    // Shrunk by more than half its shrinkability: a tight line.
    assert(lines[0].ratio < -0.59 && lines[0].ratio > -0.61 && lines[0].fitness == Fitness.tight);
    assert(lines[1].range.forced && lines[1].ratio == 0 && lines[1].badness == 0);
    // Painted justified, the space shrinks and the line is 44 px wide.
    float[2] xs;
    size_t n;
    const w = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, lines[0].range, PaintOptions(44));
    assert(n == 2 && xs[1] > 23.99 && xs[1] < 24.01 && w > 43.99 && w < 44.01);
    // Greedy cannot shrink: it sets "aaaa" alone.
    LineRange greedy;
    assert(nextLine(p, 44, Cursor.init, greedy) && lineText(p, greedy) == "aaaa");
}

///
@("text_layout.justify.breakLines.beatsGreedy")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    // Greedy sets "aa bb cc" and "dd eeeeee", both stretched by twice their
    // stretchability; shrinking the first line's spaces does better.
    assert(prepare(e, p, "aa bb cc dd eeeeee ff gg", f).hasValue);
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 50).value;
    assert(lineText(p, lines[0].range) == "aa bb cc dd" && lines[0].ratio < 0);
    double total = 0;
    foreach (ref l; lines)
    {
        total += l.demerits;
        assert(l.ratio <= 2.0001f);
    }
    // The lines' demerits add up to the solver's total.
    assert(total > kp.stats.demerits - 2 && total < kp.stats.demerits + 2);
    LineRange greedy;
    assert(nextLine(p, 50, Cursor.init, greedy) && lineText(p, greedy) == "aa bb cc");
}

///
@("text_layout.justify.breakLines.hyphens")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "aa hy­phen­ation and more", f).hasValue);
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 40).value;
    bool hyphenated;
    foreach (ref l; lines)
        hyphenated |= l.range.hyphenated;
    assert(hyphenated);
    // Consecutive, covering the paragraph.
    assert(lines[0].range.start == Cursor.init && lines[$ - 1].range.end == Cursor(cast(uint) p.length, 0));
    foreach (i; 1 .. lines.length)
        assert(lines[i].range.start >= lines[i - 1].range.end);
}

///
@("text_layout.justify.breakLines.overfull")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "a supercalifragilistic word", f).hasValue);
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 50).value;
    assert(lines.length == 3);
    assert(lineText(p, lines[1].range) == "supercalifragilistic" && lines[1].overfull);
    assert(kp.stats.secondPass); // "a" alone is underfull: only the second pass sets it
    assert(kp.breakLines(p, -1).error.kind == LayoutErrorKind.invalidArgument);
}

// A paragraph's last line is set ragged, so one too wide for its line is
// overfull: it is not shrunk to fit, since paint will not shrink it either.
// LB14 keeps "( a" whole, 15 px against 14.
@("text_layout.justify.breakLines.raggedLastLineOverfull")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "( a", f).hasValue);
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 14).value;
    assert(lines.length == 1 && lines[0].range.forced);
    const painted = lineRuns!((LineRun r) {})(p, lines[0].range, PaintOptions(14));
    assert(painted == 15 && lines[0].range.width == 15);
    assert(lines[0].overfull && lines[0].badness == 10_000);
}

@("text_layout.justify.breakLines.everyWidth")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    enum text = "The Knuth-Plass algorithm, developed by Donald Knuth and Michael Plass for the TeX "
        ~ "type­set­ting system in 1981, remains the gold stan­dard for para­graph "
        ~ "op­ti­mi­za­tion.";
    assert(prepare(e, p, text, f).hasValue);
    OptimalBreaker kp;
    foreach (w; 60 .. 400)
    {
        const lines = kp.breakLines(p, w).value;
        Cursor at;
        foreach (ref l; lines)
        {
            assert(l.range.start >= at);
            at = l.range.end;
            const painted = lineRuns!((LineRun r) {})(p, l.range, PaintOptions(w));
            assert(l.overfull || painted <= w + 0.01f);
            // An overfull line is drawn as the breaker set it, unshrunk.
            assert(!l.overfull || painted == l.range.width);
        }
        assert(at == Cursor(cast(uint) p.length, 0));
    }
}

// Every break, ratio, demerit and fitness at 370 widths of two paragraphs,
// folded into one hash: the value the breaker gave before its search was made
// faster (tail certificates, merged line counts, the kept lowering).
@("text_layout.justify.breakLines.golden")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    static immutable string[2] texts = [
        "The Knuth-Plass algorithm, developed by Donald Knuth and Michael Plass for the TeX "
            ~ "type­set­ting system in 1981, remains the gold stan­dard for para­graph "
            ~ "op­ti­mi­za­tion.",
        "a supercalifragilistic word in a column, and an un­break­able ex­am­ple too",
    ];
    ulong h = 0xcbf29ce484222325;
    void mix(ulong v) { h = (h ^ v) * 0x100000001b3; }
    OptimalBreaker kp;
    foreach (text; texts)
    {
        Prepared p;
        assert(prepare(e, p, text, f).hasValue);
        foreach (w; 30 .. 400)
            foreach (ref l; kp.breakLines(p, w).value)
            {
                mix(l.range.start.segment);
                mix(l.range.end.segment);
                mix(l.range.hyphenated);
                mix(l.overfull);
                mix(cast(long) (l.ratio * 10_000));
                mix(cast(long) l.demerits);
                mix(l.fitness);
            }
    }
    assert(h == 0x7be79bf0966fe4e8);
}

// The lowered paragraph is kept by revision: preparing other text into the
// same value, or changing the spacing, lowers it again.
@("text_layout.justify.breakLines.keepsTheLoweringByRevision")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "aa bb cc dd eeeeee ff gg", f).hasValue);
    OptimalBreaker kp, fresh;
    assert(kp.breakLines(p, 50).value.length == fresh.breakLines(p, 50).value.length);
    assert(prepare(e, p, "aaaa bbbb cc", f).hasValue);
    const lines = kp.breakLines(p, 44).value;
    assert(lines.length == 2 && lineText(p, lines[0].range) == "aaaa bbbb");
    // Without shrink "aaaa bbbb" (45 px) no longer fits 44 px.
    const rigid = kp.breakLines(p, 44, JustifyOptions(spaceShrink: 0)).value;
    assert(lineText(p, rigid[0].range) == "aaaa");
}

// A zero-width space ending the paragraph is its forced end, as a soft
// hyphen there is.
@("text_layout.justify.breakLines.trailingZeroWidthSpace")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "abc\u200B", f).hasValue);
    OptimalBreaker kp;
    const r = kp.breakLines(p, 100);
    assert(r.hasValue && r.value.length == 1 && lineText(p, r.value[0].range) == "abc");
}

// Widths and coefficients past the fixed-point range are refused with
// `outOfRange` before any reaches the conversion.
@("text_layout.justify.breakLines.outOfRange")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : InlineItem, prepareInline;
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "aa bb cc", f).hasValue);
    OptimalBreaker kp;
    assert(kp.breakLines(p, 1e16f).error.kind == LayoutErrorKind.outOfRange);
    assert(kp.breakLines(p, 50, JustifyOptions(spaceStretch: float.infinity)).error.kind
        == LayoutErrorKind.outOfRange);
    assert(kp.breakLines(p, 50, JustifyOptions(spaceStretch: 1e30f)).error.kind == LayoutErrorKind.outOfRange);
    assert(kp.breakLines(p, 1e9f).value.length == 1, "a wide but representable width sets one line");
    InlineItem[2] items = [InlineItem.of("aa ", f, false, float.infinity), InlineItem.of("bb", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    assert(kp.breakLines(p, 50).error.kind == LayoutErrorKind.outOfRange);
    assert(kp.breakLines(p, 50).error.kind == LayoutErrorKind.outOfRange, "a refused lowering is not kept");
}

// A negative discretionary penalty lowers a line's demerits, as base's
// solver charges it: `(l + b)² − p²`.
@("text_layout.justify.breakLines.negativePenaltyDemerits")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "a\u00ADbbbb", f).hasValue);
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 10, JustifyOptions(hyphenPenalty: -50)).value;
    assert(lines.length == 2 && lines[0].range.hyphenated && lines[0].range.width == 10);
    assert(lines[0].demerits == 10 * 10 - 50 * 50);
    double total = 0;
    foreach (ref l; lines)
        total += l.demerits;
    assert(total == kp.stats.demerits);
}

// Every advance is checked before the fixed-point conversion: one far
// negative, or negative at all (letter spacing tighter than the glyphs),
// is refused rather than converted.
@("text_layout.justify.breakLines.negativeAdvances")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    OptimalBreaker kp;
    f.letterSpacing = -1e20f;
    assert(prepare(e, p, "a", f).hasValue);
    assert(kp.breakLines(p, 50).error.kind == LayoutErrorKind.outOfRange);
    f.letterSpacing = -6;
    assert(prepare(e, p, "aa bb", f).hasValue);
    assert(kp.breakLines(p, 50).error.kind == LayoutErrorKind.outOfRange);
    // Tracking tighter but not past the glyphs is ordinary.
    f.letterSpacing = -1;
    assert(prepare(e, p, "aa bb", f).hasValue);
    assert(kp.breakLines(p, 50).value.length == 1);
}

// A line stretched by one fixed-point step has a badness the solver rounds
// up to 1: its demerits are `(10 + 1)²`, as the solver charged them.
@("text_layout.justify.breakLines.tinyAdjustmentDemerits")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "a b cc", f).hasValue);
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 15 + 1.0f / 4096).value;
    assert(lines.length == 2 && lineText(p, lines[0].range) == "a b");
    assert(lines[0].demerits == 121);
    double total = 0;
    foreach (ref l; lines)
        total += l.demerits;
    assert(total == kp.stats.demerits);
}

// Malformed UTF-8 that preparation accepted (with replacement) breaks
// optimally too, as it lays out greedily.
@("text_layout.justify.breakLines.malformedUtf8")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "a\xFFb c", f).hasValue);
    LineRange greedy;
    assert(nextLine(p, 100, Cursor.init, greedy));
    OptimalBreaker kp;
    const r = kp.breakLines(p, 100);
    assert(r.hasValue && r.value.length == 1 && r.value[0].range.end == greedy.end);
}

// A space hanging before a zero-width space is not the line's content: the
// line is as wide as `lineText` and `lineRuns` show it.
@("text_layout.justify.breakLines.hangingSpaceBeforeZeroWidthSpace")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "a ​", f).hasValue);
    OptimalBreaker kp;
    auto lines = kp.breakLines(p, 5).value;
    assert(lines.length == 1 && lineText(p, lines[0].range) == "a");
    assert(!lines[0].overfull && lines[0].range.width == 5);
    // Mid-paragraph, the hanging space neither widens the line nor stretches.
    assert(prepare(e, p, "aa ​bb", f).hasValue);
    lines = kp.breakLines(p, 10).value;
    assert(lines.length == 2 && lineText(p, lines[0].range) == "aa");
    assert(!lines[0].overfull && lines[0].range.width == 10 && lines[0].ratio == 0);
}

// A line that starts inside a padded item pays its padding again; one that
// starts at the item's first content does not.
@("text_layout.justify.breakLines.paddingInsideAnItem")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : InlineItem, prepareInline;
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[2] items = [InlineItem.of("aa bb cc", f, false, 4), InlineItem.of(" dd", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 14).value;
    assert(lines.length == 4);
    assert(lineText(p, lines[0].range) == "aa" && lines[0].range.width == 14);
    assert(lineText(p, lines[1].range) == "bb" && lines[1].range.width == 14);
    assert(lineText(p, lines[2].range) == "cc" && lines[2].range.width == 14);
    assert(lineText(p, lines[3].range) == "dd" && lines[3].range.width == 10);
}

// A soft hyphen shows nothing unless its break is taken: a space before it
// hangs at a forced end, as before any invisible end; at a taken
// discretionary break the line is its content and the hyphen.
@("text_layout.justify.breakLines.softHyphenAfterSpace")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    OptimalBreaker kp;
    assert(prepare(e, p, "a \u00AD", f).hasValue);
    auto lines = kp.breakLines(p, 10).value;
    assert(lines.length == 1 && lineText(p, lines[0].range) == "a");
    assert(lines[0].range.width == 5 && !lines[0].range.hyphenated);
    assert(lineRuns!((LineRun r) {})(p, lines[0].range) == 5);
    // (A soft hyphen right after a space offers no break to take.)
    assert(prepare(e, p, "aa\u00ADbbbb", f).hasValue);
    lines = kp.breakLines(p, 15).value;
    assert(lines.length == 2 && lines[0].range.hyphenated && lineText(p, lines[0].range) == "aa");
    assert(lines[0].range.width == 15);
    assert(lineRuns!((LineRun r) {})(p, lines[0].range) == 15);
    LineRange greedy;
    assert(nextLine(p, 15, Cursor.init, greedy) && greedy.hyphenated && greedy.width == 15);
}

// Padding cannot hide a negative advance: each is checked on its own.
@("text_layout.justify.breakLines.negativeAdvanceUnderPadding")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : InlineItem, prepareInline;
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    f.letterSpacing = -6; // a −1 px "a"
    Prepared p;
    InlineItem[1] items = [InlineItem.of("a", f, false, 2)];
    assert(prepareInline(e, p, items[]).hasValue);
    OptimalBreaker kp;
    assert(kp.breakLines(p, 50).error.kind == LayoutErrorKind.outOfRange);
}

// An overfull line the breaker sets at its natural width (no break fits it
// even fully shrunk) is painted at that width: paint shrinks no space past
// what the breaker's glue allows. LB14 keeps "( aaaa" whole, 30 px, which
// cannot shrink into 28 px or 25 px by a third of its 5 px space.
@("text_layout.justify.breakLines.overfullPaintedNatural")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "( aaaa bbbb", f).hasValue);
    OptimalBreaker kp;
    foreach (w; [28, 25])
    {
        const lines = kp.breakLines(p, w).value;
        assert(lines.length == 2 && lineText(p, lines[0].range) == "( aaaa");
        assert(lines[0].overfull && !lines[0].range.forced && lines[0].range.width == 30);
        float[2] xs;
        size_t n;
        const painted = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, lines[0].range, PaintOptions(w));
        assert(n == 2 && xs == [0f, 10] && painted == 30);
    }
}

// Paint stretches a line's spaces as the solver did: each by its share of
// their stretchability, so a narrow space stretches less than a wide one.
@("text_layout.justify.breakLines.paintStretchesAsSolved")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : InlineItem, prepareInline;
    TextEngine e;
    Font f, big;
    fixedSetup(e, f); // 5 px per scalar
    fixedSetup(e, big, 20); // 10 px per scalar
    Prepared p;
    InlineItem[2] items = [InlineItem.of("a ", f), InlineItem.of("b c dd", big)];
    assert(prepareInline(e, p, items[]).hasValue);
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 47.5f).value;
    assert(lines.length == 2 && lineText(p, lines[0].range) == "a b c");
    // 40 px of content stretched by 7.5 px: the 5 px space by 2.5, the 10 px one by 5.
    assert(lines[0].ratio > 0.999f && lines[0].ratio < 1.001f);
    float[3] xs;
    size_t n;
    const w = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, lines[0].range, PaintOptions(47.5f));
    assert(n == 3 && xs[0] == 0 && xs[1] == 12.5f && xs[2] == 37.5f && w == 47.5f);
}

// A paragraph separator ends its line, takes no room and shows nothing, in
// optimal layout as in greedy.
@("text_layout.justify.breakLines.separatorTakesNoWidth")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    OptimalBreaker kp;
    foreach (text; ["aa\u2029bb", "aa\u2028bb", "aa\u0085bb", "aa\vbb"])
    {
        assert(prepare(e, p, text, f).hasValue, text);
        const lines = kp.breakLines(p, 10).value;
        assert(lines.length == 2, text);
        foreach (i, ref l; lines)
        {
            assert(lineText(p, l.range) == (i ? "bb" : "aa") && l.range.width == 10, text);
            assert(l.range.forced && !l.overfull, text);
        }
    }
}

// Padding is charged by the first segment a line shows, not by an invisible
// one it starts on: a line starting on a padded item's soft hyphen, whose
// break the line before did not take, pays nothing for that item.
@("text_layout.justify.breakLines.paddingSkipsInvisibleStart")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : InlineItem, prepareInline;
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[2] items = [InlineItem.of("a ­", f, false, 10), InlineItem.of("bb", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    OptimalBreaker kp;
    float[2] widths = [15, 10];
    const lines = kp.breakLines(p, widths[]).value;
    assert(lines.length == 2 && !lines[0].overfull && !lines[1].overfull);
    assert(lineText(p, lines[0].range) == "a" && lines[0].range.width == 15);
    assert(lines[1].range.width == 10);
    assert(lineText(p, lines[1].range) == "\u00ADbb"); // from the soft hyphen, as greedy layout starts it
    assert(lineRuns!((LineRun r) {})(p, lines[1].range) == 10);
}

// One width per output line, across forced breaks: a separator ends a
// paragraph-like run for scoring (its last line ragged, its demerits reset),
// but the line after it takes the next width, as greedy layout's lines do.
@("text_layout.justify.breakLines.widthsCountEveryLine")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    OptimalBreaker kp;
    assert(prepare(e, p, "a\u2029bb", f).hasValue);
    float[2] widths = [5, 10];
    const lines = kp.breakLines(p, widths[]).value;
    assert(lines.length == 2);
    assert(lineText(p, lines[0].range) == "a" && lines[0].range.forced && !lines[0].overfull);
    assert(lineText(p, lines[1].range) == "bb" && !lines[1].overfull);
    // The schedule runs on past the break: the third line takes the third width.
    assert(prepare(e, p, "a\u2029bb cc", f).hasValue);
    float[3] wide = [5, 10, 10];
    const more = kp.breakLines(p, wide[]).value;
    assert(more.length == 3 && !more[1].overfull && !more[2].overfull);
    assert(lineText(p, more[1].range) == "bb" && lineText(p, more[2].range) == "cc");
    float[3] narrowLast = [5, 10, 5];
    const narrow = kp.breakLines(p, narrowLast[]).value;
    assert(narrow.length == 3 && narrow[2].overfull);
}

// No line shows only a hyphen, and none shows nothing short of a forced
// break: a soft hyphen, zero-width space or collapsible space before a
// line's first visible segment is no place to end it. A word too wide
// after one is set overfull on its own line.
@("text_layout.justify.breakLines.noLineOfNothing")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar and hyphen
    Prepared p;
    OptimalBreaker kp;
    static bool check(ref const Prepared p, const(OptimalLine)[] lines, size_t count)
    {
        foreach (ref l; lines)
            if (!lineText(p, l.range).length && !(l.range.forced && !l.range.hyphenated))
                return false;
        return lines.length == count;
    }
    assert(prepare(e, p, "aa \u00ADbbbb", f).hasValue);
    auto lines = kp.breakLines(p, 10).value;
    assert(check(p, lines, 2));
    assert(lineText(p, lines[1].range) == "\u00ADbbbb" && lines[1].overfull);
    assert(prepare(e, p, "\u00ADbbbb", f).hasValue);
    assert(check(p, kp.breakLines(p, 10).value, 1));
    // At widths that would set the lone hyphen within tolerance.
    assert(prepare(e, p, "aa \u00ADbb", f).hasValue);
    float[3] widths = [10, 5, 10];
    assert(check(p, kp.breakLines(p, widths[]).value, 2));
    assert(prepare(e, p, "a\u2029 b", f).hasValue);
    float[3] zero = [5, 0, 5];
    assert(check(p, kp.breakLines(p, zero[]).value, 2));
    assert(prepare(e, p, "\u200Bbbbb", f).hasValue);
    assert(check(p, kp.breakLines(p, 10).value, 1));
    // A forced break still ends an empty line.
    assert(prepare(e, p, "a\u2029\u2029b", f).hasValue);
    assert(check(p, kp.breakLines(p, 10).value, 3));
}

// U+3000 at a line's end hangs as it does in `nextLine`: the ideograph
// before it stays on the line, which is as wide as what it shows.
@("text_layout.justify.breakLines.ideographicSpaceHangs")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 10 px an ideograph, U+3000 too
    Prepared p;
    OptimalBreaker kp;
    assert(prepare(e, p, "\u4e2d\u4e2d\u3000\u4e2d\u4e2d", f).hasValue);
    const lines = kp.breakLines(p, 20).value;
    assert(lines.length == 2 && !lines[0].overfull && lines[0].range.width == 20);
    assert(lineText(p, lines[0].range) == "\u4e2d\u4e2d" && lines[1].range.width == 20);
}

// U+3000 hangs; the padding of an item it opens does not: a line ending at
// the separator counts the padding, and the space before it, as `nextLine`
// does.
@("text_layout.justify.breakLines.hangingSeparatorPadding")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : InlineItem, prepareInline;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, 10 px U+3000
    Prepared p;
    OptimalBreaker kp;
    InlineItem[2] items = [InlineItem.of("a b ", f), InlineItem.of("\u3000cd", f, false, 20)];
    assert(prepareInline(e, p, items[]).hasValue);
    // At 42, "cd" does not fit after the padding and the separator: the
    // first line ends at the separator, 20 px of text and space and 20 of
    // padding.
    const lines = kp.breakLines(p, 42).value;
    LineRange greedy;
    assert(nextLine(p, 42, Cursor.init, greedy) && greedy.width == 40);
    assert(lines.length == 2 && lines[0].range.end == greedy.end && lines[0].range.width == 40);
    // The next line starts inside the item: its padding again, and "cd".
    assert(lines[1].range.width == 30);
}

// A line that starts inside a padded item (here after a forced break) and
// shows only a hanging separator of it: the separator opens the item's
// padding on that line, so the padding counts and so does the space before
// it, as in `nextLine` and `lineRuns`. (The property tests' case.)
@("text_layout.justify.breakLines.hangingSeparatorPaddingAfterForcedBreak")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : InlineItem, prepareInline;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, spaces too
    Prepared p;
    OptimalBreaker kp;
    InlineItem[1] items = [InlineItem.of("i\u000B­ 　", f, false, 7.5)];
    assert(prepareInline(e, p, items[]).hasValue);
    const lines = kp.breakLines(p, 0).value;
    assert(lines.length == 2);
    LineRange greedy;
    assert(nextLine(p, 0, lines[1].range.start, greedy) && greedy.end == lines[1].range.end);
    assert(greedy.width == 12.5);
    assert(lineRuns!((LineRun r) {})(p, lines[1].range) == 12.5);
    assert(lines[1].range.width == 12.5);
}

// A segment of hidden scalars (a bidi control) shows nothing, though it
// advances: no line ends after it alone. (The property tests' case: the
// first line was the U+2069 alone.)
@("text_layout.justify.breakLines.noLineOfHiddenScalars")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, U+2069 too
    Prepared p;
    OptimalBreaker kp;
    assert(prepare(e, p, "\u2069\u2014i\u05E9\u05D1\u05DC", f).hasValue);
    assert(p.flags[0] & SegmentFlag.hidden);
    foreach (w; [5.0f, 10, 15, 20, 25.9213f])
        foreach (ref l; kp.breakLines(p, w).value)
            assert(l.range.forced || lineText(p, l.range) != "\u2069");
}
