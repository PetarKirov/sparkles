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
    foreach (text; ["AV", "WAVE", "Type office AVAVAVAV", "mmmmmmmm"])
    {
        assert(prepare(*e, p, text, font).hasValue);
        foreach (w; [0f, 60, 100, 150, 200, 300])
        {
            LineRange line;
            for (Cursor at; nextLine(p, w, at, line); at = line.end)
            {
                float drawn = 0;
                lineRuns!((LineRun r) {
                    if (r.face == noFace) // a space: nothing shaped
                    {
                        drawn += r.width;
                        return;
                    }
                    const run = Font(FontStack(font.stack.faces[r.face]), font.size);
                    const shaped = e.width(run, r.text);
                    assert(abs(shaped - r.width) < 1e-2, "a run is as wide as its glyphs");
                    drawn += shaped;
                })(p, line, PaintOptions(keepSpaces: true));
                assert(abs(drawn - line.width) < 1e-2, "a line is as wide as its glyphs");
            }
        }
    }
    // Where shaping allows, a word still breaks between clusters.
    assert(prepare(*e, p, "mmmmmmmm", font).hasValue);
    assert(countLines(p, 200) > 1);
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
