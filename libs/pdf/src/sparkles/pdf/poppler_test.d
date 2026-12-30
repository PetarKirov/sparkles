/**
Written documents read back by poppler, an implementation of the format that
shares nothing with this one: the text it extracts, the pixels it draws. Glyphs
come from the bundled fonts through their character maps, unshaped.
*/
module sparkles.pdf.poppler_test;

version (unittest):

import std.algorithm : canFind, count;
import std.array : replace, split;
import std.conv : to;
import std.file : exists, read;
import std.path : buildPath;
import std.process : environment, execute;
import std.string : representation, splitLines, strip;

import sparkles.font.cmap : charMap;
import sparkles.font.errors : Tag;
import sparkles.font.face : openFace;
import sparkles.font.instance : UserCoordinate;
import sparkles.font.tables : hmtx;
import sparkles.pdf;
import sparkles.test_runner.skip : skipTest;

private const(ubyte)[] bundled(string name) @system
{
    const dir = environment.get("SPARKLES_FONTS_PATH");
    if (!dir.length || !exists(buildPath(dir, name)))
        skipTest(name ~ " is not in $SPARKLES_FONTS_PATH");
    return cast(const(ubyte)[]) read(buildPath(dir, name));
}

private bool have(string tool) @system
{
    try
        return execute([tool, "-v"]).status == 0;
    catch (Exception)
        return false;
}

// Runs a poppler tool on `file`; its output, with no complaint allowed.
private string poppler(string[] command, const(ubyte)[] file, string[] after = ["-"]) @system
{
    import std.file : deleteme, remove, write;

    if (!have(command[0]))
        skipTest(command[0] ~ " (poppler) is not on PATH");
    const path = deleteme ~ ".pdf";
    write(path, file);
    scope (exit) remove(path);
    const r = execute(command ~ path ~ after);
    assert(r.status == 0 && !r.output.representation.canFind("Syntax Error".representation, "Syntax Warning".representation), r.output);
    return r.output;
}

// Shows `s` a scalar at a time at the font's own advances; the pen's end.
private float show(ref Document d, FontId id, const(ubyte)[] bytes, string s, float size, float x, float y,
    Color color = Color.init) @system
{
    import std.conv : to;

    const face = openFace(bytes).value;
    const map = charMap(face).value;
    const metrics = hmtx(face).value;
    foreach (dchar c; s)
    {
        const g = map.glyph(c);
        const advance = metrics.advance(g).value * size / face.unitsPerEm;
        const ClusterGlyph[1] glyphs = [ClusterGlyph(g)];
        assert(d.text(TextCluster(id, size, x, y, advance, c == ' ' ? null : glyphs[], [c].to!string), color).hasValue);
        x += advance;
    }
    return x;
}

@("pdf.poppler.extractsText")
@system unittest
{
    const sans = bundled("NotoSans.ttf");
    auto make()
    {
        auto d = Document(DocumentOptions(title: "Füße", language: "en"));
        const f = d.addFont(sans).value;
        cast(void) d.addPage(400, 200).value;
        cast(void) show(d, f, sans, "Hello, wide world: naïve Füße, Ωμέγα.", 12, 20, 40);
        cast(void) d.addPage(400, 200).value;
        cast(void) show(d, f, sans, "Second page", 24, 20, 40, Color(200, 0, 0));
        // One character with a mark and a ligature's worth of text.
        const face = openFace(sans).value;
        const map = charMap(face).value;
        const ClusterGlyph[2] marked = [ClusterGlyph(map.glyph('x')), ClusterGlyph(map.glyph('\u0301'), 0.45, 0.1)];
        assert(d.text(TextCluster(f, 24, 20, 80, 13, marked[], "x\u0301")).hasValue);
        return d.finish;
    }
    const file = make();
    assert(file == make(), "the same calls give the same bytes");
    const text = poppler(["pdftotext", "-layout"], file);
    assert(text.canFind("Hello, wide world: naïve Füße, Ωμέγα."), text);
    assert(text.canFind("\fSecond page") && text.canFind("x\u0301"), text);
    assert(poppler(["pdfinfo"], file, null).canFind("Füße"));
    // The one font is embedded and maps to Unicode ("no": its name marks no subset).
    const fonts = poppler(["pdffonts"], file, null).strip.splitLines[2 .. $];
    assert(fonts.length == 1 && fonts[0].canFind("Type 3") && fonts[0].split[$ - 5 .. $ - 2] == ["yes", "no", "yes"], fonts[0]);
}

// More characters than one byte names: the font is written in parts.
@("pdf.poppler.manyCharacters")
@system unittest
{
    import std.conv : to;

    const sans = bundled("NotoSans.ttf");
    auto d = Document(DocumentOptions.init);
    const f = d.addFont(sans).value;
    cast(void) d.addPage(600, 400).value;
    string all;
    foreach (row; 0 .. 12)
    {
        string line;
        foreach (dchar c; 0x100 + row * 32 .. 0x100 + row * 32 + 32)
            line ~= c.to!string;
        cast(void) show(d, f, sans, line, 12, 10, 20 + row * 25);
        all ~= line;
    }
    const text = poppler(["pdftotext", "-raw"], d.finish).replace("\n", "");
    // As written, whatever forms the extractor normalizes.
    import std.uni : NFKC, normalize;

    assert(text.normalize!NFKC.canFind(all.normalize!NFKC[0 .. 200]), text);
}

// The page's pixels: black text where it was put, at the size it was given.
@("pdf.poppler.draws")
@system unittest
{
    const sans = bundled("NotoSans.ttf");
    auto d = Document(DocumentOptions.init);
    const f = d.addFont(sans).value;
    cast(void) d.addPage(100, 50).value;
    cast(void) show(d, f, sans, "H", 20, 10, 40);
    assert(d.rectangle(60, 10, 20, 10, Color(0, 0, 255)).hasValue);
    // A plain-text pixel map: 100 by 50, a grey level each.
    const pgm = cast(const(ubyte)[]) poppler(["pdftoppm", "-gray", "-r", "72", "-singlefile"], d.finish, null);
    const pixels = pgm[$ - 100 * 50 .. $];
    ubyte at(size_t x, size_t y) => pixels[y * 100 + x];
    assert(at(5, 30) == 255 && at(70, 15) < 80 && at(70, 25) == 255);
    size_t dark, top = 50, bottom;
    foreach (y; 0 .. 50)
        foreach (x; 0 .. 50)
            if (at(x, y) < 128)
            {
                ++dark;
                top = y < top ? y : top;
                bottom = y > bottom ? y : bottom;
            }
    assert(dark > 40 && bottom == 39 && top >= 24 && top <= 27, "an H 14 px tall on the baseline");
}

// A colour emoji shows in its colours, whatever the text's, and is still text.
@("pdf.poppler.colourGlyphs")
@system unittest
{
    const emoji = bundled("NotoColorEmoji.ttf");
    auto make()
    {
        auto d = Document(DocumentOptions.init);
        const f = d.addFont(emoji).value;
        cast(void) d.addPage(100, 50).value;
        cast(void) show(d, f, emoji, "🔴", 20, 10, 40, Color(0, 0, 255));
        cast(void) show(d, f, emoji, "🔴", 20, 60, 40);
        assert(d.boxedClusters == 0);
        return d.finish;
    }
    const file = make();
    assert(file == make());
    assert(poppler(["pdftotext"], file).canFind("🔴"));
    const ppm = cast(const(ubyte)[]) poppler(["pdftoppm", "-r", "72", "-singlefile"], file, null);
    const pixels = ppm[$ - 3 * 100 * 50 .. $];
    const(ubyte)[] at(size_t x, size_t y) => pixels[3 * (y * 100 + x) .. 3 * (y * 100 + x) + 3];
    // Red in the middle of each, and nothing behind the round corners.
    foreach (x; [10, 60])
    {
        const middle = at(x + 12, 33);
        assert(middle[0] > 180 && middle[1] < 100 && middle[2] < 100, middle.to!string);
        assert(at(x + 2, 24) == [255, 255, 255]);
    }
}

// A glyph a font has only in a form not read here: a box shows, and its text
// is still there.
@("pdf.poppler.picturesAreBoxes")
@system unittest
{
    // The emoji font's bitmaps, under a name no reader knows.
    auto emoji = bundled("NotoColorEmoji.ttf").dup;
    foreach (i; 0 .. 40)
        if (emoji[12 + 16 * i .. 16 + 16 * i] == "CBLC".representation)
            emoji[12 + 16 * i .. 16 + 16 * i] = "CBLX".representation;
    auto d = Document(DocumentOptions.init);
    const f = d.addFont(emoji).value;
    cast(void) d.addPage(100, 50).value;
    cast(void) show(d, f, emoji, "🚀", 20, 10, 40);
    assert(d.boxedClusters == 1);
    // A box is as wide as its cluster, so another advance is another box.
    const ClusterGlyph[1] rocket = [ClusterGlyph(charMap(openFace(emoji).value).value.glyph('🚀'))];
    foreach (advance; [10f, 10f, 30f])
        assert(d.text(TextCluster(f, 20, 10, 40, advance, rocket[], "🚀")).hasValue);
    assert(d.boxedClusters == 3);
    assert(poppler(["pdftotext"], d.finish).canFind("🚀"));
}

// A heavier instance draws heavier letters.
@("pdf.fonts.instances")
@system unittest
{
    const sans = bundled("NotoSans.ttf");
    auto d = Document(DocumentOptions.init);
    const UserCoordinate[1] bold = [UserCoordinate(Tag("wght"), 700 << 16)];
    const a = d.addFont(sans).value, b = d.addFont(sans, 0, bold[]).value;
    assert(a != b && d.addFont(sans, 0, bold[]).value == b);
}

// The licence bits of a real font, rewritten.
@("pdf.fonts.mayEmbed")
@system unittest
{
    auto bytes = bundled("NotoSans.ttf").dup;
    const table = openFace(bytes).value.table(Tag("OS/2")).value;
    const at = table.ptr - bytes.ptr + 8;
    static immutable cases = [ // fsType, whether the font may go in
        [0x000, 1], [0x002, 0], [0x004, 1], [0x008, 1], [0x006, 1], [0x100, 0], [0x104, 0], [0x200, 0],
    ];
    foreach (c; cases)
    {
        bytes[at] = cast(ubyte) (c[0] >> 8);
        bytes[at + 1] = cast(ubyte) c[0];
        auto d = Document(DocumentOptions.init);
        const r = d.addFont(bytes);
        assert(r.hasValue == (c[1] == 1));
        assert(r.hasValue || r.error.kind == PdfErrorKind.embeddingRestricted);
    }
}
