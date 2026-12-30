/**
Prose in the dev shell's fonts, for the tests of `sparkles.ui_app.prose_fonts`
and of the paragraphs it sets.
*/
module sparkles.ui_app.prose_fonts_test;

version (unittest):

import sparkles.text_layout : FaceId, FaceRole, Font, FontStack, TextEngine;
import sparkles.ui.style : FontRole, TextStyle, TypeStep;
import sparkles.ui.theme : LineHeights;
import sparkles.ui_app.native_loop : CellFont, FallbackFont;
import sparkles.ui_app.prose_fonts;
import sparkles.ui.geometry : Size;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;
import sparkles.ui.wrap : TextSpan, TextWrap;

/// The cells `testFonts` is measured in.
enum testCell = Size(9, 18);

/// Prose in the shell's fonts; `real`, with every one of them to fall back to.
ProseFonts testFonts(in int[TypeStep.max + 1] steps = [18, 15, 16, 22],
    FallbackFont[] fallbacks = null, bool real_ = false) @system
{
    import std.path : buildPath;
    import std.process : environment;

    const dir = environment.get("SPARKLES_FONTS_PATH");
    assert(dir !is null, "SPARKLES_FONTS_PATH is unset: run inside `nix develop`");
    CellFont cell;
    cell.bytes = fontFile(dir.buildPath("DejaVuSansMono.ttf"));
    cell.fallbacks = real_ ? shellFonts() : fallbacks;
    cell.cellW = testCell.width;
    cell.cellH = testCell.height;
    ProseFonts f;
    f.bind([fontFile(dir.buildPath("NotoSans.ttf")), null, null, null], steps, cell);
    assert(f.store !is null);
    return f;
}

// A font file's bytes, read once for all the tests of the process: they run at
// the same time, and the shell's fonts are tens of megabytes.
private const(ubyte)[] fontFile(string path) @system
{
    import std.file : read;

    __gshared immutable(ubyte)[][string] files;
    synchronized
        return files.require(path, cast(immutable(ubyte)[]) read(path));
}

private FallbackFont[] shellFonts() @system
{
    import std.algorithm.searching : endsWith;
    import std.algorithm.sorting : sort;
    import std.file : dirEntries, SpanMode;
    import std.process : environment;

    string[] names;
    foreach (e; dirEntries(environment.get("SPARKLES_FONTS_PATH"), SpanMode.shallow))
        if (e.name.endsWith(".ttf"))
            names ~= e.name;
    FallbackFont[] all;
    foreach (name; names.sort)
        all ~= FallbackFont(fontFile(name), 18, 1);
    return all;
}

private WidgetTree prose(TypeStep step = TypeStep.body) @safe
{
    const body = TextStyle(fontRole: FontRole.body, typeStep: step);
    auto b = Builder();
    return b.finish(b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, textStyle: body, spans: [
        TextSpan("Prose with "), TextSpan("bold", textStyle: TextStyle(fontRole: FontRole.body, typeStep: step, bold: true)),
        TextSpan(" words and "), TextSpan("inline_code()", textStyle: TextStyle(fontRole: FontRole.code)),
        TextSpan(", long enough to take a few lines of its box."),
    ])));
}

@("ui.paragraph.host.setsProseInItsFaces")
@system unittest
{
    import std.math : abs;
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.layout : DelegateMeasure, layout;
    import sparkles.ui.style : Palette;

    auto f = testFonts();
    DelegateMeasure m;
    m.paragraphs = f.store;
    const tree = prose();
    const frames = layout(tree, Constraints(30, 99), m);
    float pitch(in LineHeights heights)
    {
        f.lineHeights(heights);
        auto laid = layout(tree, Constraints(30, 99), m);
        float first = -1;
        foreach (ref op; buildDisplayList(tree, laid, Palette.init, RgbColor.init, RgbColor.init, m))
            if (op.kind == OpKind.glyphRun)
            {
                if (first < 0)
                    first = op.glyphLine.top;
                else if (op.glyphLine.top > first)
                    return op.glyphLine.top - first;
            }
        assert(0, "one line");
    }
    assert(frames[0].rect.height > 1);
    // The face's own spacing until the theme gives the role a height, which is
    // then a multiple of the size: 18 px from ascender to descender.
    const own = pitch(LineHeights.init);
    assert(abs(own - 18) < 0.5, "NotoSans records no line gap");
    LineHeights roomy;
    roomy.of[FontRole.body] = 1.8;
    const themed = pitch(roomy);
    const size = themed / 1.8f;
    assert(themed > own && size > 12 && size < 14, "a multiple of the em, not of the span");

    const(ubyte)[][] faces;
    // Laid out again: other heights let go of what the first layout names.
    foreach (ref op; buildDisplayList(tree, layout(tree, Constraints(30, 99), m), Palette.init, RgbColor.init, RgbColor.init, m))
        if (op.kind == OpKind.glyphRun)
        {
            bool known;
            foreach (b; faces)
                known = known || b is op.glyphLine.face.bytes;
            if (!known)
                faces ~= op.glyphLine.face.bytes;
            assert(op.glyphLine.glyphs.length, "every run has glyphs");
        }
    assert(faces.length == 2, "prose in one file, bold on its weight axis, and code in the other");

    int codeSize(TypeStep step)
    {
        const t = prose(step);
        foreach (ref op; buildDisplayList(t, layout(t, Constraints(30, 99), m), Palette.init, RgbColor.init,
                RgbColor.init, m))
            if (op.kind == OpKind.glyphRun && op.glyphLine.text == "inline_code()")
                return op.glyphLine.face.size64;
        assert(0, "no code");
    }
    assert(codeSize(TypeStep.title) > codeSize(TypeStep.body) && codeSize(TypeStep.body) > codeSize(TypeStep.caption),
        "code is as large as the prose around it");
}

@("ui.paragraph.host.rebindingForgetsWhatWasSet")
@system unittest
{
    auto f = testFonts();
    cast(void) f.store.prepare(prose());
    auto old = f.store;
    old.budget = 1234;
    LineHeights heights;
    heights.of[FontRole.body] = 2;
    const id = old.prepare(prose())[0];
    f.lineHeights(LineHeights.init);
    assert(old.keep(id), "the heights they were set in");
    f.lineHeights(heights);
    assert(!old.keep(id), "others: whoever shows it lays it out again");
    f.bind([f.store.engine.face(FaceId(1)).bytes, null, null, null], [20, 20, 20, 20], CellFont.init);
    assert(f.store !is old && f.store.length == 0, "other sizes, other paragraphs");
    assert(f.store.budget == 1234, "the application's budget is kept");
    f.bind([null, null, null, null], [20, 20, 20, 20], CellFont.init);
    assert(f.store is null, "no face, no paragraphs");
}

@("ui.paragraph.host.opensOnlyTheFallbacksItsTextNeeds")
@system unittest
{
    // More faces than an engine has room for, as a desktop has: the fonts of
    // the shell, each many times over.
    auto all = shellFonts();
    const kinds = all.length;
    while (all.length <= TextEngine.maxFaces * 2)
        all ~= all[0 .. kinds];
    auto f = testFonts(fallbacks: all);

    const body = TextStyle(fontRole: FontRole.body);
    FontStack stackFor(string text) => f.fonts_.covering(f.fonts_.of(body).get.font.stack, text);
    size_t faces(string text) => stackFor(text).length;
    assert(faces("plain words, naïve ones") == 2, "the prose face and the cell font");
    const cjk = stackFor("語 and 語");
    assert(cjk.length == 3 && f.store.engine.face(cjk.faces[2]).coversCluster("語"));
    assert(stackFor("語 and 語") == cjk, "the same text, the same key");
    const emoji = stackFor("👍");
    assert(f.store.engine.face(emoji.faces[$ - 1]).role == FaceRole.emoji);
    assert(faces("\U000F0000") <= 3, "a scalar no face has asks for none twice");
}

@("ui.paragraph.host.setsEmphasisInItsStyle")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;

    // Four files, any four: each style is set in its own.
    const dir = environment.get("SPARKLES_FONTS_PATH");
    const(ubyte)[] file(string name) => cast(const(ubyte)[]) read(dir.buildPath(name));
    const cell = CellFont(bytes: file("DejaVuSansMono.ttf"), cellW: 9, cellH: 18);
    const(ubyte)[][4] files = [file("NotoSans.ttf"), null, file("MapleMono-NF-CN-Italic.ttf"),
        file("MapleMono-NF-CN-BoldItalic.ttf")];
    ProseFonts f;
    auto faceOf(bool bold, bool italic)
    {
        auto b = Builder();
        const id = f.store.prepare(b.finish(b.add(Widget(kind: WidgetKind.text, text: "word", wrap: TextWrap.greedy,
            textStyle: TextStyle(fontRole: FontRole.body, bold: bold, italic: italic)))))[0];
        return &f.store.engine.face(f.store.prepared(id).itemInfo[0].font.stack.faces[0]);
    }
    f.bind(files, [18, 15, 16, 22], cell);
    assert(faceOf(false, true).bytes is files[2] && faceOf(true, true).bytes is files[3]);
    assert(faceOf(true, false).bytes is files[0] && faceOf(true, false).coordinates.length == 1, "its weight axis");
    // Nothing slanted: bold still shows as bold.
    files[2] = files[3] = null;
    f.bind(files, [18, 15, 16, 22], cell);
    assert(faceOf(false, true).bytes is files[0] && faceOf(true, true).coordinates.length == 1);
}
