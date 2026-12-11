/**
`sparkles:text-layout` over the bundled fonts (`$SPARKLES_FONTS_PATH`):
real shaping, variable instances, fallback across scripts, bidi.
*/
module sparkles.text_layout.real_fonts_test;

version (unittest):

import std.file : exists, read;
import std.math : abs;
import std.path : buildPath;
import std.process : environment;

import sparkles.font.errors : Tag;
import sparkles.font.instance : UserCoordinate;
import sparkles.text_layout;

private const(ubyte)[] bundled(string name) @system
{
    const dir = environment.get("SPARKLES_FONTS_PATH");
    assert(dir.length, "SPARKLES_FONTS_PATH is not set: run inside the dev shell");
    const path = buildPath(dir, name);
    assert(exists(path), path ~ " is missing from the font bundle");
    return cast(const(ubyte)[]) read(path);
}

@("text_layout.realFonts.weightsAndSizes")
@system unittest
{
    auto e = new TextEngine;
    const sans = bundled("NotoSans.ttf");
    UserCoordinate[1] bold = [UserCoordinate(Tag("wght"), 700 << 16)];
    const regular = e.openFace(sans).value;
    const heavy = e.openFace(sans, 0, bold[]).value;
    assert(regular != heavy);
    assert(e.openFace(sans).value == regular); // same instance, same id
    const text = "The quick brown fox jumps over the lazy dog";
    const w16 = e.width(Font(FontStack(regular), 16), text);
    const w32 = e.width(Font(FontStack(regular), 32), text);
    assert(w16 > 250 && w16 < 400);
    assert(abs(w32 - 2 * w16) < 1e-3, "widths scale linearly with size");
    assert(e.width(Font(FontStack(heavy), 16), text) > w16, "a heavier instance is wider");
    // Kerning: shaped "AV" is narrower than "A" + "V".
    const f = Font(FontStack(regular), 100);
    assert(e.width(f, "AV") < e.width(f, "A") + e.width(f, "V"));
}

@("text_layout.realFonts.fallbackAndBidi")
@system unittest
{
    auto e = new TextEngine;
    const latin = e.openFace(bundled("NotoSans.ttf")).value;
    const arabic = e.openFace(bundled("NotoSansArabic.ttf")).value;
    const cjk = e.openFace(bundled("NotoSansCJK-VF.otf.ttc"), 2).value;
    const emoji = e.openFace(bundled("NotoColorEmoji.ttf"), 0, null, FaceRole.emoji).value;
    const font = Font(FontStack(latin, arabic, cjk, emoji), 16);
    Prepared p;
    assert(prepare(*e, p, "AGI 春天到了. بدأت الرحلة 🚀", font).hasValue);
    bool sawLatin, sawCjk, sawArabic, sawEmoji;
    foreach (i; 0 .. p.length)
    foreach (k; 0 .. p.pieceCount(i))
    {
        const pc = p.piece(i, k);
        const t = p.text[pc.start .. pc.end];
        if (t == "AGI") sawLatin = pc.face == 0 && pc.level == 0;
        if (t == "春") sawCjk = pc.face == 2;
        if (t == "بدأت") sawArabic = pc.face == 1 && pc.level == 1;
        if (t == "🚀") sawEmoji = pc.face == 3;
    }
    assert(sawLatin && sawCjk && sawArabic && sawEmoji);
    // One line: the Arabic words come out in visual order, right to left.
    LineRange line;
    assert(nextLine(p, 10_000, Cursor.init, line));
    size_t first = size_t.max, second = size_t.max, i;
    lineRuns!((LineRun r) {
        if (r.text == "بدأت") first = i;
        if (r.text == "الرحلة") second = i;
        ++i;
    })(p, line);
    assert(second < first, "the second Arabic word is drawn left of the first");
    // Wrapping keeps every scalar: lines tile the text.
    size_t bytes;
    walkLines!((in LineRange l) { bytes += lineText(p, l).length; })(p, 60);
    assert(bytes + 5 >= p.text.length); // spaces hang at wraps
}

// A shaping call whose glyphs overflow (a leading mark's dotted circle makes
// 64 code points 65 glyphs) is measured in halves between its clusters, as
// a painter draws it, not charged half an em a cluster.
@("text_layout.realFonts.aCallPastTheGlyphCapIsMeasuredInHalves")
@system unittest
{
    auto e = new TextEngine;
    const font = Font(FontStack(e.openFace(bundled("DejaVuSansMono.ttf")).value), 20);
    char[65] text = 'a';
    text[0 .. 2] = "́";
    assert(shapingCallEnd(text[], 0) == text.length, "one call, by the cap on code points");
    const halves = e.width(font, text[0 .. 33]) + e.width(font, text[33 .. $]);
    assert(abs(e.width(font, text[]) - halves) < 1e-3);
    // Monospaced: the circle, the mark (no advance) and 63 letters.
    assert(abs(halves - 64 * e.width(font, "a")) < 1e-2);
}

// The same call with its last letter malformed: shaped as U+FFFD, which
// still makes 65 glyphs, it is measured in halves too, not charged half an
// em a cluster.
@("text_layout.realFonts.aReplacedCallPastTheGlyphCapIsMeasuredInHalves")
@system unittest
{
    auto e = new TextEngine;
    const font = Font(FontStack(e.openFace(bundled("DejaVuSansMono.ttf")).value), 20);
    char[65] text = 'a';
    text[0 .. 2] = "́";
    text[$ - 1] = '\xFF';
    const halves = e.width(font, text[0 .. 33]) + e.width(font, text[33 .. $]);
    assert(abs(e.width(font, text[]) - halves) < 1e-3);
    // Monospaced: the circle, the mark, 62 letters and the replacement.
    assert(abs(halves - 64 * e.width(font, "a")) < 1e-2);
}

// A word broken between clusters to fit its lines: each line reports the
// advance of what is drawn for it, every run shaped alone as a painter
// shapes it. Kerning and ligatures across a boundary make the shaped
// whole differ from its parts, so a break never falls there.
@("text_layout.realFonts.emergencyBreaksMatchPaint")
@system unittest
{
    auto e = new TextEngine;
    const id = e.openFace(bundled("NotoSans.ttf")).value;
    const font = Font(FontStack(id), 100);
    // Shaping "AV" whole kerns the pair: drawn as "A" and "V" it would not be.
    assert(e.width(font, "AV") < e.width(font, "A") + e.width(font, "V"));
    Prepared p;
    void check(in LineRange line)
    {
        float drawn = 0;
        lineRuns!((LineRun r) {
            if (r.face == noFace) // a space: nothing shaped
            {
                drawn += r.width;
                return;
            }
            // A painter shapes a run in one call, as far as one call goes.
            assert(shapingCallEnd(r.text, 0) == r.text.length, "a run is one shaping call");
            const run = Font(FontStack(font.stack.faces[r.face]), font.size);
            const shaped = e.width(run, r.text);
            assert(abs(shaped - r.width) < 1e-2, "a run is as wide as its glyphs");
            drawn += shaped;
        })(p, line, PaintOptions(keepSpaces: true));
        assert(abs(drawn - line.width) < 1e-2, "a line is as wide as its glyphs");
    }
    // Words past one shaping call (64 clusters): a kerned pair astride the
    // seam, and a line that starts inside the word, after any number of
    // clusters, which a painter shapes from there.
    string longWord(string pair, size_t before, size_t after)
    {
        string s;
        foreach (_; 0 .. before)
            s ~= "m";
        s ~= pair;
        foreach (_; 0 .. after)
            s ~= "m";
        return s;
    }
    const texts = ["AV", "WAVE", "Type office AVAVAVAV", "mmmmmmmm", longWord("AV", 63, 0),
        longWord("AVAVAV", 60, 70), "Type " ~ longWord("WAVE", 62, 1) ~ " office",
        "ЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖAVЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖ",
        // A leading mark's dotted circle makes this 64-cluster call 65
        // glyphs: measured in halves, split between "A" and "V". A line
        // starting after the mark must keep that split, not kern the pair.
        "́" ~ longWord("AV", 30, 31)];
    foreach (text; texts)
    {
        assert(prepare(*e, p, text, font).hasValue);
        foreach (w; [0f, 60, 100, 150, 200, 300])
        {
            LineRange line;
            for (Cursor at; nextLine(p, w, at, line); at = line.end)
                check(line);
        }
        // The first line at any width, the rest of the text on a second.
        foreach (first; 0 .. 80)
        {
            LineRange line, rest;
            if (!nextLine(p, first * 97.0f, Cursor.init, line))
                continue;
            check(line);
            if (nextLine(p, float.infinity, line.end, rest))
                check(rest);
        }
    }
    // Where shaping allows, a word still breaks between clusters.
    assert(prepare(*e, p, "mmmmmmmm", font).hasValue);
    assert(countLines(p, 200) > 1);
}

// Rule L1 at a line's end leaves a span already at the paragraph's level
// whole: Roboto kerns "T" with the space after it, so "T" cut from it and
// shaped alone would be drawn wider than measured. (The property tests'
// minimised case, at 23 px.)
@("text_layout.realFonts.l1KeepsABaseLevelSpanWhole")
@system unittest
{
    auto e = new TextEngine;
    const roboto = bundled("Roboto-Regular.ttf");
    const id = e.openFace(roboto).value;
    const font = Font(FontStack(id), 23);
    assert(abs(e.width(font, "T ") - e.width(font, "T") - e.width(font, " ")) > 0.1, "kerned");
    Prepared p;
    InlineItem[1] items = [InlineItem.of("T \u2067\n\u2028", font, true)];
    assert(prepareInline(*e, p, items[]).hasValue);
    LineRange line;
    assert(nextLine(p, 0, Cursor.init, line));
    float drawn = 0;
    lineRuns!((LineRun r) {
        const shaped = e.width(font, r.text);
        assert(abs(shaped - r.width) < 1e-2, "a run is as wide as its glyphs");
        drawn += shaped;
    })(p, line);
    assert(abs(drawn - line.width) < 1e-2);
}

// Unresolved bidi in a right-to-left paragraph: an atomic `pre-wrap` item of
// a tab and a combining mark is measured as one run, and drawn as one, not
// cut at the tab by rule L1 (the mark drawn alone takes a dotted circle,
// 9.5 px it was not measured with). The property tests' minimised case.
@("text_layout.realFonts.unresolvedBidiCutsNoRunAtATab")
@system unittest
{
    import sparkles.base.text.bidi : BidiDirection;

    auto e = new TextEngine;
    const font = Font(FontStack(e.openFace(bundled("NotoSans.ttf")).value), 16);
    Prepared p;
    InlineItem[1] items = [InlineItem.of("\t\u0308", font, true)];
    const o = PrepareOptions(whiteSpace: WhiteSpace.preWrap, direction: BidiDirection.rtl, resolveBidi: false);
    assert(prepareInline(*e, p, items[], o).hasValue);
    LineRange line;
    assert(nextLine(p, 0, Cursor.init, line));
    float drawn = 0;
    lineRuns!((LineRun r) {
        const shaped = e.width(font, r.text);
        assert(abs(shaped - r.width) < 1e-2, "a run is as wide as its glyphs");
        drawn += shaped;
    })(p, line);
    assert(abs(drawn - line.width) < 1e-2);
}

// A long word wrapped a cluster to a line costs time linear in its length:
// preparing it, laying it out and painting every line. (Measuring each
// shaping call from the word's start, or painting a line by walking the
// word's calls from its start, made a four times longer word take more
// than sixteen times as long.)
@("text_layout.realFonts.aLongWordPaintsInLinearTime")
@system unittest
{
    import core.time : Duration, MonoTime;

    const sans = bundled("NotoSans.ttf");
    Duration timeFor(size_t length)
    {
        auto text = new char[length];
        text[] = 'm';
        Duration best = Duration.max;
        foreach (_; 0 .. 3)
        {
            auto e = new TextEngine;
            const font = Font(FontStack(e.openFace(sans).value), 16);
            Prepared p;
            const start = MonoTime.currTime;
            assert(prepare(*e, p, text, font).hasValue);
            size_t lines, runs;
            LineRange line;
            for (Cursor at; nextLine(p, 0, at, line); at = line.end)
            {
                ++lines;
                lineRuns!((LineRun r) { ++runs; })(p, line);
            }
            const took = MonoTime.currTime - start;
            assert(lines > length / 2 && runs >= lines, "a word broken all along");
            best = took < best ? took : best;
        }
        return best;
    }
    const short_ = timeFor(2048), long_ = timeFor(8192);
    assert(long_ < short_ * 10, "four times the word takes more than ten times as long");
}

// A run is measured shaped in the direction it is drawn in, its resolved
// level's: in a right-to-left paragraph "(" is drawn as the mirrored glyph,
// ")", and Roboto's two brackets differ in advance.
@("text_layout.realFonts.measuredInResolvedDirection")
@system unittest
{
    import sparkles.base.text.bidi : BidiDirection;

    auto e = new TextEngine;
    const id = e.openFace(bundled("Roboto-Regular.ttf")).value;
    const font = Font(FontStack(id), 1000);
    const open = e.width(font, "("), close = e.width(font, ")");
    assert(abs(open - close) > 1);
    Prepared p;
    assert(prepare(*e, p, "(", font, PrepareOptions(direction: BidiDirection.rtl)).hasValue);
    assert(abs(p.widths[0] - close) < 1e-3, "measured as drawn: the mirrored glyph");
    assert(prepare(*e, p, "(", font).hasValue);
    assert(abs(p.widths[0] - open) < 1e-3);
    // Measuring only (`resolveBidi` off), every run is shaped left to right,
    // as `PrepareOptions.resolveBidi` says: here, "(" itself.
    assert(prepare(*e, p, "(", font, PrepareOptions(direction: BidiDirection.rtl, resolveBidi: false)).hasValue);
    assert(abs(p.widths[0] - open) < 1e-3, "measured unmirrored");
    // The same text in both directions, cached apart.
    assert(prepare(*e, p, "x(", font, PrepareOptions(direction: BidiDirection.rtl)).hasValue);
    assert(prepare(*e, p, "x(", font).hasValue);
    assert(abs(p.widths[0] - e.width(font, "x(")) < 1e-3);
}

// Malformed UTF-8 is measured as a painter decoding it with replacement
// draws it, U+FFFD and all: the valid glyphs around it keep their advances,
// not a half-em stand-in for every cluster of the run.
@("text_layout.realFonts.malformedUtf8KeepsNeighbours")
@system unittest
{
    auto e = new TextEngine;
    const id = e.openFace(bundled("NotoSans.ttf")).value;
    assert(e.face(id).covers(0xFFFD));
    const font = Font(FontStack(id), 100);
    Prepared p;
    assert(prepare(*e, p, "iii\xFFiii", font).hasValue && p.length == 1);
    assert(abs(p.widths[0] - e.width(font, "iii\uFFFDiii")) < 1e-2);
    assert(abs(p.clusterPrefix(0, 1) - e.width(font, "i")) < 1e-2);
}

// A malformed byte, drawn as U+FFFD, takes the face of the stack that maps
// U+FFFD, not the primary that maps neither it nor the byte: Noto Sans
// Hebrew lacks U+FFFD, Noto Sans has it.
@("text_layout.realFonts.malformedUtf8TakesTheReplacementsFace")
@system unittest
{
    auto e = new TextEngine;
    const hebrew = e.openFace(bundled("NotoSansHebrew.ttf")).value;
    const sans = e.openFace(bundled("NotoSans.ttf")).value;
    assert(!e.face(hebrew).covers(0xFFFD) && e.face(sans).covers(0xFFFD));
    const font = Font(FontStack(hebrew, sans), 100);
    assert(e.faceFor(font, "\xFF") == 1 && e.faceFor(font, "\xE2\x82") == 1);
    Prepared p;
    assert(prepare(*e, p, "אאא\xFFאאא", font).hasValue && p.length == 1);
    bool replaced;
    foreach (k; 0 .. p.pieceCount(0))
    {
        const pc = p.piece(0, k);
        if (p.text[pc.start .. pc.end] == "\xFF")
            replaced = pc.face == 1 && abs(pc.width - e.width(Font(FontStack(sans), 100), "�")) < 1e-2;
    }
    assert(replaced, "the replacement is measured in the face that draws it");
}

// A face is found again by everything that names it: its storage, its member
// index (all of it, not its low byte), its coordinates and its role.
@("text_layout.realFonts.openFaceIdentity")
@system unittest
{
    auto e = new TextEngine;
    const sans = bundled("NotoSans.ttf");
    const first = e.openFace(sans).value;
    assert(e.openFace(sans, 256).hasError, "a single-face file has no member 256");
    const emoji = e.openFace(sans, 0, null, FaceRole.emoji);
    assert(emoji.hasValue && emoji.value != first && e.face(emoji.value).role == FaceRole.emoji);
    assert(e.openFace(sans).value == first);
}

// With faces that map only part of ASCII, preparation's per-cluster faces
// still match `faceForCached` asked cluster by cluster: an Arabic face first
// takes its digits and punctuation, and Latin letters fall back.
@("text_layout.realFonts.clusterFacesMatchReference")
@system unittest
{
    import sparkles.text_layout.prepare : clustersMatchReference;

    auto e = new TextEngine;
    const latin = e.openFace(bundled("NotoSans.ttf")).value;
    const arabic = e.openFace(bundled("NotoSansArabic.ttf")).value;
    const emoji = e.openFace(bundled("NotoColorEmoji.ttf"), 0, null, FaceRole.emoji).value;
    foreach (stack; [FontStack(arabic, latin, emoji), FontStack(latin, arabic, emoji), FontStack(emoji, latin)])
        foreach (text; ["word", "a1,b.", "123", "مرحبا", "x́y", "🚀ok", "\x01\x7F", "~^`|"])
            assert(clustersMatchReference(*e, Font(stack, 16), text), text);
}

// A bidi control shows nothing, so it picks no face: it takes the face of
// the cluster before it (or after it, leading a segment) and splits no run.
// Noto Sans maps LRE and PDF, Noto Sans Hebrew does not: the Hebrew letters
// around them (or after an RLM) stay one piece in the Hebrew face, as wide
// as the letters.
@("text_layout.realFonts.bidiControlsPickNoFace")
@system unittest
{
    import sparkles.base.text.bidi : BidiDirection;

    auto e = new TextEngine;
    const sans = e.openFace(bundled("NotoSans.ttf")).value;
    const hebrew = e.openFace(bundled("NotoSansHebrew.ttf")).value;
    const font = Font(FontStack(sans, hebrew), 100);
    const letters = e.width(Font(FontStack(hebrew), 100), "אב");
    Prepared p;
    foreach (text; ["א\u202A\u202Cב", "\u200Fאב", "א\u200Fב"])
    {
        assert(prepare(*e, p, text, font, PrepareOptions(direction: BidiDirection.ltr)).value == 1, text);
        assert(p.pieceCount(0) == 1 && p.piece(0, 0).face == 1, text);
        assert(abs(p.widths[0] - letters) < 1e-2, text);
    }
}

// A face whose `hmtx` the shaper cannot read opens (its `head`, `maxp` and
// `cmap` are sound), but shaping fails: `prepare` reports the engine's
// `FontError`, never half an em a cluster as a measurement, and caches
// nothing, so asking again fails again.
@("text_layout.realFonts.aShapingErrorFailsPrepare")
@system unittest
{
    import sparkles.font.errors : FontErrorKind;

    auto bytes = bundled("NotoSans.ttf").dup;
    // The table directory: the `hmtx` record's length, cut to 2 bytes.
    const tables = bytes[4] << 8 | bytes[5];
    bool cut;
    foreach (t; 0 .. tables)
    {
        auto record = bytes[12 + 16 * t .. 12 + 16 * (t + 1)];
        if (record[0 .. 4] == cast(const(ubyte)[]) "hmtx")
        {
            record[12 .. 16] = [0, 0, 0, 2];
            cut = true;
        }
    }
    assert(cut);
    auto e = new TextEngine;
    const id = e.openFace(bytes).value;
    const font = Font(FontStack(id), 16);
    Prepared p;
    foreach (text; ["abc", "abc", "a b", "héllo"])
    {
        const r = prepare(*e, p, text, font);
        assert(r.hasError && r.error.kind == LayoutErrorKind.fontError, text);
        assert(r.error.font.kind == FontErrorKind.truncated && r.error.at == id.value, text);
        assert(p.length == 0);
    }
    assert(e.face(id).cachedRuns == 0, "a failed run is not cached");
    assert(e.tryWidth(font, "abc").hasError);
}

// A cluster that shapes to more glyphs than any call takes (a letter under
// 70 marks) is the one degradation preparation accepts: measured at half an
// em, and reported as `unshaped`, not as a failure.
@("text_layout.realFonts.anOversizedClusterIsReportedUnshaped")
@system unittest
{
    auto e = new TextEngine;
    const font = Font(FontStack(e.openFace(bundled("NotoSans.ttf")).value), 20);
    char[1 + 2 * 70] text;
    text[0] = 'a';
    foreach (i; 0 .. 70)
        text[1 + 2 * i .. 3 + 2 * i] = "\u0301";
    Prepared p;
    assert(prepare(*e, p, text[], font).hasValue && p.unshaped);
    assert(abs(p.widths[0] - 10) < 1e-3, "half an em");
    assert(prepare(*e, p, text[], font).hasValue && p.unshaped, "again: not cached as shaped");
    assert(prepare(*e, p, "plain", font).hasValue && !p.unshaped);
}

// A face with no space glyph gives the shaper nothing to show a hidden
// scalar as, so it deletes the scalar's glyph: a run of nothing but such
// scalars shapes to no glyphs at all. That is shaping, not its failure — the
// run is zero wide, and preparation succeeds.
@("text_layout.realFonts.aRunShapedToNoGlyphsIsZeroWide")
@system unittest
{
    auto e = new TextEngine;
    // Maps U+11FC0 to U+11FFF and nothing else; no U+0020.
    const tamil = e.openFace(bundled("NotoSansTamilSupplement-Regular.otf")).value;
    const font = Font(FontStack(tamil), 16);
    foreach (text; ["\u2060", "\u202A\u202C"])
    {
        const w = e.tryWidth(font, text);
        assert(w.hasValue && w.value == 0, text);
        Prepared p;
        const r = prepare(*e, p, text, font);
        assert(r.hasValue && !p.unshaped, text);
        foreach (width; p.widths)
            assert(width == 0, text);
    }
}

/*
A tab whose next stop is nearer than half a space goes to the stop after it,
as Chromium and WebKit place tabs (the browser oracle's `tabs-inline` and
`tabs-columns`): "Age" in Noto Sans at 16 px ends 4.19 px short of the first
stop, more than half a space (2.08 px) and less than CSS Text 3's 0.5ch
(4.58 px, which Firefox takes), and its tab stops there.
*/
@("text_layout.realFonts.tabMinimumAdvanceIsHalfASpace")
@system unittest
{
    auto e = new TextEngine;
    const sans = e.openFace(bundled("NotoSans.ttf")).value;
    const font = Font(FontStack(sans), 16);
    const space = e.width(font, " "), age = e.width(font, "Age");
    Prepared p;
    assert(prepare(*e, p, "Age\tX", font, PrepareOptions(whiteSpace: WhiteSpace.preWrap)).hasValue);
    assert(p.tabMinAdvance == space / 2);
    const stop = p.tabStop;
    assert(stop - age > space / 2 && stop - age < e.width(font, "0") / 2);
    assert(p.tabEnd(age) == stop);
    assert(p.tabEnd(stop - space / 4) == 2 * stop);
}
