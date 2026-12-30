/**
A document's fonts: the outlines of the glyphs it shows, as Type 3 fonts.

A Type 3 font draws each character with a small program. The writer makes one
character per $(I cluster): the glyphs that together show one piece of text,
in the places shaping gave them. So a ligature, or a letter with its marks, is
one character that maps back to its text, in any script, and only what is
used is written. Fonts keep the em of the file they came from.

A glyph with a colour form (most emoji) is a picture: its bitmap as the font
holds it, or its colour layers drawn once, large. A glyph with neither that nor
an outline is drawn as a hollow box as wide as the glyph; its text is still
there to search and copy, and $(LREF FontSet.boxed) counts them.
*/
module sparkles.pdf.fonts;

import std.array : Appender, appender;

import sparkles.font.colour_raster : Colour, colourMeasure, ColourRegion, ColourSource, ColourWorkspace,
    rasterizeColourGlyph;
import sparkles.font.errors : FontError, FontErrorKind, Tag;
import sparkles.font.face : Face, openFace;
import sparkles.font.instance : Instance, instance, InstanceSize, UserCoordinate;
import sparkles.font.outlines : drawGlyph, OutlinePoint, OutlineSegment, OutlineWorkspace;
import sparkles.font.raster : RasterWorkspace;
import sparkles.font.tables : os2;
import sparkles.font.units : Ppem;

import sparkles.pdf.errors;
import sparkles.pdf.objects : ObjectId, ObjectWriter, putNumber, putTextString, rounded;

/// A font of one document.
struct FontId
{
    package ushort slot = ushort.max;
}

/// A glyph of a cluster: its id in its font, and its origin from the
/// cluster's, right and up, in ems.
struct ClusterGlyph
{
    uint glyph;
    float x = 0, y = 0;
}

/// What a cluster became: which of its font's parts, and the character in it.
package struct Coded
{
    uint part;
    ubyte code;
    /// How far showing it moves the pen, in ems.
    double advance;
}

// A glyph in its own colours, and where it stands from the pen, in font units.
private struct Picture
{
    uint width, height; // pixels
    const(ubyte)[] rgb, alpha;
    double left = 0, bottom = 0, wide = 0, tall = 0;
}

/// The fonts of one document.
package struct FontSet
{
    private static struct Character
    {
        const(ubyte)[] program;
        string text;
        int advance; // in font units
        bool boxed; // it draws a box as wide as its advance
    }
    private static struct Font
    {
        const(ubyte)[] bytes;
        uint index;
        const(UserCoordinate)[] coordinates;
        Instance instance;
        double em;
        bool pictures; // it has bitmap or colour glyphs
        Picture[] images;
        size_t[uint] imageOf; // by glyph; `noImage` for one that has none
        Character[] characters;
        uint[string] byKey;
        int[4] box = [int.max, int.max, int.min, int.min];
    }
    // One byte codes a character, so a font is written in parts of this many,
    // after the one no text uses (`writePart`).
    private enum partSize = 254;
    private enum noImage = size_t.max;

    private Font[] fonts_;
    private OutlineWorkspace workspace_;
    private size_t boxed_;

    @safe:

    /// Distinct clusters drawn as a box for want of an outline.
    size_t boxed() const => boxed_;

    PdfResult!FontId add(const(ubyte)[] bytes, uint index, scope const(UserCoordinate)[] coordinates)
    {
        foreach (i, ref const f; fonts_)
            if (f.bytes is bytes && f.index == index && f.coordinates == coordinates)
                return pdfOk(FontId(cast(ushort) i));
        if (fonts_.length == ushort.max)
            return pdfErr!FontId(PdfErrorKind.invalidArgument);
        auto face = openFace(bytes, index);
        if (face.hasError)
            return pdfErr!FontId(PdfErrorKind.fontUnreadable, face.error);
        if (!mayEmbed(face.value))
            return pdfErr!FontId(PdfErrorKind.embeddingRestricted);
        Font f = {bytes: bytes, index: index, coordinates: coordinates.dup, em: face.value.unitsPerEm};
        // The size changes no outline: they are read in font units.
        auto made = instance(face.value, InstanceSize.pixels(Ppem.fromInteger(16).value), f.coordinates);
        if (made.hasError)
            return pdfErr!FontId(PdfErrorKind.fontUnreadable, made.error);
        f.instance = made.value;
        foreach (tag; ["CBDT", "sbix", "COLR", "SVG ", "EBDT"])
            f.pictures |= face.value.has(Tag(tag));
        fonts_ ~= f;
        return pdfOk(FontId(cast(ushort) (fonts_.length - 1)));
    }

    bool holds(FontId id) const => id.slot < fonts_.length;

    /// The character for `glyphs` showing `text`, `advance` ems wide.
    Coded code(FontId id, scope const(ClusterGlyph)[] glyphs, scope const(char)[] text, double advance)
    {
        auto f = &fonts_[id.slot];
        const units = cast(int) rounded(advance * f.em);
        auto key = appender!string;
        foreach (g; glyphs)
        {
            import std.format : formattedWrite;

            key.formattedWrite!"%x,%x,%x;"(g.glyph, cast(int) rounded(g.x * f.em), cast(int) rounded(g.y * f.em));
        }
        key ~= text;
        uint at;
        const(uint)* known = key[] in f.byKey;
        if (known !is null && f.characters[*known].boxed && f.characters[*known].advance != units)
        {
            // An advance of its own changes nothing else a character draws.
            import std.format : formattedWrite;

            key.formattedWrite!"\0%x"(units);
            known = key[] in f.byKey;
        }
        if (known !is null)
            at = *known;
        else
        {
            const boxes = boxed_;
            const drawn = program(*f, glyphs, units);
            at = cast(uint) f.characters.length;
            f.byKey[key[]] = at;
            f.characters ~= Character(drawn, text.idup, units, boxed_ != boxes);
        }
        return Coded(at / partSize, cast(ubyte) (at % partSize + 2), f.characters[at].advance / f.em);
    }

    /// The number of parts of font `id` so far.
    uint parts(size_t slot) const => cast(uint) ((fonts_[slot].characters.length + partSize - 1) / partSize);
    size_t length() const => fonts_.length;

    // The program that draws `glyphs`: font units, one path, filled nonzero,
    // as overlapping contours of variable fonts need, and the pictures over it.
    private const(ubyte)[] program(ref Font f, scope const(ClusterGlyph)[] glyphs, int advance)
    {
        import std.format : formattedWrite;
        import std.string : representation;

        PathSink sink;
        auto pictures = appender!string;
        double[2] low = double.infinity, high = -double.infinity;
        size_t missing;
        foreach (g; glyphs)
        {
            sink.dx = rounded(g.x * f.em);
            sink.dy = rounded(g.y * f.em);
            const at = f.pictures ? imageFor(f, g.glyph) : noImage;
            if (at != noImage)
            {
                const p = &f.images[at];
                const double[2] corner = [sink.dx + p.left, sink.dy + p.bottom], size = [p.wide, p.tall];
                pictures ~= "q ";
                putNumber(pictures, size[0], 1);
                pictures ~= " 0 0 ";
                putNumber(pictures, size[1], 1);
                foreach (i; 0 .. 2)
                {
                    pictures ~= " ";
                    putNumber(pictures, corner[i], 1);
                    low[i] = corner[i] < low[i] ? corner[i] : low[i];
                    high[i] = corner[i] + size[i] > high[i] ? corner[i] + size[i] : high[i];
                }
                pictures.formattedWrite!" cm /I%d Do Q\n"(at);
                continue;
            }
            const before = sink.path[].length;
            const drawn = draw(f, g.glyph, sink);
            // Empty by design (a space, a joiner), or a picture we cannot draw?
            if (!drawn || sink.path[].length == before && f.pictures)
                ++missing;
        }
        if (missing && !sink.path[].length && !pictures[].length && advance > 0)
        {
            ++boxed_;
            box(sink, advance, f.em);
        }
        foreach (i; 0 .. 2)
        {
            low[i] = sink.low[i] < low[i] ? sink.low[i] : low[i];
            high[i] = sink.high[i] > high[i] ? sink.high[i] : high[i];
        }
        auto p = appender!string;
        putNumber(p, advance, 0);
        p ~= " 0 ";
        const any = sink.path[].length || pictures[].length;
        const int[4] b = any ? [floorUnit(low[0]), floorUnit(low[1]), ceilUnit(high[0]), ceilUnit(high[1])] : [0, 0, 0, 0];
        if (any)
            foreach (i; 0 .. 2)
            {
                f.box[i] = b[i] < f.box[i] ? b[i] : f.box[i];
                f.box[i + 2] = b[i + 2] > f.box[i + 2] ? b[i + 2] : f.box[i + 2];
            }
        // `d0` lets a character bring its own colours; under `d1` it has the text's.
        if (pictures[].length)
            p ~= "d0\n";
        else
        {
            foreach (v; b)
            {
                putNumber(p, v, 0);
                p ~= " ";
            }
            p ~= "d1\n";
        }
        if (sink.path[].length)
        {
            p ~= sink.path[];
            p ~= "f\n";
        }
        p ~= pictures[];
        return p[].representation;
    }

    // The colour form of `glyph`, among `f.images`; `noImage` when it has none
    // that can be read.
    private size_t imageFor(ref Font f, uint glyph)
    {
        if (const known = glyph in f.imageOf)
            return *known;
        auto made = picture(f, glyph);
        const at = made.width && made.height ? f.images.length : noImage;
        if (at != noImage)
            f.images ~= made;
        f.imageOf[glyph] = at;
        return at;
    }

    private Picture picture(ref Font f, uint glyph)
    {
        // A bitmap comes out at its own size, and layers at 160 pixels an em:
        // at 12 points that is 960 dots an inch.
        enum pixels = 160;
        ColourWorkspace ws;
        void outlines(size_t n)
        {
            ws.raster = RasterWorkspace(new OutlineSegment[2 * n], new OutlinePoint[n], new bool[n], new ushort[n / 4],
                null, null, new uint[n], new int[n], new int[n], new int[2][n]);
        }
        outlines(1024);
        auto ppem = Ppem.fromInteger(pixels).value;
        auto m = colourMeasure(f.instance, glyph, ppem, ws);
        for (size_t n = 2048; m.hasError && m.error.kind == FontErrorKind.limitExceeded && n <= 1 << 16; n *= 2)
        {
            outlines(n);
            m = colourMeasure(f.instance, glyph, ppem, ws);
        }
        if (m.hasValue && m.value.strikePpem)
        {
            ppem = Ppem.fromInteger(m.value.strikePpem).value;
            m = colourMeasure(f.instance, glyph, ppem, ws);
        }
        if (m.hasError || m.value.source == ColourSource.none || m.value.empty)
            return Picture.init;
        const g = m.value;
        ws.raster.accumulation = new float[g.accumulationNeeded];
        ws.raster.supersample = new ubyte[g.supersampleNeeded];
        ws.coverage = new ubyte[g.coverageNeeded];
        ws.inflated = new ubyte[g.inflatedNeeded];
        ws.image = new ubyte[g.imageNeeded];
        ws.zlib = new ubyte[g.zlibNeeded];
        const count = size_t(g.width) * g.height;
        auto rgba = new ubyte[4 * count];
        if (rasterizeColourGlyph(f.instance, glyph, ppem, 0, Colour(0, 0, 0, 255),
                ColourRegion(rgba, 4 * size_t(g.width), g.width, g.height), ws).hasError)
            return Picture.init;
        // The file keeps a colour and its opacity apart.
        auto rgb = new ubyte[3 * count], alpha = new ubyte[count];
        foreach (i; 0 .. count)
        {
            const a = alpha[i] = rgba[4 * i + 3];
            foreach (c; 0 .. 3)
            {
                const v = a ? (rgba[4 * i + c] * 255 + a / 2) / a : 0;
                rgb[3 * i + c] = cast(ubyte) (v > 255 ? 255 : v);
            }
        }
        const unit = f.em * ppem.denominator / ppem.numerator;
        return Picture(g.width, g.height, rgb, alpha, g.bearingX * unit, (g.bearingY - g.height) * unit,
            g.width * unit, g.height * unit);
    }

    // False when the font's data for the glyph does not decode.
    private bool draw(ref Font f, uint glyph, ref PathSink sink) @trusted
    {
        // The workspace's largest glyph is the format's; made once, on the heap.
        if (!workspace_.points.length)
        {
            enum n = 1 << 16;
            workspace_ = OutlineWorkspace(new OutlinePoint[n], new bool[n], new ushort[n], new uint[n + 4],
                new int[n + 4], new int[n + 4], new int[2][n + 4]);
        }
        const mark = sink.path[].length;
        const low = sink.low, high = sink.high;
        if (drawGlyph(f.instance, glyph, workspace_, sink).hasValue)
            return true;
        sink.path.shrinkTo(mark); // nothing of a glyph that failed halfway
        sink.low = low;
        sink.high = high;
        return false;
    }

    /// Writes every font; `numbers[slot][part]` are the objects reserved for them.
    void write(ref ObjectWriter w, scope const(ObjectId[])[] numbers) const
    {
        import std.format : format;

        foreach (slot, ref const f; fonts_)
        {
            // Its pictures, which its parts share.
            string images;
            foreach (i, ref const p; f.images)
            {
                const id = w.reserve, mask = w.reserve;
                enum entries = "/Type/XObject/Subtype/Image/Width %d/Height %d/BitsPerComponent 8";
                w.putStream(id, p.rgb, format!(entries ~ "/ColorSpace/DeviceRGB/SMask %d 0 R")(p.width, p.height, mask.number));
                w.putStream(mask, p.alpha, format!(entries ~ "/ColorSpace/DeviceGray")(p.width, p.height));
                images ~= format!"/I%d %d 0 R"(i, id.number);
            }
            foreach (part, id; numbers[slot])
            {
                const from = part * partSize;
                const to = from + partSize < f.characters.length ? from + partSize : f.characters.length;
                writePart(w, id, f, f.characters[from .. to], images);
            }
        }
    }

    private static void writePart(ref ObjectWriter w, ObjectId id, ref const Font f, in Character[] characters,
        string images)
    {
        import std.conv : text;
        import std.format : formattedWrite;
        import std.string : representation;

        auto d = appender!string;
        d ~= "<</Type/Font/Subtype/Type3/FontBBox[";
        foreach (v; f.box[0] == int.max ? [0, 0, 0, 0] : f.box[])
            d.formattedWrite!"%d "(v);
        d ~= "]/FontMatrix[";
        putNumber(d, 1 / f.em, 6);
        d ~= " 0 0 ";
        putNumber(d, 1 / f.em, 6);
        d.formattedWrite!" 0 0]/Resources<<%s>>/FirstChar 1/LastChar %d/Widths[%d "(
            images.length ? "/XObject<<" ~ images ~ ">>" : null, characters.length + 1, cast(int) (f.em / 2));
        foreach (ref const c; characters)
            d.formattedWrite!"%d "(c.advance);
        // Poppler and its kin guess a Type 3 font's size from the width of a
        // character named by a letter, half an em by its reckoning, and tell
        // words apart by that size. So the first character, which no text
        // uses, is one so named and so wide.
        const guide = w.reserve;
        d ~= "]/Encoding<</Type/Encoding/Differences[1/x";
        foreach (i; 0 .. characters.length)
            d.formattedWrite!"/c%d"(i + 2);
        d.formattedWrite!"]>>/CharProcs<</x %d 0 R"(guide.number);
        auto programs = new ObjectId[](characters.length);
        foreach (i, ref p; programs)
        {
            p = w.reserve;
            d.formattedWrite!"/c%d %d 0 R"(i + 2, p.number);
        }
        const unicode = w.reserve;
        d.formattedWrite!">>/ToUnicode %d 0 R>>"(unicode.number);
        w.put(id, d[]);
        w.putStream(guide, text(cast(int) (f.em / 2), " 0 0 0 0 0 d1\n").representation);
        foreach (i, ref const c; characters)
            w.putStream(programs[i], c.program);
        w.putStream(unicode, toUnicode(characters));
    }

    private static const(ubyte)[] toUnicode(in Character[] characters)
    {
        import std.algorithm : min;
        import std.format : formattedWrite;
        import std.string : representation;

        auto m = appender!string;
        m ~= "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
            ~ "/CIDSystemInfo<</Registry(Adobe)/Ordering(UCS)/Supplement 0>>def\n"
            ~ "/CMapName/Adobe-Identity-UCS def\n/CMapType 2 def\n"
            ~ "1 begincodespacerange\n<00><FF>\nendcodespacerange\n";
        // A block holds at most a hundred entries.
        for (size_t from; from < characters.length; from += 100)
        {
            const to = min(from + 100, characters.length);
            m.formattedWrite!"%d beginbfchar\n"(to - from);
            foreach (i; from .. to)
            {
                m.formattedWrite!"<%02X>"(i + 2);
                putTextString(m, characters[i].text, false);
                m ~= "\n";
            }
            m ~= "endbfchar\n";
        }
        m ~= "endcmap\nCMapName currentdict/CMap defineresource pop\nend\nend\n";
        return m[].representation;
    }
}

/**
Whether `face`'s `OS/2.fsType` lets a document carry its outlines. Its
embedding bits say installable (none set), editable, or preview and print; of
several, the most permissive holds. Refused are a font that is restricted,
one that allows only bitmaps, and one that may not be subset, for only the
glyphs used are written. A font without the table states no restriction.
*/
bool mayEmbed(scope const Face face) @safe pure nothrow @nogc
{
    const table = os2(face);
    if (table.hasError)
        return !face.has(Tag("OS/2")); // unreadable terms are no permission
    const bits = table.value.fsType;
    enum restricted = 0x2, previewPrint = 0x4, editable = 0x8, noSubsetting = 0x100, bitmapsOnly = 0x200;
    return !((bits & restricted) && !(bits & (previewPrint | editable))) && !(bits & (noSubsetting | bitmapsOnly));
}

// Receives an outline and writes PDF path operators, in tenths of a font unit.
private struct PathSink
{
    Appender!(char[]) path;
    double dx = 0, dy = 0;
    double[2] low = [double.infinity, double.infinity], high = [-double.infinity, -double.infinity];
    private double[2] at;

    @safe pure:

    void moveTo(OutlinePoint p) { point(p); op("m"); }
    void lineTo(OutlinePoint p) { point(p); op("l"); }
    void quadTo(OutlinePoint c, OutlinePoint p)
    {
        // The same curve as a cubic: PDF has no quadratic.
        const double[2] from = at, q = units(c), to = units(p);
        double[2] a, b;
        foreach (i; 0 .. 2)
        {
            a[i] = from[i] + (q[i] - from[i]) * 2 / 3;
            b[i] = to[i] + (q[i] - to[i]) * 2 / 3;
        }
        pair(a);
        pair(b);
        pair(to);
        op("c");
    }
    void cubicTo(OutlinePoint a, OutlinePoint b, OutlinePoint p) { point(a); point(b); point(p); op("c"); }
    void close() { path ~= "h\n"; }

    private double[2] units(OutlinePoint p) const => [p.xUnits + dx, p.yUnits + dy];
    private void point(OutlinePoint p) { pair(units(p)); }
    private void op(string name) { path ~= name; path ~= "\n"; }
    private void pair(in double[2] v)
    {
        foreach (i, c; v)
        {
            low[i] = c < low[i] ? c : low[i]; // control points bound the curve
            high[i] = c > high[i] ? c : high[i];
            putNumber(path, c, 1);
            path ~= " ";
        }
        at = v;
    }
}

// A hollow box over a glyph `advance` units wide: an outer edge one way
// around, an inner one the other, so filling leaves the rim.
private void box(ref PathSink sink, int advance, double em) @safe pure
{
    const pad = advance * 0.1, rim = em * 0.04, top = em * 0.7;
    const double[2] outer = [pad, advance - pad];
    if (outer[1] - outer[0] < 3 * rim)
        return;
    void rectangle(double x0, double y0, double x1, double y1, bool back)
    {
        const double[2][4] corners = [[x0, y0], [back ? x0 : x1, back ? y1 : y0], [x1, y1], [back ? x1 : x0, back ? y0 : y1]];
        foreach (i, c; corners)
        {
            sink.pair(c);
            sink.op(i ? "l" : "m");
        }
        sink.close();
    }
    sink.dx = sink.dy = 0;
    rectangle(outer[0], 0, outer[1], top, false);
    rectangle(outer[0] + rim, rim, outer[1] - rim, top - rim, true);
}

private int floorUnit(double v) @safe pure nothrow @nogc
{
    import std.math : floor;

    return cast(int) floor(v);
}

private int ceilUnit(double v) @safe pure nothrow @nogc
{
    import std.math : ceil;

    return cast(int) ceil(v);
}
