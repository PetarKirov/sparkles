/**
Shared glyph runs over the bundled fonts (`$SPARKLES_FONTS_PATH`): a line's
runs drawn from the glyphs measurement shaped (`TextEngine.glyphCapture`)
are as wide as layout measured them, where the same runs shaped alone are
not. The cases are the property harness's measure-against-paint failures
(`property_test.d`), minimised or as it rendered them: a mark that loses
its base when its run is shaped alone (a dotted circle), and a run that
loses its kerning.
*/
module sparkles.text_layout.shared_glyphs_test;

version (unittest):

import std.format : format;
import std.math : abs;
import std.path : buildPath;
import std.process : environment;

import sparkles.base.text.bidi : BidiDirection;
import sparkles.base.text.unicode_tables : GeneralCategory, generalCategory;
import sparkles.base.text.utf : decodeToken, UtfMode, UtfTokenKind;
import sparkles.font.cluster_shaping : ClusterGlyph;
import sparkles.text_layout;

private const(ubyte)[] bundled(string name) @system
{
    import std.file : exists, read;
    const dir = environment.get("SPARKLES_FONTS_PATH");
    assert(dir.length, "SPARKLES_FONTS_PATH is not set: run inside the dev shell");
    const path = buildPath(dir, name);
    assert(exists(path), path ~ " is missing from the font bundle");
    return cast(const(ubyte)[]) read(path);
}

// The property harness's real-font stacks: Noto Sans (16 px) and Roboto (23 px) first, then the scripts.
private Font[2] stacks(TextEngine* e, ref const(ubyte)[][] keep) @system
{
    FaceId open(string name, uint index = 0, FaceRole role = FaceRole.text)
    {
        keep ~= bundled(name);
        return e.openFace(keep[$ - 1], index, null, role).value;
    }
    const sans = open("NotoSans.ttf"), roboto = open("Roboto-Regular.ttf");
    const arabic = open("NotoSansArabic.ttf"), hebrew = open("NotoSansHebrew.ttf");
    const deva = open("NotoSansDevanagari.ttf"), thai = open("NotoSansThai.ttf");
    const cjk = open("NotoSansCJK-VF.otf.ttc", 2), emoji = open("NotoColorEmoji.ttf", 0, FaceRole.emoji);
    return [Font(FontStack(sans, arabic, hebrew, deva, thai, cjk, emoji), 16),
        Font(FontStack(roboto, arabic, hebrew, deva, thai, cjk, emoji), 23)];
}

// Whether `bytes` are space separators only (U+3000, U+2009, a space).
private bool hangingSeparator(const(char)[] bytes)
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

private struct Shot
{
    uint at;      // byte offset in the prepared text
    float advance; // pixels
}

/// For every text run of every line of `item` at `width` (with `options`): the run as measured, drawn
/// from the captured glyphs, and shaped alone, as the property harness's class (b) checks it. Returns the
/// count of runs whose alone-shaped width differs; asserts that the shared glyphs never differ.
private size_t check(TextEngine* e, InlineItem item, PrepareOptions options, float width) @system
{
    Shot[] shots;
    // (a test: the sink appends to a GC array, which the `@nogc` sink type does not allow)
    void delegate(uint, FaceId, float, in ClusterGlyph) dg = (uint at, FaceId, float scale, in ClusterGlyph g) {
        shots ~= Shot(at, cast(float) (g.advance * scale));
    };
    e.glyphCapture = cast(PreparedGlyphSink) dg;
    Prepared p;
    InlineItem[1] items = [item];
    const ok = prepareInline(*e, p, items[], options).hasValue;
    e.glyphCapture = null;
    assert(ok);
    const font = item.font;
    size_t aloneDiffers, runs;
    LineRange line;
    for (Cursor c; nextLine(p, width, c, line); c = line.end)
        cast(void) lineRuns!((LineRun r) {
            if (r.box || r.face == noFace || r.text.length == 0)
                return;
            const id = font.stack.faces[r.face];
            if (!e.face(id).isFixed && shapingCallEnd(r.text, 0) != r.text.length)
                return; // more than one shaping call: the harness's other property
            runs++;
            const from = cast(uint) (r.text.ptr - p.text.ptr), to = cast(uint) (from + r.text.length);
            float shared_ = 0;
            foreach (s; shots)
                if (s.at >= from && s.at < to)
                    shared_ += s.advance;
            // A space separator hanging at the line's end (U+3000) is drawn in what room layout counts
            // for it: none, or up to its width (as the harness allows).
            if (hangingSeparator(r.text) && abs(r.width) <= abs(shared_) + 0.02f)
                return;
            assert(abs(shared_ - r.width) <= 1e-3 * (1 + abs(r.width)),
                format("at %s: run %s measured %s, its measured glyphs %s", width, r.text, r.width, shared_));
            const alone = cast(float) (e.face(id).measure(r.text, r.rtl).advance * e.scale(id, font.size));
            if (abs(alone - r.width) > 1e-3 * (1 + abs(r.width)))
                aloneDiffers++;
        })(p, line, PaintOptions(keepSpaces: true));
    assert(runs > 0);
    return aloneDiffers;
}

// The harness's cases (real fonts: its seed + 1), as it renders them.
// Seed 11, case 7220 (real-font seed 12): line 24's run "।ं" measured 6.064, shaped alone 14.224 (a
// dotted circle: the sign loses its base).
private immutable string case7220 = "\u000B \xFFöָשבוบดंक"
    ~ "ष।ष््षमनमसककेतमसषष"
    ~ "समेेि।ं।नकमषेतב؟أ١"
    ~ "。/)y\u001Cefflé";
// Seed 44, case 2988 (real-font seed 45): line 30's run "।َ" measured 9.6, shaped alone 19.2.
private immutable string case2988 = "AwW\U0001F468‍\U0001F469‍\U0001F467☃☃بلiV"
    ~ "บบวא״״⃣fibmé☃\U0001F1FA\U0001F1F8\U0001F1FA\U0001F1F8\U0001F44D"
    ~ "\U0001F3FD\U0001F680\U0001F600ßTowЖ״\u001C्ָेंम।َل"
    ~ "حد٢١٢　 \u0009 e:ycبلَ؟Tffmmö;?»;)»了"
    ~ "ら한春了afi";

@("text_layout.sharedGlyphs.propertyClassB") @system
unittest
{
    auto e = new TextEngine;
    const(ubyte)[][] keep;
    const fonts = stacks(e, keep);
    // Shaped alone, each run differs from what was measured (the defect the harness found); drawn from the
    // glyphs measurement shaped, every run is as measured (`check` asserts it).
    const a = check(e, InlineItem.of(case7220, fonts[0]),
        PrepareOptions(whiteSpace: WhiteSpace.preWrap, direction: BidiDirection.rtl), -float.infinity);
    assert(a > 0, "case 7220 no longer reproduces");
    const b = check(e, InlineItem.of(case2988, fonts[0], false, 7.5f), PrepareOptions(tabSize: 2.5f), 0.5f);
    assert(b > 0, "case 2988 no longer reproduces");
    // Seed 0x5EED0001, real-font case 3396 (case seed 0x10E162311C10DEF2), minimised: Roboto 23 px at width 0;
    // the right-to-left run ",\u201D" measured 10.84, 12.75 alone (its kerning depends on text outside it).
    const c = check(e, InlineItem.of("\u061C),\u201D", fonts[1]), PrepareOptions.init, 0);
    assert(c > 0, "case 3396 no longer reproduces");
    // Seed 0xDEE90001 (at 200,000 cases), real-font case 7161 (case seed 0xC9E0F3957F09CFE6), minimised: Roboto
    // 23 px at 47.8919; the run "\u201D\u201D\u201D;?" measured 40.40, 37.99 alone (its kerning depends on the
    // text after it).
    const d = check(e, InlineItem.of("”””;?“ָ", fonts[1]), PrepareOptions.init, 47.8919f);
    assert(d > 0, "case 7161 no longer reproduces");
}

@("text_layout.sharedGlyphs.fixedFace") @system
unittest
{
    auto e = new TextEngine;
    const font = Font(FontStack(e.fixedFace(500).value), 10);
    foreach (w; [0f, 7, 20, 1000])
        assert(check(e, InlineItem.of("the quick brown fox jumps", font), PrepareOptions.init, w) == 0,
            "a fixed face shapes nothing");
}
