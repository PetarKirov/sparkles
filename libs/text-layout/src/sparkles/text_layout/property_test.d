/**
Property and differential tests for `sparkles:text-layout`: random
paragraphs, from a seed, checked against oracles the library already has.

Two classes of defect are looked for:
$(UL
    $(LI $(B A fast path diverging from its general path:) the greedy chunk
    walk against the segment walker (`dropChunkIndex`), and both against
    `countLines` (whole and under a budget), `lineStats` and `walkLines`;
    `naturalWidth` against an unbounded `nextLine`; at `minContent`, no
    line breaking inside a segment.)
    $(LI $(B Measure disagreeing with paint:) the width a line reports
    against the runs `lineRuns` gives it, each drawn from the glyphs
    preparation measured it with (`TextEngine.glyphCapture`), for greedy
    and optimal lines. Drawn from each run shaped alone instead, real
    fonts fail it: the regression tests below keep both.)
)
And invariants of every line: it makes progress, the lines cover the text
once, a line that wraps shows something (and a hyphen never alone), and a
line wider than its width is one piece that cannot break. Two cases in three
take language data or a line-break mode, which never change the text.

A failing case prints its seed and a minimised form: items and scalars
dropped, options and widths simplified, while the same property fails.
The quick tier runs in every `ci test :text-layout`; the deep tier is
`@slow`, a CI job of its own. `TEXT_LAYOUT_SEED` (decimal or `0x` hex) replaces the
deep tier's seed and `TEXT_LAYOUT_CASES` its case count, to search further:

---
TEXT_LAYOUT_SEED=$RANDOM TEXT_LAYOUT_CASES=200000 ci test :text-layout --slow
---
*/
module sparkles.text_layout.property_test;

version (unittest):

import std.algorithm.sorting : sort;
import std.array : appender;
import std.conv : to;
import std.file : exists, read;
import std.format : format;
import std.math : abs;
import std.path : buildPath;
import std.process : environment;

import sparkles.base.text.bidi : BidiDirection;
import sparkles.base.text.grapheme : byGraphemeCluster;
import sparkles.base.text.unicode_tables : GeneralCategory, generalCategory;
import sparkles.base.text.utf : decodeToken, UtfMode, UtfTokenKind;
import sparkles.base.text.wrap : WrapAffinity;
import sparkles.font.cluster_shaping : ClusterGlyph;
import sparkles.test_runner.attributes : slow;
import sparkles.test_runner.skip : skipTest;
import sparkles.text_layout;
import sparkles.text_layout.layout : fitEpsilon;

// ─── Generation ─────────────────────────────────────────────────────────────

// SplitMix64: a case is a pure function of its seed.
private struct Rng
{
    ulong state;

    ulong next() @safe pure nothrow @nogc
    {
        ulong z = (state += 0x9E3779B97F4A7C15);
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    size_t below(size_t n) @safe pure nothrow @nogc => cast(size_t) (next() % n);
    bool chance(uint percent) @safe pure nothrow @nogc => below(100) < percent;
    float uniform(float lo, float hi) @safe pure nothrow @nogc
        => lo + (hi - lo) * cast(float) ((next() >> 11) * (1.0 / (1UL << 53)));
    T pick(T)(const(T)[] from) => from[below(from.length)];
}

// One inline item: its text as a list of scalars (a malformed sequence is
// one entry), so shrinking drops scalars.
private struct ItemSpec
{
    string[] scalars;
    ubyte font;
    float letterSpacing = 0;
    float extra = 0;
    bool atomic;
    bool box;
    float boxWidth = 0;
    bool nowrap;
    /// Hyphenated by its own patterns (1), or not at all (2).
    ubyte hyphenation;
}

private struct Case
{
    ItemSpec[] items;
    WhiteSpace whiteSpace;
    WordBreak wordBreak;
    BidiDirection direction = BidiDirection.automatic;
    bool resolveBidi = true;
    float tabSize = 8;
    LineBreak lineBreak;
    bool chineseOrJapanese;
    /// With the tests' patterns, and with their word list (`languageData`).
    bool hyphenated, words;
    /// One per line, the last repeating.
    float[] widths;

    Case dup() const
    {
        Case c;
        c.whiteSpace = whiteSpace;
        c.wordBreak = wordBreak;
        c.direction = direction;
        c.resolveBidi = resolveBidi;
        c.tabSize = tabSize;
        c.lineBreak = lineBreak;
        c.chineseOrJapanese = chineseOrJapanese;
        c.hyphenated = hyphenated;
        c.words = words;
        c.widths = widths.dup;
        foreach (ref it; items)
        {
            ItemSpec s = ItemSpec(it.scalars.dup, it.font, it.letterSpacing, it.extra, it.atomic, it.box,
                it.boxWidth, it.nowrap, it.hyphenation);
            c.items ~= s;
        }
        return c;
    }
}

private immutable string[] latin = ["a", "b", "c", "e", "f", "i", "l", "m", "o", "t", "w", "A", "V", "W", "T", "y",
    "\u00E9", "\u00DF", "\u0416", "fi", "ff", "e\u0301", "o\u0308"];
private immutable string[] cjk = ["\u6625", "\u5929", "\u5230", "\u4E86", "\u3002", "\u300C", "\u300D", "\u3001",
    "\u4E2D", "\u6587", "\u3072", "\u3089", "\u30AB", "\u30FC",
    "\uD55C", "\uAE00"];
private immutable string[] arabic = ["\u0628", "\u062F", "\u0623", "\u062A", "\u0627", "\u0644", "\u0631",
    "\u062D", "\u0629", "\u0645", "\u0644\u0627", "\u064E",
    "\u0661", "\u0662", "\u061F"];
private immutable string[] hebrew = ["\u05E9", "\u05DC", "\u05D5", "\u05DD", "\u05D0", "\u05D1", "\u05B8", "\u05F4"];
private immutable string[] devanagari = ["\u0928", "\u092E", "\u0938", "\u094D", "\u0924", "\u0947", "\u0915",
    "\u0937", "\u093F", "\u0902", "\u0964"];
private immutable string[] thai = ["\u0E2A", "\u0E27", "\u0E31", "\u0E14", "\u0E35", "\u0E04", "\u0E23", "\u0E1A"];
private immutable string[] emoji = ["\U0001F680", "\U0001F44D\U0001F3FD",
    "\U0001F468\u200D\U0001F469\u200D\U0001F467", "\U0001F1FA\U0001F1F8", "\u2764\uFE0F", "1\uFE0F\u20E3", "\U0001F600",
    "\u2603"];
private immutable string[] punctuation = ["-", ",", ".", "!", "?", "(", ")", "[", "]", "\"", "'", "1", "2", "9",
    "%", "$", "/", "\u2014", "\u2013", "\u2026", "\u00AB", "\u00BB", "\u201C", "\u201D", ":", ";"];
private immutable string[] separators = [" ", " ", " ", " ", "  ", "\t", "\u00AD", "\u00AD", "\u200B", "\u2029",
    "\u001C", "\u001D", "\u00A0", "\r\n", "\n", "\r", "\u000B", "\u0085", "\u2028", "\u3000", "\u2009", " \t "];
private immutable string[] specials = ["\xFF", "\xC3", "\xE2\x82", "\xF0\x9F\x9A", "\x80", "\u202A", "\u202B",
    "\u202C", "\u202D", "\u202E", "\u2066", "\u2067", "\u2068", "\u2069", "\u200E", "\u200F", "\u061C", "\u200D",
    "\u200C", "\u2060", "\uFE0F", "\u0301", "\u0308", "\u20E3", "\x01", "\x7F", "\uFEFF"];

// A word in one script, now and then two.
private string word(ref Rng rng)
{
    static immutable string[][] scripts = [latin, latin, latin, cjk, arabic, hebrew, devanagari, thai, emoji,
        punctuation];
    auto s = rng.pick(scripts);
    string w;
    const n = 1 + rng.below(rng.chance(10) ? 40 : 7);
    foreach (_; 0 .. n)
    {
        if (rng.chance(8))
            s = rng.pick(scripts);
        w ~= rng.pick(s);
    }
    return w;
}

// The scalars of `text`, each malformed sequence one entry.
private string[] scalarsOf(string text)
{
    string[] out_;
    while (text.length)
    {
        const d = decodeToken(text, UtfMode.replacement);
        const n = d.result.consumed ? d.result.consumed : 1;
        out_ ~= text[0 .. n];
        text = text[n .. $];
    }
    return out_;
}

private float width(ref Rng rng)
{
    switch (rng.below(20))
    {
    case 0: return 0;
    case 1: return 1e-3;
    case 2: return 0.5f;
    case 3: return float.nan;
    case 4: return float.infinity;
    case 5: return 1e30f;
    case 6: return -3;
    case 7: return -float.infinity;
    case 8, 9, 10: return rng.uniform(1, 40);
    default: return rng.uniform(5, 400);
    }
}

private Case generate(ulong seed)
{
    auto rng = Rng(seed);
    Case c;
    c.whiteSpace = rng.chance(50) ? WhiteSpace.preWrap : WhiteSpace.normal;
    c.wordBreak = rng.chance(20) ? WordBreak.keepAll : WordBreak.normal;
    c.direction = rng.chance(70) ? BidiDirection.automatic : rng.chance(50) ? BidiDirection.ltr : BidiDirection.rtl;
    c.resolveBidi = !rng.chance(15);
    static immutable float[] tabs = [8, 8, 4, 0, 2.5f, 1e-3f];
    c.tabSize = rng.pick(tabs);
    const lines = rng.chance(70) ? 1 : 2 + rng.below(4);
    foreach (_; 0 .. lines)
        c.widths ~= width(rng);

    const items = rng.chance(50) ? 1 : 2 + rng.below(5);
    foreach (item; 0 .. items)
    {
        ItemSpec it;
        it.font = cast(ubyte) (rng.chance(70) ? 0 : 1);
        static immutable float[] spacings = [0.75f, 2, -1, -3, -12, -0.5f];
        if (rng.chance(20))
            it.letterSpacing = rng.pick(spacings);
        static immutable float[] paddings = [1, 7.5f, 40, -2];
        if (rng.chance(20))
            it.extra = rng.pick(paddings);
        if (items > 1 && rng.chance(12))
        {
            it.box = true;
            static immutable float[] boxes = [0, 3, 17.5f, 250];
            it.boxWidth = rng.pick(boxes);
            c.items ~= it;
            continue;
        }
        it.atomic = items > 1 && rng.chance(20);
        string text;
        const tokens = rng.below(items > 1 ? 8 : 24);
        foreach (token; 0 .. tokens)
        {
            const r = rng.below(100);
            text ~= r < 55 ? word(rng) : r < 88 ? rng.pick(separators) : rng.pick(specials);
        }
        it.scalars = scalarsOf(text);
        c.items ~= it;
    }
    return c;
}

// `generate`'s case, some of them with collapsed white space whose newlines
// break, items held together, or language data and a line-break mode. A
// pinned seed names what `generate` made.
private Case generateAny(ulong seed)
{
    auto c = generate(seed);
    auto rng = Rng(seed ^ 0x9E37_79B9_7F4A_7C15);
    if (rng.chance(25) && c.whiteSpace == WhiteSpace.normal)
        c.whiteSpace = WhiteSpace.preLine;
    if (rng.chance(25))
        foreach (ref it; c.items)
            it.nowrap = !it.box && rng.chance(40);
    if (rng.chance(30))
    {
        c.lineBreak = cast(LineBreak) (1 + rng.below(LineBreak.max));
        c.chineseOrJapanese = rng.chance(50);
    }
    c.words = rng.chance(30);
    c.hyphenated = rng.chance(40);
    if (rng.chance(20))
        foreach (ref it; c.items)
            it.hyphenation = cast(ubyte) (it.box ? 0 : rng.below(3));
    return c;
}

// Patterns that part most of what the generator's Latin and Cyrillic words
// hold, and a word list over its Thai letters.
private struct LanguageData
{
    HyphenationId[2] hyphenation;
    WordListId words;
}

private LanguageData languageData(ref TextEngine e)
{
    import sparkles.text_layout.language_compiler;

    // (Per thread: an engine borrows them for as long as it lives.)
    static ubyte[][3] bytes;
    if (!bytes[0].length)
    {
        bytes[0] = compileHyphenation(PatternSource(["1b", "1f", "1l", "1m", "1t", "2ff", "1\u0436", "1w", "i1o"],
            ["a-b", "table"], "xx", "CC0-1.0"));
        bytes[1] = compileHyphenation(PatternSource(["a1", "e1", "o1", "\u00E91"], null, "yy", "CC0-1.0"));
        bytes[2] = compileWordList(["\u0E2A\u0E27\u0E31\u0E2A\u0E14\u0E35", "\u0E14\u0E35", "\u0E04\u0E23\u0E31\u0E1A",
            "\u0E2A\u0E27", "\u0E27\u0E14", "\u0E23\u0E1A", "\u0E04\u0E23", "\u0E1A"], WordListSource("thai", "CC0-1.0"));
    }
    return LanguageData([e.openHyphenation(bytes[0], HyphenationMinima(1, 1)).value,
        e.openHyphenation(bytes[1], HyphenationMinima(2, 1)).value], e.openWordList(bytes[2]).value);
}

// ─── Rendering a case ───────────────────────────────────────────────────────

private string literal(const(char)[] s)
{
    auto w = appender!string;
    w ~= '"';
    while (s.length)
    {
        const d = decodeToken(s, UtfMode.replacement);
        const n = d.result.consumed ? d.result.consumed : 1;
        if (d.token.kind != UtfTokenKind.scalar)
            foreach (b; s[0 .. n])
                w ~= format!"\\x%02X"(b);
        else
        {
            const c = d.token.scalar;
            if (c == '"' || c == '\\')
                w ~= ['\\', cast(char) c];
            else if (c >= 0x20 && c < 0x7F)
                w ~= cast(char) c;
            else if (c <= 0xFFFF)
                w ~= format!"\\u%04X"(c);
            else
                w ~= format!"\\U%08X"(c);
        }
        s = s[n .. $];
    }
    w ~= '"';
    return w[];
}

private string render(const ref Case c)
{
    auto w = appender!string;
    w ~= format!"    options: whiteSpace %s, wordBreak %s, direction %s, resolveBidi %s, tabSize %s\n"(
        c.whiteSpace, c.wordBreak, c.direction, c.resolveBidi, c.tabSize);
    w ~= format!"    language: lineBreak %s, chineseOrJapanese %s, hyphenated %s, words %s\n"(c.lineBreak,
        c.chineseOrJapanese, c.hyphenated, c.words);
    w ~= format!"    widths: %(%s, %)\n"(c.widths);
    foreach (i, ref it; c.items)
    {
        w ~= format!"    item %s: "(i);
        if (it.box)
            w ~= format!"box %s"(it.boxWidth);
        else
        {
            string text;
            foreach (s; it.scalars)
                text ~= s;
            w ~= literal(text);
        }
        w ~= format!", font %s"(it.font);
        if (it.atomic)
            w ~= ", atomic";
        if (it.nowrap)
            w ~= ", nowrap";
        if (it.hyphenation)
            w ~= format!", hyphenation %s"(it.hyphenation);
        if (it.letterSpacing)
            w ~= format!", letterSpacing %s"(it.letterSpacing);
        if (it.extra)
            w ~= format!", extra %s"(it.extra);
        w ~= '\n';
    }
    return w[];
}

// ─── Fonts ──────────────────────────────────────────────────────────────────

// The fonts cases are set in: two, each a stack.
private struct Fonts
{
    Font[2] font;
}

// Fixed faces: every scalar 0.5 em (ideographs and emoji 1 em), and a second
// font at another advance and size whose emoji take an emoji-role face.
private Fonts fixedFonts(ref TextEngine e)
{
    Fonts f;
    f.font[0] = Font(FontStack(e.fixedFace(500).value), 10);
    f.font[1] = Font(FontStack(e.fixedFace(300).value, e.fixedFace(600, 1000, FaceRole.emoji).value), 17);
    return f;
}

private const(ubyte)[] bundled(string name)
{
    const dir = environment.get("SPARKLES_FONTS_PATH");
    if (!dir.length)
        return null;
    const path = buildPath(dir, name);
    assert(exists(path), path ~ " is missing from the font bundle");
    return cast(const(ubyte)[]) read(path);
}

// The bundled Noto set: Latin (Noto Sans, or Roboto), Arabic, Hebrew,
// Devanagari, Thai, CJK and colour emoji. False when no bundle is found.
private bool realFonts(ref TextEngine e, out Fonts f, ref const(ubyte)[][] keep)
{
    if (!environment.get("SPARKLES_FONTS_PATH").length)
        return false;
    FaceId open(string name, uint index = 0, FaceRole role = FaceRole.text)
    {
        keep ~= bundled(name);
        return e.openFace(keep[$ - 1], index, null, role).value;
    }
    const sans = open("NotoSans.ttf"), roboto = open("Roboto-Regular.ttf");
    const arabic = open("NotoSansArabic.ttf"), hebrew = open("NotoSansHebrew.ttf");
    const deva = open("NotoSansDevanagari.ttf"), thai = open("NotoSansThai.ttf");
    const cjk = open("NotoSansCJK-VF.otf.ttc", 2), emoji = open("NotoColorEmoji.ttf", 0, FaceRole.emoji);
    f.font[0] = Font(FontStack(sans, arabic, hebrew, deva, thai, cjk, emoji), 16);
    f.font[1] = Font(FontStack(roboto, arabic, hebrew, deva, thai, cjk, emoji), 23);
    return true;
}

// ─── Properties ─────────────────────────────────────────────────────────────

private float widthAt(const ref Case c, size_t line) => c.widths[line < c.widths.length ? line : $ - 1];

// What `nextLine` compares against: NaN fits nothing.
private float limitOf(float w) => (w != w ? -float.infinity : w) + fitEpsilon;

private bool close(float a, float b, float scale = 0)
{
    if (a == b)
        return true;
    const m = (abs(a) > abs(b) ? abs(a) : abs(b)) + abs(scale);
    return abs(a - b) <= 0.02f + 1e-4f * m;
}

private string show(in LineRange l)
    => format!"[%s.%s → %s.%s w=%.9g%s%s]"(l.start.segment, l.start.cluster, l.end.segment, l.end.cluster, l.width,
        l.forced ? " forced" : "", l.hyphenated ? " hyphenated" : "");

// The segments a line reaches: through its end's segment when it ends inside one.
private size_t segmentsEnd(in LineRange l) => l.end.cluster ? l.end.segment + 1 : l.end.segment;

// Whether `bytes` are space separators only (U+3000, U+2009, a space).
private bool spaceSeparators(const(char)[] bytes)
{
    if (!bytes.length)
        return false;
    while (bytes.length)
    {
        const d = decodeToken(bytes, UtfMode.replacement);
        if (d.token.kind != UtfTokenKind.scalar || generalCategory(d.token.scalar) != GeneralCategory.Zs)
            return false;
        bytes = bytes[d.result.consumed ? d.result.consumed : 1 .. $];
    }
    return true;
}

// Whether `bytes` show something: a scalar shaping does not hide, or a
// malformed sequence (drawn as U+FFFD).
private bool inked(const(char)[] bytes)
{
    while (bytes.length)
    {
        const d = decodeToken(bytes, UtfMode.replacement);
        if (d.token.kind != UtfTokenKind.scalar || !ignorable(d.token.scalar))
            return true;
        bytes = bytes[d.result.consumed ? d.result.consumed : 1 .. $];
    }
    return false;
}

// Clusters `[from, to)` of segment `s`.
private const(char)[] clusters(ref const Prepared p, size_t s, uint from, uint to)
    => p.text[p.clusterStart(s, from) .. p.clusterStart(s, to)];

// The clusters of segment `s` a line holds.
private uint[2] held(ref const Prepared p, in LineRange l, size_t s)
    => [s == l.start.segment ? l.start.cluster : 0, s == l.end.segment ? l.end.cluster : p.clusterCount(s)];

// Whether a line shows something: a box, kept white space, or a text scalar
// that shaping does not hide.
private bool showsSomething(ref const Prepared p, in LineRange l)
{
    foreach (s; l.start.segment .. segmentsEnd(l))
    {
        switch (p.kinds[s])
        {
        case SegmentKind.box, SegmentKind.preservedSpace, SegmentKind.tab:
            return true;
        case SegmentKind.text:
            const h = held(p, l, s);
            if (inked(clusters(p, s, h[0], h[1])))
                return true;
            break;
        default:
            break;
        }
    }
    return false;
}

// Whether a line's content holds a place it could have ended: a break
// opportunity after something it shows and before more content, or a
// cluster boundary shaping allows after something it shows, inside a word
// it splits.
private bool breakableInside(ref const Prepared p, in LineRange l)
{
    bool shown, pending;
    foreach (s; l.start.segment .. segmentsEnd(l))
    {
        const kind = p.kinds[s];
        if (kind == SegmentKind.box)
        {
            if (pending)
                return true;
            shown = true;
        }
        else if (kind == SegmentKind.text && p.flags[s] & SegmentFlag.hangs)
        {
            // A space separator (U+3000) hangs at a line's end, and opens the line
            // it starts: neither content to end after nor content to wrap.
        }
        else if (kind == SegmentKind.text)
        {
            if (pending)
                return true;
            const h = held(p, l, s);
            if (p.flags[s] & SegmentFlag.splittable)
                foreach (k; h[0] + 1 .. h[1])
                {
                    shown = shown || inked(clusters(p, s, k - 1, k));
                    if (shown && p.clusterBreakSafe(s, k))
                        return true;
                }
            shown = shown || inked(clusters(p, s, h[0], h[1]));
        }
        if (shown && p.flags[s] & SegmentFlag.breakAfter && s + 1 < segmentsEnd(l))
            pending = true;
    }
    return false;
}

// Every line of `p` at widths `c.widths`, checked against the invariants.
// `general` walks the same lines over the segment walker alone.
private string walk(ref const Prepared p, ref const Prepared general, const ref Case c, ref LineRange[] lines)
{
    size_t clusters;
    foreach (s; 0 .. p.length)
        clusters += p.clusterCount(s);
    Cursor at;
    for (size_t k;; ++k)
    {
        const w = widthAt(c, k);
        LineRange a, b;
        const more = nextLine(p, w, at, a);
        if (more != nextLine(general, w, at, b))
            return format!"fastPath: line %s from %s: chunks say %s, segments %s"(k, at, more, !more);
        if (!more)
            break;
        // The same line. Its width may differ in rounding: a chunk sums its
        // segments before the line adds the chunk.
        if (a.start != b.start || a.end != b.end || a.forced != b.forced || a.hyphenated != b.hyphenated
            || !(abs(a.width - b.width) <= 1e-5f * (1 + abs(b.width))))
            return format!"fastPath: line %s at %s: chunks %s, segments %s"(k, w, show(a), show(b));
        if (!(a.end > a.start) || a.start < at)
            return format!"progress: line %s from %s at %s: %s"(k, at, w, show(a));
        if (a.start > at)
        {
            if (at.cluster || a.start.cluster)
                return format!"coverage: line %s skips from %s to %s"(k, at, show(a));
            foreach (s; at.segment .. a.start.segment)
                if (p.kinds[s] != SegmentKind.space)
                    return format!"coverage: line %s skips segment %s (%s) before %s"(k, s, p.kinds[s], show(a));
        }
        if (!a.forced && !showsSomething(p, a))
            return format!"invisible: line %s at %s shows nothing but wraps: %s %s"(k, w, show(a),
                literal(lineText(p, a)));
        if (a.hyphenated && !showsSomething(p, LineRange(a.start, Cursor(a.end.segment - 1, 0))))
            return format!"hyphenAlone: line %s at %s is a hyphen alone: %s"(k, w, show(a));
        if (a.width > limitOf(w) && breakableInside(p, a))
            return format!"overwide: line %s at %s is %s wide and could break: %s %s"(k, w, a.width, show(a),
                literal(lineText(p, a)));
        if (k > clusters + p.length + 1)
            return format!"progress: more lines (%s) than clusters and segments"(k);
        if (auto wrong = interaction(p, a))
            return format!"interaction: line %s at %s: %s: %s"(k, w, show(a), wrong);
        lines ~= a;
        at = a.end;
    }
    if (at.cluster)
        return format!"coverage: the lines end inside segment %s"(at.segment);
    foreach (s; at.segment .. p.length)
        if (p.kinds[s] != SegmentKind.space)
            return format!"coverage: segment %s (%s) after the last line %s"(s, p.kinds[s], at);
    return null;
}

// The clusters of `line` are what is painted, each once, and each edge of one
// is a caret stop that is found by its offset and from its place.
private string interaction(ref const Prepared p, in LineRange line)
{
    float shown = 0, drawn = 0;
    CaretCluster[] all;
    caretClusters!((CaretCluster c) { drawn += c.width; all ~= c; })(p, line);
    lineRuns!((LineRun r) { shown += r.hyphen ? 0 : r.width; })(p, line, PaintOptions(keepSpaces: true));
    const eps = 1e-4f * (1 + abs(shown)) + 1e-3f * all.length;
    if (!(abs(shown - drawn) <= eps))
        return format!"clusters take %s px, runs %s"(drawn, shown);
    auto logical = all.dup;
    logical.sort!((a, b) => a.start < b.start);
    foreach (i, ref c; logical)
    {
        if (c.start >= c.end || i && c.start < logical[i - 1].end)
            return format!"cluster %s after %s"(c, i ? logical[i - 1] : CaretCluster.init);
        const source = p.sourceOf(c.item, c.start, c.end);
        if (source[0] >= source[1] || i && logical[i - 1].item == c.item
                && source[0] < p.sourceOf(c.item, logical[i - 1].start, logical[i - 1].end)[1])
            return format!"cluster %s from %s of its item's text"(c, source);
    }
    // Every edge of a long line costs its square: a few of them, spread out.
    const step = all.length / 8 + 1;
    for (size_t i; i < all.length; i += step)
    {
        const c = all[i];
        bool found;
        const from = caretStop(p, line, c.start, WrapAffinity.after, found);
        if (!found || from.at != c.start || from.x != c.leading)
            return format!"the stop before %s is %s"(c, from);
        const to = caretStop(p, line, c.end, WrapAffinity.before, found);
        if (!found || to.at != c.end || to.x != c.trailing)
            return format!"the stop after %s is %s"(c, to);
        if (nearestStop(p, line, c.leading).x != c.leading)
            return format!"nearest %s is %s"(c.leading, nearestStop(p, line, c.leading));
    }
    return null;
}

// The line count at one width, on the segment walker alone, and the widest.
private size_t generalLines(ref const Prepared general, float w, out float widest)
{
    size_t n;
    widest = 0;
    LineRange l;
    for (Cursor at; nextLine(general, w, at, l); at = l.end)
    {
        ++n;
        if (l.width > widest)
            widest = l.width;
        if (n > 1_000_000)
            break;
    }
    return n;
}

// What the paint property draws a run from.
private enum Painter
{
    // The glyphs preparation measured with (`TextEngine.glyphCapture`): a
    // painter that keeps them draws what layout measured.
    measuredGlyphs,
    // Each run shaped again on its own, as a painter without them does: the
    // defects the shared glyphs close (the regression tests show them).
    alone,
}

// The glyph advances preparation captured, summed by byte: `ink[b]` is the
// advance, in pixels, of the glyphs whose source starts before byte `b`.
private struct Captured
{
    float[] ink;

    float between(size_t from, size_t to) const => ink[to] - ink[from];
}

// The advance a painter draws run `r` at, with the item's letter spacing
// per cluster: from the glyphs measurement captured, or shaped alone in its
// face and direction.
private float painted(ref TextEngine e, ref const Prepared p, in LineRun r, Painter painter,
    const ref Captured glyphs)
{
    const font = p.itemInfo[r.item].font;
    const id = font.stack.faces[r.face];
    size_t clusters;
    foreach (_; byGraphemeCluster(r.text))
        ++clusters;
    // (A hyphenated line's hyphen is no slice of the text: measured alone, it is drawn alone.)
    const inText = r.text.ptr >= p.text.ptr && r.text.ptr + r.text.length <= p.text.ptr + p.text.length;
    if (painter == Painter.measuredGlyphs && inText)
    {
        const from = r.text.ptr - p.text.ptr;
        return glyphs.between(from, from + r.text.length) + font.letterSpacing * clusters;
    }
    const run = e.face(id).measure(r.text, r.rtl);
    return cast(float) (run.advance * e.scale(id, font.size)) + font.letterSpacing * clusters;
}

// What `lineRuns` gives `line`, checked against what a painter draws: each
// run as wide as its glyphs, and the line as wide as layout reported.
private string paint(ref TextEngine e, ref const Prepared p, const ref Case c, in LineRange line, string what,
    Painter painter, const ref Captured glyphs)
{
    string failure;
    float sum = 0;
    const visual = lineRuns!((LineRun r) {
        if (failure !is null)
            return;
        if (r.box)
        {
            const want = c.items[r.item].boxWidth;
            if (!close(r.width, want))
                failure = format!"paint: %s %s: a box run is %s wide, its box %s"(what, show(line), r.width, want);
        }
        // A space separator hanging at the line's end (U+3000) is drawn in what
        // room layout counts for it, as a `pre-wrap` space is: none, or up to its width.
        else if (r.face != noFace)
        {
            const fixed = e.face(p.itemInfo[r.item].font.stack.faces[r.face]).isFixed;
            if (!fixed && shapingCallEnd(r.text, 0) != r.text.length)
                failure = format!"paint: %s %s: run %s is more than one shaping call"(what, show(line),
                    literal(r.text));
            else
            {
                const shaped = painted(e, p, r, painter, glyphs);
                if (!close(shaped, r.width)
                    && !(spaceSeparators(r.text) && r.width * shaped >= 0 && abs(r.width) <= abs(shaped) + 0.02f))
                    failure = format!"paint: %s %s: run %s%s is %s wide, %s %s"(what, show(line),
                        literal(r.text), r.rtl ? " (rtl)" : "", r.width,
                        painter == Painter.alone ? "shaped alone" : "its measured glyphs", shaped);
            }
        }
        sum += abs(r.width);
    })(p, line, PaintOptions(keepSpaces: true));
    if (failure !is null)
        return failure;
    if (!close(visual, line.width, sum))
        return format!"paint: %s %s: drawn %s wide, measured %s"(what, show(line), visual, line.width);
    return null;
}

private string check(ref TextEngine e, const ref Fonts fonts, const ref Case c,
    Painter painter = Painter.measuredGlyphs)
{
    try
        return checkImpl(e, fonts, c, painter);
    catch (Throwable t)
        return format!"threw: %s at %s:%s"(t.msg, t.file, t.line);
}

private string checkImpl(ref TextEngine e, const ref Fonts fonts, const ref Case c, Painter painter)
{
    const data = languageData(e);
    InlineItem[] items;
    foreach (ref it; c.items)
    {
        Font f = fonts.font[it.font];
        f.letterSpacing = it.letterSpacing;
        if (it.box)
        {
            auto o = InlineItem.object(it.boxWidth, f);
            o.extraWidth = it.extra;
            items ~= o;
            continue;
        }
        string text;
        foreach (s; it.scalars)
            text ~= s;
        items ~= InlineItem.of(text, f, it.atomic, it.extra);
        items[$ - 1].nowrap = it.nowrap;
        items[$ - 1].hyphenation = it.hyphenation == 1 ? data.hyphenation[1]
            : it.hyphenation == 2 ? HyphenationId.off : HyphenationId.init;
    }
    const options = PrepareOptions(whiteSpace: c.whiteSpace, wordBreak: c.wordBreak, direction: c.direction,
        tabSize: c.tabSize, resolveBidi: c.resolveBidi, lineBreak: c.lineBreak,
        chineseOrJapanese: c.chineseOrJapanese, words: c.words ? data.words : WordListId.init,
        hyphenation: c.hyphenated ? data.hyphenation[0] : HyphenationId.init);
    auto fast = new Prepared, general = new Prepared;
    // The glyphs measurement shaped, for the painter: captured while `fast` is prepared.
    float[] inkAt;
    void delegate(uint, FaceId, float, in ClusterGlyph) capture = (uint at, FaceId, float scale, in ClusterGlyph g) {
        if (at >= inkAt.length)
        {
            const old = inkAt.length;
            inkAt.length = at + 1;
            inkAt[old .. $] = 0; // (a float starts NaN)
        }
        inkAt[at] += cast(float) (g.advance * scale);
    };
    // (A test: the sink grows a GC array, which the `@nogc` sink type does not allow.)
    e.glyphCapture = cast(PreparedGlyphSink) capture;
    const r = prepareInline(e, *fast, items, options);
    e.glyphCapture = null;
    Captured glyphs;
    if (r.hasValue)
    {
        const old = inkAt.length;
        inkAt.length = fast.text.length + 1;
        if (old < inkAt.length)
            inkAt[old .. $] = 0;
        glyphs.ink = new float[inkAt.length + 1];
        glyphs.ink[0] = 0;
        foreach (b, a; inkAt)
            glyphs.ink[b + 1] = glyphs.ink[b] + a;
    }
    const r2 = prepareInline(e, *general, items, options);
    if (r.hasValue != r2.hasValue)
        return "determinism: preparing twice gave different results";
    if (r.hasError)
        return null; // rejected input: nothing to lay out
    if (fast.text != general.text || fast.widths != general.widths)
        return "determinism: preparing twice gave different segments";
    general.dropChunkIndex();
    if (options != PrepareOptions(whiteSpace: c.whiteSpace, wordBreak: c.wordBreak, direction: c.direction,
            tabSize: c.tabSize, resolveBidi: c.resolveBidi))
    {
        // Language data change where lines may break, never the text.
        auto plain = new Prepared;
        foreach (ref it; items)
            it.hyphenation = HyphenationId.init;
        if (prepareInline(e, *plain, items, PrepareOptions(whiteSpace: c.whiteSpace)).hasError
            || plain.text != fast.text)
            return "languageText: the text is another without language data";
    }

    // Greedy lines at the case's widths: fast against general, and the invariants.
    LineRange[] lines;
    if (auto f = walk(*fast, *general, c, lines))
        return f;

    // Every width alone: the counting fast paths against the segment walker.
    foreach (w; c.widths)
    {
        float widest = 0;
        const n = generalLines(*general, w, widest);
        if (countLines(*fast, w) != n)
            return format!"countLines: at %s, %s lines; the segment walker %s"(w, countLines(*fast, w), n);
        foreach (budget; [0, 1, 2, n / 2, n, n + 1])
            if (countLines(*fast, w, budget) != (budget < n ? budget : n))
                return format!"countLines: at %s under a budget of %s, %s lines; the segment walker %s"(w, budget,
                    countLines(*fast, w, budget), n);
        const stats = lineStats(*fast, w);
        if (stats.lineCount != n || !(abs(stats.maxLineWidth - widest) <= 1e-5f * (1 + abs(widest))))
            return format!"lineStats: at %s, %s; the segment walker %s lines, widest %s"(w, stats, n, widest);
        if (walkLines!((in LineRange) {})(*fast, w) != n)
            return format!"walkLines: at %s, a different count from %s"(w, n);
    }
    {
        float widest = 0;
        generalLines(*general, float.infinity, widest);
        const natural = naturalWidth(*fast);
        if (!close(natural, widest))
            return format!"naturalWidth: %s, but the widest unbounded line is %s"(natural, widest);
    }
    {
        // At min-content every run fits: no line breaks inside a segment or is wider.
        const m = fast.minContent;
        LineRange l;
        size_t k;
        for (Cursor at; nextLine(*general, m, at, l) && k < 1_000_000; at = l.end, ++k)
            if (l.end.cluster != 0 || !(l.width <= m + fitEpsilon))
                return format!"minContent: %s, but line %s at it is %s"(m, k, show(l));
    }

    // Measure against paint, greedy lines.
    foreach (i, l; lines)
        if (auto f = paint(e, *fast, c, l, format!"greedy line %s"(i), painter, glyphs))
            return f;

    // The optimal breaker, where it takes the paragraph.
    auto ob = new OptimalBreaker;
    const broken = ob.breakLines(*fast, c.widths);
    if (broken.hasValue)
    {
        Cursor at;
        foreach (i, ref ol; broken.value)
        {
            const l = ol.range;
            if (!(l.end > l.start) || l.start < at)
                return format!"optimal: line %s from %s: %s"(i, at, show(l));
            foreach (s; at.segment .. l.start.segment)
                if (at.cluster || fast.kinds[s] != SegmentKind.space)
                    return format!"optimal: line %s skips segment %s before %s"(i, s, show(l));
            if (!l.forced && !showsSomething(*fast, l))
                return format!"optimal: line %s shows nothing but wraps: %s %s"(i, show(l),
                    literal(lineText(*fast, l)));
            if (auto f = paint(e, *fast, c, l, format!"optimal line %s"(i), painter, glyphs))
                return f;
            at = l.end;
        }
        foreach (s; at.segment .. fast.length)
            if (at.cluster || fast.kinds[s] != SegmentKind.space)
                return format!"optimal: segment %s after the last line"(s);
    }
    return null;
}

// ─── Shrinking ──────────────────────────────────────────────────────────────

private string tagOf(string failure)
{
    foreach (i, ch; failure)
        if (ch == ':')
            return failure[0 .. i];
    return failure;
}

// The smallest case found that fails `tag` as `c` does: items dropped,
// scalars dropped (halves, then quarters, … then one at a time), widths
// dropped, and options and item settings put back to their defaults.
private Case shrink(ref TextEngine e, const ref Fonts fonts, Case c, string tag)
{
    bool fails(ref const Case t)
    {
        const f = check(e, fonts, t);
        return f !is null && tagOf(f) == tag;
    }
    for (bool progress = true; progress;)
    {
        progress = false;
        bool attempt(Case t)
        {
            if (!fails(t))
                return false;
            c = t;
            progress = true;
            return true;
        }
        for (size_t i = 0; c.items.length > 1 && i < c.items.length;)
        {
            auto t = c.dup;
            t.items = t.items[0 .. i] ~ t.items[i + 1 .. $];
            if (!attempt(t))
                ++i;
        }
        foreach (i; 0 .. c.items.length)
        {
            for (size_t chunk = c.items[i].scalars.length / 2;; chunk /= 2)
            {
                if (chunk == 0)
                    chunk = 1;
                for (size_t at = 0; at < c.items[i].scalars.length;)
                {
                    auto t = c.dup;
                    auto s = t.items[i].scalars;
                    const to = at + chunk < s.length ? at + chunk : s.length;
                    t.items[i].scalars = s[0 .. at] ~ s[to .. $];
                    if (!attempt(t))
                        at += chunk;
                }
                if (chunk == 1)
                    break;
            }
        }
        for (size_t i = 0; c.widths.length > 1 && i < c.widths.length;)
        {
            auto t = c.dup;
            t.widths = t.widths[0 .. i] ~ t.widths[i + 1 .. $];
            if (!attempt(t))
                ++i;
        }
        foreach (i; 0 .. c.widths.length)
        {
            // A round width, if it fails too.
            static immutable float[] round = [0, 10, 50, 100, float.infinity];
            foreach (w; round)
            {
                if (c.widths[i] == w)
                    break;
                auto t = c.dup;
                t.widths[i] = w;
                if (attempt(t))
                    break;
            }
        }
        {
            auto t = c.dup;
            t.whiteSpace = WhiteSpace.normal;
            if (c.whiteSpace != t.whiteSpace)
                attempt(t);
            t = c.dup;
            t.wordBreak = WordBreak.normal;
            if (c.wordBreak != t.wordBreak)
                attempt(t);
            t = c.dup;
            t.direction = BidiDirection.automatic;
            if (c.direction != t.direction)
                attempt(t);
            t = c.dup;
            t.resolveBidi = true;
            if (c.resolveBidi != t.resolveBidi)
                attempt(t);
            t = c.dup;
            t.tabSize = 8;
            if (c.tabSize != t.tabSize)
                attempt(t);
            static foreach (option; ["lineBreak", "chineseOrJapanese", "hyphenated", "words"])
            {
                t = c.dup;
                __traits(getMember, t, option) = __traits(getMember, Case.init, option);
                if (__traits(getMember, c, option) != __traits(getMember, t, option))
                    attempt(t);
            }
        }
        foreach (i; 0 .. c.items.length)
        {
            auto t = c.dup;
            if (t.items[i].letterSpacing)
            {
                t.items[i].letterSpacing = 0;
                attempt(t);
                t = c.dup;
            }
            if (t.items[i].extra)
            {
                t.items[i].extra = 0;
                attempt(t);
                t = c.dup;
            }
            if (t.items[i].atomic)
            {
                t.items[i].atomic = false;
                attempt(t);
                t = c.dup;
            }
            if (t.items[i].nowrap)
            {
                t.items[i].nowrap = false;
                attempt(t);
                t = c.dup;
            }
            if (t.items[i].hyphenation)
            {
                t.items[i].hyphenation = 0;
                attempt(t);
                t = c.dup;
            }
            if (t.items[i].font)
            {
                t.items[i].font = 0;
                attempt(t);
            }
        }
    }
    return c;
}

// ─── Running ────────────────────────────────────────────────────────────────

private ulong caseSeed(ulong base, size_t i)
{
    auto rng = Rng(base ^ (i * 0xD1B54A32D192ED03));
    return rng.next();
}

// A failure prints its seed in hex, so a `0x` prefix (and `_` separators,
// as D writes them) are accepted along with decimal.
private ulong envOr(string name, ulong fallback)
{
    import std.algorithm : filter;
    import std.array : array;
    import std.uni : toLower;

    const v = environment.get(name).filter!(c => c != '_').array.toLower;
    if (!v.length)
        return fallback;
    return v.length > 2 && v[0 .. 2] == "0x" ? v[2 .. $].to!ulong(16) : v.to!ulong;
}

/*
Runs `cases` random cases from `seed` and fails with every distinct
property that failed: its seed, its message and its minimised case.
*/
private string run(ref TextEngine e, const ref Fonts fonts, ulong seed, size_t cases, string tier)
{
    string[string] failures;
    foreach (i; 0 .. cases)
    {
        const s = caseSeed(seed, i);
        const c = generateAny(s);
        const f = check(e, fonts, c);
        if (f is null)
            continue;
        const tag = tagOf(f);
        if (tag in failures)
            continue;
        const small = shrink(e, fonts, c.dup, tag);
        const fs = check(e, fonts, small);
        failures[tag] = format!"%s (seed %s, case %s, case seed 0x%X)\n  %s\n  minimised: %s\n%s"(tag, seed, i, s,
            f, fs, render(small));
    }
    if (!failures.length)
        return null;
    string all = format!"%s: %s propert%s failed:\n"(tier, failures.length, failures.length == 1 ? "y" : "ies");
    foreach (_, v; failures)
        all ~= v ~ "\n";
    return all;
}

// The quick tier: some hundreds of cases, in every run (a fraction of a second).
@("text_layout.property.fixedFace")
@system unittest
{
    auto e = new TextEngine;
    const fonts = fixedFonts(*e);
    const failed = run(*e, fonts, 0x5EED_0001, 1500, "fixed faces");
    assert(failed is null, failed);
}

@("text_layout.property.realFonts")
@system unittest
{
    auto e = new TextEngine;
    Fonts fonts;
    const(ubyte)[][] keep;
    if (!realFonts(*e, fonts, keep))
        skipTest("SPARKLES_FONTS_PATH is not set: run inside the dev shell");
    const failed = run(*e, fonts, 0x5EED_0002, 250, "real fonts");
    assert(failed is null, failed);
}

// The deep tier: 70 000 cases on the fixed faces and 5 000 on the real
// fonts, about 12 s on a workstation; `TEXT_LAYOUT_SEED` replaces the seed,
// and `TEXT_LAYOUT_CASES` the fixed faces' count, an eighth of it on the
// real fonts. The fixed faces pass 200 000 cases on every seed tried. The
// real-font defects larger searches found, each a run shaped again in a
// context its painter does not see (Indic dandas and marks after other
// scripts, Roboto's kerning in a right-to-left run after U+061C), pass drawn
// from the glyphs measurement shaped; `sharedGlyphRegressions` keeps them.
@("text_layout.property.deep")
@slow @system unittest
{
    const seed = envOr("TEXT_LAYOUT_SEED", 0xDEE9_0001);
    const searching = environment.get("TEXT_LAYOUT_CASES").length != 0;
    const cases = cast(size_t) envOr("TEXT_LAYOUT_CASES", 70_000);
    const realCases = searching ? cases / 8 : 5_000;
    auto e = new TextEngine;
    const fonts = fixedFonts(*e);
    string failed = run(*e, fonts, seed, cases, "fixed faces");
    auto r = new TextEngine;
    Fonts real_;
    const(ubyte)[][] keep;
    if (realFonts(*r, real_, keep))
        failed ~= run(*r, real_, seed + 1, realCases, "real fonts");
    assert(failed is null, failed);
    if (!keep.length)
        skipTest("SPARKLES_FONTS_PATH is not set: only the fixed faces ran");
}

// The deep tier's measure-against-paint failures (real fonts, from the seed
// + 1): each run shaped alone differs from its measurement (a mark that
// loses its base, a pair that loses its kerning in a right-to-left run, an
// isolate before "T", U+0301 after a tab), and drawn from the glyphs
// measurement shaped, the whole case passes.
@("text_layout.property.sharedGlyphRegressions")
@system unittest
{
    auto e = new TextEngine;
    Fonts fonts;
    const(ubyte)[][] keep;
    if (!realFonts(*e, fonts, keep))
        skipTest("SPARKLES_FONTS_PATH is not set: run inside the dev shell");
    static immutable ulong[2][8] repros = [[11, 7220], [44, 2988], [0x5EED_0001, 3396], [0xDEE9_0001, 7161], [7, 3093],
        [22, 20006], [104, 18404], [12345, 23963]];
    foreach (ref r; repros)
    {
        const c = generate(caseSeed(r[0] + 1, cast(size_t) r[1]));
        const alone = check(*e, fonts, c, Painter.alone);
        assert(alone !is null && tagOf(alone) == "paint",
            format!"seed 0x%X case %s no longer fails shaped alone: %s"(r[0], r[1], alone));
        const shared_ = check(*e, fonts, c);
        assert(shared_ is null, format!"seed 0x%X case %s: %s"(r[0], r[1], shared_));
    }
}
