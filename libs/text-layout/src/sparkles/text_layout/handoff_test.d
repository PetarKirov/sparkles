/**
What a page host and an exporter rely on, exercised end to end: ranked
alternatives against a separate enumeration, fragments cut and joined again,
geometry settled in bounded rounds, and a line's text read back from its
glyphs (testing.md F1–F5).
*/
module sparkles.text_layout.handoff_test;

version (unittest):

import std.algorithm : canFind, count, equal, filter, joiner, map, min, sort;
import std.array : array;
import std.math : abs, ceil;
import std.range : chain, walkLength;

import sparkles.text_layout;

// ── F1: alternatives ────────────────────────────────────────────────────────

// One way to set words, found by trying every way: where each line ends (in
// words) and the total by TeX's formulas, written out here a second time.
private struct Way
{
    size_t[] ends;
    double demerits;
    size_t geometry;
}

// Words of the given lengths, at 5 px a scalar, spaces of 5 px that stretch by
// 2.5 and shrink by 5/3, lines within `widths` stretched by at most `r`.
private void enumerate(in size_t[] words, in float[] widths, double r, size_t geometry, size_t from,
    size_t[] ends, double total, int previous, ref Way[] found) @safe
{
    if (from == words.length)
    {
        found ~= Way(ends.dup, total, geometry);
        return;
    }
    const width = widths[ends.length < widths.length ? ends.length : $ - 1];
    size_t scalars;
    foreach (to; from + 1 .. words.length + 1)
    {
        scalars += words[to - 1] + (to > from + 1);
        const spaces = to - from - 1;
        const natural = 5.0 * scalars, slack = width - natural;
        const last = to == words.length;
        double ratio = 0;
        if (last)
        {
            if (slack < 0)
                break;
        }
        else if (slack < 0)
        {
            if (!spaces || -slack > spaces * 5.0 / 3 + 1e-9)
                continue;
            ratio = slack / (spaces * 5.0 / 3);
        }
        else if (slack > 0)
        {
            if (!spaces || slack / (spaces * 2.5) > r + 1e-9)
                continue;
            ratio = slack / (spaces * 2.5);
        }
        const badness = min(10_000, ceil(100 * abs(ratio) ^^ 3 - 1e-6));
        const fitness = ratio < -0.5 ? 0 : ratio <= 0.5 ? 1 : ratio <= 1 ? 2 : 3;
        double d = (10 + badness) * (10 + badness);
        if (previous >= 0 && abs(fitness - previous) > 1)
            d += 10_000;
        enumerate(words, widths, r, geometry, to, ends ~ to, total + d, fitness, found);
    }
}

@("text_layout.handoff.F1.alternativesAgainstEnumeration")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    const words = ["The", "fox", "ran", "over", "a", "low", "wall", "and", "on", "to", "the", "old", "mill",
        "by", "the", "sea", "in", "the", "sun"];
    Prepared p;
    import std.array : join;

    const text = words.join(" ");
    assert(prepare(*e, p, text, f).hasValue);

    const float[] narrow = [75], flowed = [60, 60, 90];
    const geometries = [GeometryAlternative(narrow, 11), GeometryAlternative(flowed, 22)];
    AlternativeRequest request = {geometries: geometries, count: 1000, lineHeight: 10};
    request.cost.tolerance = 21_600; // a ratio of 6
    const lengths = words.map!(w => w.length).array;

    Way[] all;
    foreach (g, ref const geometry; geometries)
        enumerate(lengths, geometry.widths, 6, g, 0, null, 0, -1, all);
    // Which word a line ends after, from its cursor.
    size_t[] endsOf(in LayoutAlternative a)
    {
        size_t[] ends;
        foreach (ref const l; a.lines)
            ends ~= text[0 .. p.starts[l.range.end.segment] - (l.range.forced ? 0 : 1)].count(' ') + 1;
        return ends;
    }

    OptimalBreaker kp;
    foreach (lines; 5 .. 7)
    {
        auto expected = all.filter!(w => w.ends.length == lines).array.sort!((a, b) => a.demerits < b.demerits).array;
        // Both geometries have some: 5 and 4 ways in five lines, 26 and 3 in six.
        assert(expected.length == (lines == 5 ? 9 : 29));
        request.minimumLines = request.maximumLines = lines;
        request.count = 1000;
        request.exhaustive = true;
        const every = kp.alternatives(p, request).value;
        assert(every.passes == 1 && every.exhaustive && !every.moreAlternatives);
        assert(every.items.map!(a => a.demerits).equal!((a, b) => abs(a - b) < 0.5)(expected.map!(w => w.demerits)));
        foreach (ref const a; every.items)
        {
            // Each is one of the enumeration's, at its cost, in its geometry.
            const ends = endsOf(a);
            assert(expected.canFind!(w => w.ends == ends && w.geometry == a.geometry
                && abs(w.demerits - a.demerits) < 0.5));
            assert(a.geometryRevision == geometries[a.geometry].revision && a.blockExtent == lines * 10);
        }
        // Both geometries compete, and the best few are the same list's start.
        const costs = every.items.map!(a => a.demerits).array;
        request.exhaustive = false;
        request.count = 2;
        const top = kp.alternatives(p, request).value;
        assert(top.items.map!(a => a.demerits).equal(costs[0 .. 2]) && top.moreAlternatives && !top.exhaustive);

        // Too little room for every way: an error, and the last list stands.
        request.exhaustive = true;
        const failed = kp.alternatives(p, request);
        assert(failed.error.kind == LayoutErrorKind.tooManyAlternatives && failed.error.at > 2);
        assert(top.items.map!(a => a.demerits).equal(costs[0 .. 2]));
    }
}

@("text_layout.handoff.F1.requestsRefused")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    Prepared p;
    assert(prepare(*e, p, "aa bb cc dd ee ff gg hh ii jj kk ll mm nn oo pp qq rr", f).hasValue);
    OptimalBreaker kp;
    const float[] widths = [60];
    AlternativeRequest request = {geometries: [GeometryAlternative(widths)]};
    request.maximumStates = 3;
    assert(kp.alternatives(p, request).error.kind == LayoutErrorKind.searchBudget);
    request.maximumStates = 1 << 16;
    request.count = 0;
    assert(kp.alternatives(p, request).error.kind == LayoutErrorKind.invalidArgument);
    request.count = 1;
    // The cheapest way is the breaker's own optimum.
    const best = kp.alternatives(p, request).value.items[0].demerits;
    OptimalBreaker other;
    cast(void) other.breakLines(p, 60).value;
    assert(best == other.stats.demerits);
    request.geometries = null;
    assert(kp.alternatives(p, request).error.kind == LayoutErrorKind.invalidArgument);
    // No way in twenty lines: an answer, not an error.
    request.geometries = [GeometryAlternative(widths)];
    assert(prepare(*e, p, "aa bb cc dd ee ff", f).hasValue);
    request.minimumLines = request.maximumLines = 20;
    const none = kp.alternatives(p, request).value;
    assert(none.exhaustive && !none.items.length);
    // Asking for far more ways than there are takes the memory of those there are.
    request.minimumLines = 1;
    request.maximumLines = size_t.max;
    request.count = 1 << 16;
    const all = kp.alternatives(p, request).value;
    assert(all.exhaustive && all.items.length && kp.planRoom < 1024);
    // And more ways than the storage starts with are all reported.
    const float[] some = [100], others = [110], more = [120];
    assert(prepare(*e, p, "aa bb cc dd ee ff gg hh ii jj kk ll mm nn oo pp qq rr", f).hasValue);
    request.geometries = [GeometryAlternative(some), GeometryAlternative(others), GeometryAlternative(more)];
    request.maximumLines = 8;
    request.minimumLines = 5;
    const many = kp.alternatives(p, request).value;
    assert(many.exhaustive && many.items.length > 8 && kp.planRoom >= many.items.length);
}

// ── F2: fragments ───────────────────────────────────────────────────────────

// Latin with a soft hyphen, then Hebrew, then Latin again.
private enum mixed = "One para\u00ADgraph אבג דהו זחט יכל and on";

@("text_layout.handoff.F2.fragmentsRejoin")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    Prepared p;
    ParagraphGlyphs glyphs;
    assert(glyphs.prepare(*e, p, mixed, f).hasValue);
    Composition c;
    const float[] widths = [45];
    const count = c.fill(p, widths, 10).value;
    assert(count >= 4 && c.lines[0].hyphenated);

    // Cut everywhere: the parts are the whole, whatever the cuts.
    static struct Drawn { uint at; float x; ubyte level; bool synthetic; }
    Drawn[] draw(in LineRange l)
    {
        Drawn[] d;
        lineClusters!((in LineCluster k) { d ~= Drawn(k.sourceStart, k.x, k.level, k.synthetic); })(p, glyphs, l);
        return d;
    }
    const whole = c.lines.map!(l => draw(l)).array;
    foreach (cut; 0 .. count + 1)
    {
        const a = c.fragment(c.begin, cut).value;
        const b = c.fragment(a.next).value;
        assert(a.lines ~ b.lines == c.lines);
        assert(a.sourceStart == 0 && a.sourceEnd == b.sourceStart && b.sourceEnd == p.text.length);
        assert(a.blockExtent == b.blockStart && a.blockExtent + b.blockExtent == c.blockExtent);
        assert(b.startsParagraph == (cut == 0) && b.endsParagraph);
        assert(chain(a.lines, b.lines).map!(l => draw(l)).array == whole);
    }
    assert(whole.joiner.canFind!(d => d.level == 1) && whole.joiner.canFind!(d => d.synthetic));

    // Mid-line is no boundary; the line's edges are.
    assert(c.tokenAt(Cursor(c.lines[1].start.segment, 1)).error.kind == LayoutErrorKind.notLineBoundary);
    assert(c.tokenAt(c.lines[2].start).value.line == 2 && c.tokenAt(c.lines[1].end).value.line == 2);
    assert(c.tokenAt(c.lines[$ - 1].end).value.line == count);
}

@("text_layout.handoff.F2.staleTokensAndRecomposition")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    Prepared p, q;
    assert(prepare(*e, p, mixed, f).hasValue && prepare(*e, q, mixed, f).hasValue);
    Composition c, other;
    const float[] widths = [45], wide = [80];
    assert(c.fill(p, widths, 10, 1).hasValue && other.fill(q, widths, 10, 1).hasValue);
    const token = c.fragment(c.begin, 1).value.next;
    assert(other.fragment(token).error.kind == LayoutErrorKind.staleToken); // another preparation's
    assert(c.fragment(FragmentToken.init).error.kind == LayoutErrorKind.staleToken);

    // The page after the first line is wider: that line stays, the hyphenated
    // word goes on where it broke, and the Hebrew is still right to left.
    const first = c.lines[0];
    assert(c.recompose(q, token, wide, 2).error.kind == LayoutErrorKind.staleToken);
    assert(c.recompose(p, token, wide, 2).hasValue);
    assert(c.lines[0] == first && c.lines[1].start == first.end && c.lines[1].width > 45);
    assert(lineText(p, c.lines[1])[0 .. 5] == "graph");
    bool rtl;
    lineRuns!((LineRun r) { rtl |= r.rtl; })(p, c.lines[1]);
    assert(rtl && c.geometry == 2);
    // The composition changed, so its old tokens are stale, and the same
    // request gives the same composition.
    assert(c.fragment(token).error.kind == LayoutErrorKind.staleToken);
    const identity = c.identity;
    assert(c.fill(p, widths, 10, 1).hasValue && c.fragment(token).hasValue);
    assert(c.recompose(p, token, wide, 2).hasValue && c.identity == identity);

    // Lines that do not cover the paragraph are not taken.
    OptimalBreaker kp;
    const lines = kp.breakLines(p, 60).value;
    assert(c.take(p, lines[0 .. $ - 1], 10).error.kind == LayoutErrorKind.invalidArgument);
    assert(c.take(p, lines, 10).value == lines.length && c.policy != 0);
    // Nor lines with a word missing between them.
    auto skipping = lines[0 .. $].dup;
    ++skipping[1].range.start.segment;
    assert(c.take(p, skipping, 10).error.kind == LayoutErrorKind.invalidArgument);
    // Lines of another height are another composition.
    const at10 = c.begin;
    assert(c.take(p, lines, 20).hasValue && !c.holds(at10));
}

// ── F3: bounded feedback ────────────────────────────────────────────────────

// A figure 25 px wide sits right below the paragraph's second line, so the
// lines below it are narrower. The first room has no figure.
@("text_layout.handoff.F3.converges")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    Prepared p;
    assert(prepare(*e, p, "aa bb cc dd ee ff gg hh", f).hasValue);
    Composition c;
    const LineSlot[] free = [LineSlot(0, 0, 55)];
    const LineSlot[] around = [LineSlot(0, 0, 55), LineSlot(0, 10, 55), LineSlot(25, 20, 30)];
    // By hand: "aa bb cc dd", "ee ff gg hh" at 55 px; the figure changes no
    // line above it, so the second composition is the last.
    const r = settle(p, c, GeometryRequest(0, 1, free), 10, 5, (ref const Composition made, ref GeometryRequest next) {
        assert(made.lines.length == 2);
        if (made.geometry == 2)
            return false;
        next = GeometryRequest(made.identity, 2, around);
        return true;
    }).value;
    assert(r.status == FeedbackStatus.converged && r.rounds == 2 && r.revision == 2 && c.geometry == 2);
}

// Two rooms that each ask for the other: with the figure there are three
// lines, which push it off the page; without it two, which let it back.
@("text_layout.handoff.F3.oscillates")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    Prepared p;
    assert(prepare(*e, p, "aa bb cc dd ee ff gg hh", f).hasValue);
    Composition c;
    const LineSlot[] free = [LineSlot(0, 0, 55)], beside = [LineSlot(25, 0, 40)];
    size_t[] counts;
    ulong[] identities;
    const r = settle(p, c, GeometryRequest(0, 1, free), 10, 4, (ref const Composition made, ref GeometryRequest next) {
        counts ~= made.lines.length;
        identities ~= made.identity;
        next = made.geometry & 1 ? GeometryRequest(made.identity, made.geometry + 1, beside)
            : GeometryRequest(made.identity, made.geometry + 1, free);
        return true;
    }).value;
    assert(counts == [2, 3, 2, 3]);
    assert(r.status == FeedbackStatus.roundLimit && r.rounds == 4 && r.revision == 4);
    assert(c.identity == identities[$ - 1] && c.lines.length == 3); // the last result stands

    // An answer to another result, or the same room again, is refused.
    const stale = settle(p, c, GeometryRequest(0, 1, free), 10, 4, (ref const Composition made, ref GeometryRequest next) {
        next = GeometryRequest(made.identity + 1, 2, beside);
        return true;
    });
    assert(stale.error.kind == LayoutErrorKind.staleToken);
    const same = settle(p, c, GeometryRequest(0, 1, free), 10, 4, (ref const Composition made, ref GeometryRequest next) {
        next = GeometryRequest(made.identity, 1, beside);
        return true;
    });
    assert(same.error.kind == LayoutErrorKind.invalidArgument);
}

@("text_layout.handoff.F3.optimalLines")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    Prepared p;
    assert(prepare(*e, p, "aa bb cc dd eeeeee ff gg", f).hasValue);
    Composition c;
    OptimalBreaker kp;
    const LineSlot[] room = [LineSlot(0, 0, 50)];
    const r = settle(p, c, GeometryRequest(0, 1, room), 10, 1,
        (ref const Composition made, ref GeometryRequest next) => false, &kp).value;
    assert(r.status == FeedbackStatus.converged && lineText(p, c.lines[0]) == "aa bb cc dd");
}

// ── F4: export ──────────────────────────────────────────────────────────────

// An exporter in a page unit of its own: marks at scaled places, and the text
// they show, in reading order.
private struct Exported
{
    static struct Mark { uint glyph; float x, y; }
    Mark[] marks;
    string text;
}

private Exported exportText(ref const Prepared p, ref const ParagraphGlyphs glyphs, in LineRange[] lines, float scale)
{
    static struct Piece { uint at; string text; }
    Exported x;
    Piece[] pieces;
    foreach (i, l; lines)
        lineClusters!((in LineCluster c) {
            foreach (g; c.glyphs)
                x.marks ~= Exported.Mark(g.glyph, (g.x) * scale, (i * 10 - g.y) * scale);
            if (!c.synthetic)
                pieces ~= Piece(c.sourceStart, c.text.idup);
        })(p, glyphs, l);
    pieces.sort!((a, b) => a.at < b.at);
    // What no line shows, between two pieces, is where a line broke: the
    // space it broke at, or nothing at a soft hyphen.
    size_t at;
    foreach (q; pieces)
    {
        if (p.text[at .. q.at].canFind(' '))
            x.text ~= " ";
        x.text ~= q.text;
        at = q.at + q.text.length;
    }
    return x;
}

@("text_layout.handoff.F4.logicalText")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    Prepared p;
    ParagraphGlyphs glyphs;
    assert(glyphs.prepare(*e, p, mixed, f).hasValue);
    Composition c;
    const float[] widths = [45];
    assert(c.fill(p, widths, 10).hasValue);
    const one = exportText(p, glyphs, c.lines, 1), double_ = exportText(p, glyphs, c.lines, 2);
    assert(one.text == "One paragraph אבג דהו זחט יכל and on", one.text);
    // The hyphen shows and is in no text; the scale moves marks and nothing else.
    assert(one.marks.length == one.text.filter!(ch => ch != ' ').walkLength + 1);
    assert(double_.text == one.text);
    foreach (i, m; one.marks)
        assert(double_.marks[i] == Exported.Mark(m.glyph, m.x * 2, m.y * 2));
}

// ── F5: one result for one input ────────────────────────────────────────────

@("text_layout.handoff.F5.equalItemsEqualLayout")
@system unittest
{
    auto e = new TextEngine;
    Font f;
    fixedSetup(*e, f);
    // Two adapters: one names the font by hand, one copies it; and one marks
    // a word to be painted otherwise, with a tag of its own beside the items.
    const made = Font(FontStack(f.stack.faces), f.size, f.letterSpacing);
    Prepared p, q;
    ParagraphGlyphs pg, qg;
    assert(pg.prepareInline(*e, p, [InlineItem.of("Hello brave ", f), InlineItem.of("world again", f)]).hasValue);
    assert(qg.prepareInline(*e, q, [InlineItem.of("Hello brave ", made), InlineItem.of("world again", made)]).hasValue);
    Composition c, d;
    const float[] widths = [45];
    assert(c.fill(p, widths, 10).hasValue && d.fill(q, widths, 10).hasValue);
    assert(c.lines == d.lines && c.lines.length > 1);
    assert(exportText(p, pg, c.lines, 1) == exportText(q, qg, d.lines, 1));
    // Paint is not an input: the layout has nothing to split at.
    static foreach (field; __traits(allMembers, InlineItem))
        static assert(!field.canFind("color") && !field.canFind("paint"));
}
