/**
The Justification Comparison demo's model (pretext
`pages/demos/justification-comparison.model.ts` and `.data.ts`): its
paragraphs, the patterns it hyphenates them by, three ways to break a
paragraph and the spacing metrics the columns compare.

$(UL
    $(LI greedy: `nextLine`, line by line, as a browser does;)
    $(LI Knuth–Plass: `sparkles:text-layout`'s `OptimalBreaker` (TeX's
    demerits on base's exact solver);)
    $(LI pretext's own dynamic programme (`model.ts:261-381`): candidates
    after spaces and soft hyphens, a cubic badness with river and tight-space
    penalties.)
)
Lines carry what the painter and the metrics need: word width, inner space
count, natural width, and the spacing pretext's canvas columns display
(`model.ts:519-535`).
*/
module pages.justification_model;

import std.algorithm : max, min;
import std.math : abs, round;

import sparkles.text_layout;
import sparkles.text_layout.language_compiler : compileHyphenation, parseTexPatterns;

// ---- Data (pretext justification-comparison.data.ts, MIT, Cheng Lou) ----

/// The four paragraphs.
immutable string[4] paragraphs = [
    `The relationship between typographic colour and reading comfort has been studied extensively since the early twentieth century. When lines of justified text contain excessive inter-word spacing, the eye perceives pale horizontal streaks — "rivers" — that cut vertically through the paragraph, disrupting the smooth lateral scanning motion that skilled readers depend upon. These rivers are not merely an aesthetic blemish; they constitute a measurable impediment to reading speed and comprehension.`,
    `Traditional typesetting systems addressed this problem through a combination of techniques: hyphenation dictionaries that permitted words to break at syllable boundaries, letterspacing adjustments that distributed small amounts of additional space between individual characters, and — most significantly — global optimization algorithms that evaluated thousands of possible line-break combinations to find the arrangement minimizing total spacing deviation across the entire paragraph.`,
    `The Knuth-Plass algorithm, developed by Donald Knuth and Michael Plass for the TeX typesetting system in 1981, remains the gold standard for paragraph optimization. Rather than greedily filling each line from left to right, the algorithm constructs a graph of all feasible breakpoints and finds the shortest path — the combination of breaks that produces the most uniform spacing throughout. Even a simplified implementation produces dramatically better results than the greedy approach used by web browsers and most word processors.`,
    `Modern CSS justification operates on a strictly greedy, line-by-line basis: the browser fills each line with as many words as will fit, then distributes the remaining space uniformly between words. This approach requires no lookahead and executes quickly, but it produces wildly inconsistent spacing — particularly in narrow columns where a single long word can force enormous gaps across the preceding line. The result: rivers of white space that would have horrified any compositor working with metal type.`,
];

/// Type: 15 px serif on a 24 px line, 12 px padding, paragraphs 0.6 lines apart.
enum float fontSize = 15, lineHeight = 24, pad = 12, paraGap = lineHeight * 0.6f;

/// The narrowest column the page lays out: two ems inside its padding. A
/// window narrower than that overflows sideways rather than hand the
/// breakers a width with no room in it.
enum float minColumnWidth = pad * 2 + fontSize * 2;

/// The column at slider value `slider` on a page `pageWidth` wide: never
/// wider than the page (CSS's `max-width: 100%`), never narrower than `minColumnWidth`.
float columnWidth(double slider, double pageWidth) @safe pure nothrow @nogc
    => cast(float) max(minColumnWidth, min(slider, pageWidth));

// ---- Hyphenation ----

/**
American English's patterns opened in `engine`: `assets/hyph-en-us.tex`
(Liang's and Kuiken's, as TeX uses them), compiled once a thread, where
pretext's demo has a table of a hundred words and some affixes
(`model.ts:160-209`). A paragraph names them in `PrepareOptions.hyphenation`.
*/
HyphenationId englishHyphenation(ref TextEngine engine)
{
    static const(ubyte)[] compiled; // which the engine borrows
    if (!compiled.length)
        compiled = compileHyphenation(parseTexPatterns(import("hyph-en-us.tex"),
            "permissive, stated in hyph-en-us.tex"));
    return engine.openHyphenation(compiled, HyphenationMinima(2, 3)).value;
}

// ---- Lines ----

/// How a line's spaces are displayed (model.ts:519-535).
enum Spacing : ubyte { ragged, overflow, justified }

/// One line, measured as the model sees it.
struct ModelLine
{
    LineRange range;
    /// Text advances (a break's hyphen included), inner spaces, and both.
    float wordWidth = 0;
    int spaceCount;
    float naturalWidth = 0;
    float maxWidth = 0;
    /// The paragraph's last line.
    bool paragraphEnd;
    /// Display.
    Spacing spacing;
    /// The justified space width, for `Spacing.justified`.
    float spaceWidth = 0;
    bool river;
    /// From the Knuth–Plass breaker: ratio, badness and demerits (NaN elsewhere).
    float ratio = float.nan, badness = float.nan;
    double demerits = double.nan;
}

private enum float shortLineRatio = 0.6f, riverThreshold = 1.5f, infeasibleSpaceRatio = 0.4f,
    overflowSpaceRatio = 0.2f, tightSpaceRatio = 0.65f;

/// Measures `range` of `p`: word width, inner spaces and natural width.
ModelLine measureLine(ref const Prepared p, in LineRange range, float maxWidth)
{
    ModelLine l;
    l.range = range;
    l.maxWidth = maxWidth;
    l.paragraphEnd = range.end.segment >= p.length;
    // Trailing spaces hang: the line's spaces end at its last text.
    size_t lastText = size_t.max;
    const endSeg = range.end.cluster ? range.end.segment + 1 : range.end.segment;
    foreach (s; range.start.segment .. endSeg)
        if (p.kinds[s] != SegmentKind.space && p.kinds[s] != SegmentKind.softHyphen)
            lastText = s;
    float spaces = 0;
    foreach (s; range.start.segment .. endSeg)
    {
        final switch (p.kinds[s])
        {
        case SegmentKind.space:
            if (lastText != size_t.max && s < lastText)
            {
                ++l.spaceCount;
                spaces += p.widths[s];
            }
            break;
        case SegmentKind.text:
        case SegmentKind.box:
            const c0 = s == range.start.segment ? range.start.cluster : 0;
            const c1 = s == range.end.segment ? range.end.cluster : p.clusterCount(s);
            l.wordWidth += p.clusterPrefix(s, c1) - p.clusterPrefix(s, c0);
            break;
        case SegmentKind.softHyphen:
        case SegmentKind.zeroWidthBreak:
        case SegmentKind.preservedSpace:
        case SegmentKind.tab:
        case SegmentKind.hardBreak:
            break;
        }
    }
    if (range.hyphenated)
        l.wordWidth += p.itemInfo[0].hyphenWidth;
    l.naturalWidth = l.wordWidth + spaces;
    return l;
}

/// Sets `l`'s display spacing as pretext's canvas columns do (model.ts:519-535).
void setDisplaySpacing(ref ModelLine l, float normalSpace)
{
    l.spacing = displaySpacing(l.wordWidth, l.spaceCount, l.naturalWidth, l.maxWidth, l.paragraphEnd, normalSpace,
        l.spaceWidth);
    l.river = l.spacing == Spacing.justified && l.spaceWidth > normalSpace * riverThreshold;
}

/// ditto
Spacing displaySpacing(float wordWidth, int spaceCount, float naturalWidth, float maxWidth, bool paragraphEnd,
    float normalSpace, out float spaceWidth)
{
    if (paragraphEnd || spaceCount <= 0 || naturalWidth < maxWidth * shortLineRatio)
        return naturalWidth <= maxWidth ? Spacing.ragged : Spacing.overflow;
    const raw = (maxWidth - wordWidth) / spaceCount;
    if (raw < normalSpace * overflowSpaceRatio)
        return Spacing.overflow;
    spaceWidth = raw;
    return Spacing.justified;
}

/// The colour of a river mark (model.ts:150-158): straight RGBA, or alpha 0 for none.
float[4] riverIndicator(float spaceWidth, float normalSpace)
{
    if (spaceWidth <= normalSpace * riverThreshold)
        return [0, 0, 0, 0];
    const t = spaceWidth / normalSpace - riverThreshold;
    const intensity = t / riverThreshold < 1 ? t / riverThreshold : 1;
    return [round(220 + intensity * 35) / 255, round(180 - intensity * 80) / 255, round(180 - intensity * 80) / 255,
        0.25f + intensity * 0.35f];
}

/// Greedy lines (`nextLine`), as a browser fills them.
ModelLine[] layoutGreedy(ref const Prepared p, float maxWidth, float normalSpace)
{
    ModelLine[] lines;
    LineRange range;
    for (Cursor at; nextLine(p, maxWidth, at, range); at = range.end)
    {
        auto l = measureLine(p, range, maxWidth);
        setDisplaySpacing(l, normalSpace);
        lines ~= l;
    }
    return lines;
}

/**
Knuth–Plass lines from `sparkles:text-layout`'s `OptimalBreaker`; greedy
lines where the breaker refuses the request (a width with no room in it).
*/
ModelLine[] layoutKnuthPlass(ref OptimalBreaker breaker, ref const Prepared p, float maxWidth, float normalSpace,
    in JustifyOptions options = JustifyOptions.init)
{
    const r = breaker.breakLines(p, maxWidth, options);
    if (!r.hasValue)
        return layoutGreedy(p, maxWidth, normalSpace);
    ModelLine[] lines;
    foreach (ref o; r.value)
    {
        auto l = measureLine(p, o.range, maxWidth);
        l.ratio = o.ratio;
        l.badness = o.badness;
        l.demerits = o.demerits;
        setDisplaySpacing(l, normalSpace);
        lines ~= l;
    }
    return lines;
}

// ---- Pretext's dynamic programme (model.ts:228-381) ----

private enum CandidateKind : ubyte { start, space, softHyphen, end }

private struct Candidate
{
    uint segment;
    CandidateKind kind;
    float wordWidthBefore = 0;
    int spacesBefore;
}

/**
Pretext's optimal lines: its candidates, badness and DP, over `p`. Where no
path of fitting lines exists (a word wider than the column), greedy lines,
which let the word overflow.
*/
ModelLine[] layoutPretextOptimal(ref const Prepared p, float maxWidth, float normalSpace)
{
    if (!p.length)
        return null;
    const hyphenWidth = p.itemInfo[0].hyphenWidth;
    // model.ts:228-246
    Candidate[] cands;
    float wordWidth = 0;
    int spaces;
    void push(size_t s, CandidateKind k) { cands ~= Candidate(cast(uint) s, k, wordWidth, spaces); }
    push(0, CandidateKind.start);
    const n = p.length;
    foreach (i; 0 .. n)
    {
        const k = p.kinds[i];
        if (k == SegmentKind.softHyphen)
        {
            if (i + 1 < n)
                push(i + 1, CandidateKind.softHyphen);
        }
        else if (k == SegmentKind.space)
        {
            ++spaces;
            if (i + 1 < n)
                push(i + 1, CandidateKind.space);
        }
        else
            wordWidth += p.widths[i];
    }
    push(n, CandidateKind.end);

    // model.ts:248-299
    const count = cands.length;
    auto dp = new double[](count);
    auto prev = new ptrdiff_t[](count);
    dp[] = double.infinity;
    prev[] = -1;
    dp[0] = 0;
    foreach (to; 1 .. count)
    {
        const last = cands[to].kind == CandidateKind.end;
        for (ptrdiff_t from = to - 1; from >= 0; --from)
        {
            const s = statsBetween(cands[from], cands[to], hyphenWidth, normalSpace);
            const minimumSpace = normalSpace * (last ? 1 : infeasibleSpaceRatio);
            if (s.wordWidth + s.spaceCount * minimumSpace > maxWidth)
                break;
            if (dp[from] == double.infinity)
                continue;
            const total = dp[from] + lineBadness(s, maxWidth, normalSpace, last);
            if (total < dp[to])
            {
                dp[to] = total;
                prev[to] = from;
            }
        }
    }
    if (dp[count - 1] == double.infinity)
        return layoutGreedy(p, maxWidth, normalSpace);
    size_t[] breaks;
    for (size_t at = count - 1; at > 0;)
    {
        assert(prev[at] >= 0, "a finite cost has a path");
        breaks = at ~ breaks;
        at = cast(size_t) prev[at];
    }
    ModelLine[] lines;
    size_t from;
    foreach (to; breaks)
    {
        const a = cands[from], b = cands[to];
        LineRange range;
        range.start = Cursor(a.segment, 0);
        range.end = Cursor(b.segment, 0);
        range.hyphenated = b.kind == CandidateKind.softHyphen;
        range.forced = b.kind == CandidateKind.end;
        auto l = measureLine(p, range, maxWidth);
        l.range.width = l.naturalWidth;
        setDisplaySpacing(l, normalSpace);
        lines ~= l;
        from = to;
    }
    return lines;
}

private struct DpStats
{
    float wordWidth = 0;
    int spaceCount;
    float naturalWidth = 0;
    bool hyphen;
}

// model.ts:301-315
private DpStats statsBetween(in Candidate from, in Candidate to, float hyphenWidth, float normalSpace)
{
    DpStats s;
    s.hyphen = to.kind == CandidateKind.softHyphen;
    s.wordWidth = to.wordWidthBefore - from.wordWidthBefore + (s.hyphen ? hyphenWidth : 0);
    s.spaceCount = to.spacesBefore - from.spacesBefore - (to.kind == CandidateKind.space ? 1 : 0);
    s.naturalWidth = s.wordWidth + s.spaceCount * normalSpace;
    return s;
}

// model.ts:317-353
private double lineBadness(in DpStats s, float maxWidth, float normalSpace, bool last)
{
    float justified;
    const spacing = displaySpacing(s.wordWidth, s.spaceCount, s.naturalWidth, maxWidth, last, normalSpace,
        justified);
    if (spacing == Spacing.overflow)
        return double.infinity;
    if (spacing == Spacing.ragged)
    {
        if (last)
            return 0;
        const slack = maxWidth - s.naturalWidth;
        return slack * slack * 10;
    }
    if (justified < normalSpace * infeasibleSpaceRatio)
        return double.infinity;
    const ratio = (justified - normalSpace) / normalSpace;
    const a = abs(ratio);
    const badness = a * a * a * 1000;
    const riverExcess = justified / normalSpace - riverThreshold;
    const river = riverExcess > 0 ? 5000 + riverExcess * riverExcess * 10_000 : 0;
    const tight = normalSpace * tightSpaceRatio;
    const tightPenalty = justified < tight ? 3000 + (tight - justified) * (tight - justified) * 10_000 : 0;
    return badness + river + tightPenalty + (s.hyphen ? 50 : 0);
}

// ---- Metrics (model.ts:428-466) ----

/// What a column's metrics panel shows.
struct Metrics
{
    double avgDeviation = 0, maxDeviation = 0;
    size_t riverCount, lineCount;
    /// Total Knuth–Plass demerits, where the column has them (NaN elsewhere).
    double demerits = double.nan;
}

/// Spacing deviation from the normal space over every justified-able line.
Metrics computeMetrics(const(ModelLine[])[] paras, float normalSpace)
{
    Metrics m;
    double total = 0;
    size_t counted;
    foreach (para; paras)
    {
        m.lineCount += para.length;
        foreach (ref l; para)
        {
            if (!(l.demerits != l.demerits))
                m.demerits = (m.demerits == m.demerits ? m.demerits : 0) + l.demerits;
            if (l.paragraphEnd || l.spaceCount <= 0)
                continue;
            const space = (l.maxWidth - l.wordWidth) / l.spaceCount;
            const deviation = abs(space - normalSpace) / normalSpace;
            total += deviation;
            if (deviation > m.maxDeviation)
                m.maxDeviation = deviation;
            ++counted;
            if (space > normalSpace * riverThreshold)
                ++m.riverCount;
        }
    }
    m.avgDeviation = counted ? total / counted : 0;
    return m;
}

/// The metrics panel's grade of a deviation: 0 good, 1 ok, 2 bad (ui.ts:290-294).
int quality(double deviation) => deviation < 0.15 ? 0 : deviation < 0.35 ? 1 : 2;

// ---- The test (model.test.ts) ----

version (unittest)
{
    import std.format : format;
    import std.process : environment;
    import std.file : exists, read;
    import std.path : buildPath;

    // The bytes a line paints; its hyphen is not in them.
    private string painted(ref const Prepared p, in LineRange range) => lineText(p, range).idup;

    // model.test.ts: at every other column width the slider offers, the optimal
    // columns never paint a line wider than the column, and every column keeps
    // the source text in order.
    private string[] checkEveryWidth(ref TextEngine e, Font font)
    {
        Prepared[4] plain, hyph;
        foreach (i, text; paragraphs)
        {
            assert(prepare(e, plain[i], text, font).hasValue);
            assert(prepare(e, hyph[i], text, font, PrepareOptions(hyphenation: englishHyphenation(e))).hasValue);
        }
        const normal = e.width(font, " ");
        OptimalBreaker kp;
        string[] failures;
        for (int colWidth = 200; colWidth <= 600; colWidth += 2)
        {
            const inner = colWidth - pad * 2;
            foreach (i, source; paragraphs)
            {
                static immutable names = ["greedy", "hyphen", "knuth-plass", "pretext-dp"];
                ModelLine[][4] cols = [layoutGreedy(plain[i], inner, normal), layoutGreedy(hyph[i], inner, normal),
                    layoutKnuthPlass(kp, hyph[i], inner, normal), layoutPretextOptimal(hyph[i], inner, normal)];
                foreach (c, lines; cols)
                {
                    auto p = c ? &hyph[i] : &plain[i];
                    size_t offset;
                    foreach (ref l; lines)
                    {
                        const justify = l.spacing == Spacing.justified ? inner : float.nan;
                        // The model decided the line is justified: its spaces
                        // may shrink as far as it allows (see paintLine).
                        const w = lineRuns!((LineRun r) {})(*p, l.range, PaintOptions(justify: justify,
                            spaceShrink: 1));
                        if (c >= 2 && w > inner + 0.01f)
                            failures ~= format!"%s %spx: %s past %s: %s"(names[c], colWidth, w, inner,
                                painted(*p, l.range));
                        const text = painted(*p, l.range);
                        if (offset + text.length > source.length || source[offset .. offset + text.length] != text)
                            failures ~= format!"%s %spx: paragraph %s at %s paints %s"(names[c], colWidth, i, offset,
                                text);
                        offset += text.length;
                        while (offset < source.length && source[offset] == ' ')
                            ++offset;
                    }
                    if (offset != source.length)
                        failures ~= format!"%s %spx: paragraph %s ends at %s of %s"(names[c], colWidth, i, offset,
                            source.length);
                }
            }
        }
        return failures;
    }
}

@("justification.englishHyphenation")
@system unittest
{
    TextEngine e;
    const font = Font(FontStack(e.fixedFace(500).value), fontSize);
    const id = englishHyphenation(e);
    assert(e.hyphenation(id).language == "en-us" && englishHyphenation(e) == id);
    // Where `text`'s words may take a hyphen, as `-`; its bytes are its own.
    string parted(string text)
    {
        Prepared p;
        assert(prepare(e, p, text, font, PrepareOptions(hyphenation: id)).hasValue && p.text == text);
        string s;
        foreach (i; 0 .. p.length)
            s ~= p.kinds[i] == SegmentKind.softHyphen ? "-" : p.segmentText(i);
        return s;
    }
    assert(parted("reading speed and comprehension.") == "read-ing speed and com-pre-hen-sion.");
    assert(parted("The relationship") == "The re-la-tion-ship");
    assert(parted("Knuth-Plass, Michael, TeX") == "Knuth-Plass, Michael, TeX");
    // Not in pretext's table, where an affix alone was cut: "garden-ing".
    assert(parted("gardening") == "gar-den-ing");
    assert(parted("voilà Ångström") == "voilà Ångström");
}

@("justification.metrics")
@system unittest
{
    ModelLine a = { wordWidth: 80, spaceCount: 4, maxWidth: 100 };     // 5 px spaces against 4: 25 %
    ModelLine b = { wordWidth: 70, spaceCount: 4, maxWidth: 100 };     // 7.5 px: 87.5 %, a river
    ModelLine last = { wordWidth: 10, spaceCount: 1, maxWidth: 100, paragraphEnd: true };
    const ModelLine[][1] paras = [[a, b, last]];
    const m = computeMetrics(paras[], 4);
    assert(m.lineCount == 3 && m.riverCount == 1);
    assert(abs(m.avgDeviation - 0.5625) < 1e-9 && abs(m.maxDeviation - 0.875) < 1e-9);
    assert(quality(0.1) == 0 && quality(0.2) == 1 && quality(0.5) == 2);
    assert(riverIndicator(6, 4)[3] == 0 && riverIndicator(12, 4)[3] > 0.59f);
}

@("justification.narrow.fallsBack")
@system unittest
{
    // A 60 px window: the page's width less its padding leaves -12 px.
    const colWidth = columnWidth(220, 60 - 48);
    assert(colWidth == minColumnWidth && colWidth - pad * 2 > 0);

    TextEngine e;
    const id = e.fixedFace(500).value; // 7.5 px per scalar
    Prepared p;
    assert(prepare(e, p, paragraphs[0], Font(FontStack(id), fontSize),
        PrepareOptions(hyphenation: englishHyphenation(e))).hasValue);
    const normal = e.width(Font(FontStack(id), fontSize), " ");
    OptimalBreaker kp;
    static bool sameRanges(const ModelLine[] a, const ModelLine[] b)
    {
        if (a.length != b.length)
            return false;
        foreach (i; 0 .. a.length)
            if (a[i].range.start != b[i].range.start || a[i].range.end != b[i].range.end)
                return false;
        return true;
    }
    // A width the breaker refuses (negative): the greedy lines, not an abort.
    const refused = layoutKnuthPlass(kp, p, -12, normal);
    assert(refused.length && sameRanges(refused, layoutGreedy(p, -12, normal)));
    // Zero it takes, every word overfull on a line of its own.
    assert(layoutKnuthPlass(kp, p, 0, normal).length);
    // 30 px: "Knuth-Plass" and longer words fit no line, so pretext's DP has
    // no path; it falls back to greedy lines too.
    const dp = layoutPretextOptimal(p, 30, normal);
    assert(dp.length && sameRanges(dp, layoutGreedy(p, 30, normal)));
}

@("justification.everyWidth.fixedFace")
@system unittest
{
    TextEngine e;
    const id = e.fixedFace(500).value; // 7.5 px per scalar at 15 px
    const failures = checkEveryWidth(e, Font(FontStack(id), fontSize));
    assert(failures.length == 0, failures.length ? failures[0] : "");
}

@("justification.everyWidth.notoSerif")
@system unittest
{
    import sparkles.test_runner.skip : skipTest;
    const dir = environment.get("SPARKLES_FONTS_PATH", "");
    const path = buildPath(dir, "NotoSerif.ttf");
    if (!dir.length || !exists(path))
        skipTest("no $SPARKLES_FONTS_PATH/NotoSerif.ttf");
    TextEngine e;
    const bytes = cast(immutable(ubyte)[]) read(path);
    const id = e.openFace(bytes, 0).value;
    const failures = checkEveryWidth(e, Font(FontStack(id), fontSize));
    assert(failures.length == 0, failures.length ? failures[0] : "");
}
