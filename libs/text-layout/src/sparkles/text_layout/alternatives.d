/**
Ranked ways to set one paragraph, for a host that weighs them against more
than the paragraph itself: a page that wants a line fewer, a column with two
possible shapes.

$(REF OptimalBreaker.alternatives, sparkles,text_layout,justify) answers an
$(LREF AlternativeRequest) with an $(LREF AlternativeList): the cheapest ways
by the breaker's own demerits, each with the numbers a host chooses by. To
take one, commit its lines to a $(REF Composition, sparkles,text_layout,fragments).
*/
module sparkles.text_layout.alternatives;

import sparkles.text_layout.justify : JustifyOptions, OptimalLine;

/// One width schedule to try: a width per line, the last repeating.
struct GeometryAlternative
{
    /// The widths, in pixels.
    const(float)[] widths;
    /// The host's name for this geometry, reported back with each way set in it.
    ulong revision;
}

/// What to look for.
struct AlternativeRequest
{
    /// The width schedules to choose among.
    const(GeometryAlternative)[] geometries;
    /// The most ways to report.
    size_t count = 4;
    /// Fail with `tooManyAlternatives` rather than leave a way out.
    bool exhaustive;
    /// Bounds on the lines (of each part a forced break ends).
    size_t minimumLines = 1, maximumLines = size_t.max;
    /// A line's height, for the block extents reported.
    float lineHeight = 0;
    /// The breaker's costs, which rank the ways.
    JustifyOptions cost;
    /// Where the search gives up (`searchBudget`). A state is a few hundred
    /// bytes, held while the breaker lives.
    size_t maximumStates = 1 << 16;
}

/// One way to set the paragraph.
struct LayoutAlternative
{
    /// Its lines: where each breaks, whether at a hyphen, how it is adjusted.
    const(OptimalLine)[] lines;
    /// Which of the request's geometries it is set in, and that one's revision.
    size_t geometry;
    /// ditto
    ulong geometryRevision;
    /// Its total demerits.
    double demerits = 0;
    /// Its lines' heights together.
    float blockExtent = 0;
    /// The adjustment ratios' extremes, over the lines.
    float tightest = 0, loosest = 0;
    /// Its worst line's badness.
    float worstBadness = 0;
    /// Lines wider than their width, and lines ending in a hyphen.
    size_t overfullLines, hyphenatedLines;

    package static LayoutAlternative summarize(return scope const(OptimalLine)[] lines, double demerits,
        size_t geometry, ulong revision, float lineHeight) @safe pure nothrow @nogc
    {
        LayoutAlternative a = {lines: lines, geometry: geometry, geometryRevision: revision,
            demerits: demerits, blockExtent: lines.length * lineHeight};
        foreach (ref const l; lines)
        {
            a.tightest = l.ratio < a.tightest ? l.ratio : a.tightest;
            a.loosest = l.ratio > a.loosest ? l.ratio : a.loosest;
            a.worstBadness = l.badness > a.worstBadness ? l.badness : a.worstBadness;
            a.overfullLines += l.overfull;
            a.hyphenatedLines += l.range.hyphenated;
        }
        return a;
    }
}

/// The ways found, best first: fewest overfull lines, then least demerits.
struct AlternativeList
{
    /// The ways. They borrow the breaker's storage.
    const(LayoutAlternative)[] items;
    /// Every way the pass admits is listed.
    bool exhaustive;
    /// Some way is not.
    bool moreAlternatives;
    /// The tolerance pass they were ranked in (`OptimalStats.passes`).
    uint passes;
    /// The paragraph's `Prepared.revision`.
    ulong paragraph;
    /// The costs' identity (`costPolicy`).
    ulong policy;
}

/// The identity of a set of costs: equal options, equal identity.
ulong costPolicy(in JustifyOptions o) @safe pure nothrow @nogc
{
    ulong h = 0xcbf2_9ce4_8422_2325;
    void mix(ulong v) { h = (h ^ v) * 0x100_0000_01b3; h ^= h >> 29; }
    static ulong bits(float f) @trusted => *cast(const(uint)*) &f;
    mix(bits(o.spaceStretch));
    mix(bits(o.spaceShrink));
    mix(bits(o.tolerance));
    mix(cast(uint) o.hyphenPenalty);
    mix(o.linePenalty);
    mix(o.adjacentDemerits);
    mix(o.doubleHyphenDemerits);
    mix(o.finalHyphenDemerits);
    return h;
}

/// A paragraph set a line longer than its optimum, to fill a page.
@("text_layout.alternatives.lineCounts")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.font : fixedSetup, Font, TextEngine;
    import sparkles.text_layout.justify : OptimalBreaker;
    import sparkles.text_layout.prepare : prepare, Prepared;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px a scalar
    Prepared p;
    assert(prepare(e, p, "aa bb cc dd ee ff gg hh", f).hasValue);
    OptimalBreaker kp;
    const optimum = kp.breakLines(p, 60).value.length;
    const float[1] widths = [60];
    const GeometryAlternative[1] geometry = [GeometryAlternative(widths[], 7)];
    AlternativeRequest request = {count: 2, minimumLines: optimum + 1, maximumLines: optimum + 1, lineHeight: 12};
    () @trusted { request.geometries = geometry[]; }();
    const longer = kp.alternatives(p, request).value;
    assert(longer.items.length && longer.items[0].lines.length == optimum + 1);
    assert(longer.items[0].geometryRevision == 7 && longer.items[0].blockExtent == 12 * (optimum + 1));
    assert(longer.paragraph == p.revision && longer.policy == costPolicy(JustifyOptions.init));
}

@("text_layout.alternatives.costPolicy")
@safe pure nothrow @nogc unittest
{
    assert(costPolicy(JustifyOptions.init) == costPolicy(JustifyOptions.init));
    assert(costPolicy(JustifyOptions.init) != costPolicy(JustifyOptions(hyphenPenalty: 51)));
}
