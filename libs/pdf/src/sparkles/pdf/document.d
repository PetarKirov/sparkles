/**
A document: pages of text, rectangles, lines and links, and an outline.

Positions are in points (1/72 inch) from the page's top left corner, down. A
caller shapes and places text itself and hands over clusters: glyphs, and the
text they show.
*/
module sparkles.pdf.document;

import std.array : Appender, appender;

import sparkles.font.instance : UserCoordinate;

import sparkles.pdf.errors;
import sparkles.pdf.fonts : ClusterGlyph, Coded, FontId, FontSet;
import sparkles.pdf.objects : ObjectId, ObjectWriter, putNumber, putTextString, rounded;

/// A colour, in sRGB.
struct Color
{
    ubyte r, g, b;
}

/// What a document says about itself.
struct DocumentOptions
{
    /// Its title, shown by readers; none when empty.
    string title;
    /// ditto
    string author;
    /// The language of its text (BCP 47); none when empty.
    string language;
    /// Whether streams are deflated. Off, a file can be read by eye.
    bool compress = true;
}

/// One cluster of text at a place: a letter, a ligature, a base with marks,
/// or (with no glyphs) a space.
struct TextCluster
{
    FontId font;
    /// Points per em.
    float size = 0;
    /// Where its pen starts, on the baseline.
    float x = 0, y = 0;
    /// How far the pen moves, in points.
    float advance = 0;
    /// Its glyphs. Borrowed for the call.
    const(ClusterGlyph)[] glyphs;
    /// The text it stands for; empty for what a reader should not copy.
    const(char)[] text;
}

/**
A document being written. `finish` returns the file; the same calls give the
same bytes.
*/
struct Document
{
    private static struct Page
    {
        ObjectId id;
        float width, height;
        Appender!string content;
        string annotations;
        // What the content stream has set.
        Color fill;
        ushort font = ushort.max;
        uint part;
        float size = 0;
        bool inText;
        double lineX = 0, lineY = 0; // the current text line's start
        double penX = 0;
        bool shown; // characters wait in `pending`
        Appender!string pending;
    }
    private static struct Heading
    {
        string title;
        uint level;
        size_t page;
        float y;
    }

    private DocumentOptions options_;
    private FontSet fonts_;
    private ObjectWriter writer_;
    private Page[] pages_;
    private Heading[] headings_;

    @disable this(this);

    @safe:

    /// Starts a document.
    this(DocumentOptions options)
    {
        options_ = options;
        writer_.compress = options.compress;
    }

    /**
    Adds a face of a font file, at `coordinates` for a variable one. The
    bytes are borrowed until `finish`. Adding the same again gives the same id.
    Fails with `embeddingRestricted` when the font's licence bits forbid it
    ($(REF mayEmbed, sparkles,pdf,fonts)).
    */
    PdfResult!FontId addFont(const(ubyte)[] bytes, uint index = 0, scope const(UserCoordinate)[] coordinates = null)
        => fonts_.add(bytes, index, coordinates);

    /// Starts a page, `width` by `height` points.
    PdfResult!size_t addPage(float width, float height)
    {
        // 14,400 points is the largest page the format promises.
        if (!(width > 0 && width <= 14_400 && height > 0 && height <= 14_400))
            return pdfErr!size_t(PdfErrorKind.invalidArgument);
        closeText();
        pages_ ~= Page(writer_.reserve, width, height);
        return pdfOk(pages_.length - 1);
    }

    /// The document's title, until `finish`.
    void title(string value) { options_.title = value; }

    /// Pages so far.
    size_t pageCount() const => pages_.length;

    /// Distinct clusters drawn as a box, for their fonts hold nothing of them that can be drawn.
    size_t boxedClusters() const => fonts_.boxed;

    /// Shows `t` on the last page.
    PdfResult!bool text(in TextCluster t, Color color = Color.init)
    {
        if (!pages_.length || !fonts_.holds(t.font) || !(t.size > 0 && t.size <= 14_400) || !finite(t.x)
            || !finite(t.y) || !finite(t.advance))
            return pdfErr!bool(PdfErrorKind.invalidArgument);
        foreach (g; t.glyphs)
            if (!finite(g.x) || !finite(g.y))
                return pdfErr!bool(PdfErrorKind.invalidArgument);
        const c = fonts_.code(t.font, t.glyphs, t.text, t.advance / t.size);
        auto p = &pages_[$ - 1];
        const y = p.height - t.y;
        if (p.fill != color)
        {
            closeText();
            setFill(*p, color);
        }
        if (!p.inText)
        {
            p.content ~= "BT\n";
            p.inText = true;
            p.lineX = p.lineY = 0;
            p.font = ushort.max;
        }
        const sameFont = p.font == t.font.slot && p.part == c.part && p.size == t.size;
        if (!sameFont || y != p.lineY || !p.shown)
        {
            flush(*p);
            if (!sameFont)
            {
                import std.format : formattedWrite;

                p.content.formattedWrite!"/F%d_%d "(t.font.slot, c.part);
                putNumber(p.content, t.size, 3);
                p.content ~= " Tf\n";
                p.font = t.font.slot;
                p.part = c.part;
                p.size = t.size;
            }
            // Relative to the line before: carry what rounding wrote, not what was asked.
            const dx = hundredths(t.x - p.lineX), dy = hundredths(y - p.lineY);
            putNumber(p.content, dx);
            p.content ~= " ";
            putNumber(p.content, dy);
            p.content ~= " Td\n";
            p.lineX += dx;
            p.lineY += dy;
            p.penX = p.lineX;
            p.pending ~= "[<";
            p.shown = true;
        }
        else
        {
            // A gap the characters' own widths leave, in thousandths of an em.
            const gap = rounded((p.penX - t.x) / t.size * 1000);
            if (gap)
            {
                p.pending ~= ">";
                putNumber(p.pending, gap, 0);
                p.pending ~= "<";
                p.penX -= gap * double(t.size) / 1000;
            }
        }
        {
            import std.format : formattedWrite;

            p.pending.formattedWrite!"%02X"(c.code);
        }
        p.penX += c.advance * t.size;
        return pdfOk(true);
    }

    /// Fills a rectangle on the last page.
    PdfResult!bool rectangle(float x, float y, float width, float height, Color color)
    {
        if (!pages_.length || !finite(x) || !finite(y) || !finite(width) || !finite(height))
            return pdfErr!bool(PdfErrorKind.invalidArgument);
        closeText();
        auto p = &pages_[$ - 1];
        if (p.fill != color)
            setFill(*p, color);
        foreach (v; [x, p.height - y - height, width, height])
        {
            putNumber(p.content, v);
            p.content ~= " ";
        }
        p.content ~= "re f\n";
        return pdfOk(true);
    }

    /// Makes a rectangle of the last page open `uri`.
    PdfResult!bool link(float x, float y, float width, float height, scope const(char)[] uri)
    {
        import std.algorithm.searching : canFind;
        import std.format : formattedWrite;
        import std.string : representation;

        if (!pages_.length || !finite(x) || !finite(y) || !finite(width) || !finite(height) || !uri.length)
            return pdfErr!bool(PdfErrorKind.invalidArgument);
        auto p = &pages_[$ - 1];
        auto a = appender!string;
        a ~= "<</Type/Annot/Subtype/Link/Border[0 0 0]/Rect[";
        foreach (v; [x, p.height - y - height, x + width, p.height - y])
        {
            putNumber(a, v);
            a ~= " ";
        }
        a ~= "]/A<</S/URI/URI(";
        foreach (char c; uri)
        {
            // What no URI holds (RFC 3986 §2) is percent-encoded; an escape
            // already there stays.
            if (c <= ' ' || c >= 0x7F || "\"<>\\^`{|}".representation.canFind(c))
                a.formattedWrite!"%%%02X"(cast(ubyte) c);
            else
            {
                if (c == '(' || c == ')')
                    a ~= '\\';
                a ~= c;
            }
        }
        a ~= ")>>>>";
        p.annotations ~= a[];
        return pdfOk(true);
    }

    /// Adds an entry to the document's outline, `level` 1 the outermost,
    /// that opens the last page at `y`.
    PdfResult!bool heading(scope const(char)[] title, uint level, float y)
    {
        if (!pages_.length || !level || !finite(y))
            return pdfErr!bool(PdfErrorKind.invalidArgument);
        headings_ ~= Heading(title.idup, level, pages_.length - 1, y);
        return pdfOk(true);
    }

    /// Writes the file. The document is done with afterwards.
    ubyte[] finish()
    {
        import std.format : format, formattedWrite;

        closeText();
        auto numbers = new ObjectId[][](fonts_.length);
        auto resources = appender!string;
        resources ~= "<</Font<<";
        foreach (slot, ref n; numbers)
            foreach (part; 0 .. fonts_.parts(slot))
            {
                n ~= writer_.reserve;
                resources.formattedWrite!"/F%d_%d %d 0 R"(slot, part, n[$ - 1].number);
            }
        resources ~= ">>>>";
        const shared_ = writer_.reserve, tree = writer_.reserve;
        writer_.put(shared_, resources[]);
        auto kids = appender!string;
        foreach (ref p; pages_)
        {
            kids.formattedWrite!"%d 0 R "(p.id.number);
            const content = writer_.reserve;
            auto d = appender!string;
            d.formattedWrite!"<</Type/Page/Parent %d 0 R/Resources %d 0 R/Contents %d 0 R/MediaBox[0 0 "(
                tree.number, shared_.number, content.number);
            putNumber(d, p.width);
            d ~= " ";
            putNumber(d, p.height);
            d ~= "]";
            if (p.annotations.length)
                d ~= "/Annots[" ~ p.annotations ~ "]";
            d ~= ">>";
            writer_.put(p.id, d[]);
            import std.string : representation;

            writer_.putStream(content, p.content[].representation);
        }
        writer_.put(tree, format!"<</Type/Pages/Count %d/Kids[%s]>>"(pages_.length, kids[]));
        fonts_.write(writer_, numbers);

        const root = writer_.reserve, info = writer_.reserve;
        auto catalog = appender!string;
        catalog.formattedWrite!"<</Type/Catalog/Pages %d 0 R"(tree.number);
        if (headings_.length)
            catalog.formattedWrite!"/Outlines %d 0 R/PageMode/UseOutlines"(writeOutline().number);
        if (options_.language.length)
        {
            catalog ~= "/Lang";
            putTextString(catalog, options_.language);
        }
        if (options_.title.length)
            catalog ~= "/ViewerPreferences<</DisplayDocTitle true>>";
        catalog ~= ">>";
        writer_.put(root, catalog[]);
        auto about = appender!string;
        about ~= "<</Producer(sparkles:pdf)";
        foreach (entry; [["/Title", options_.title], ["/Author", options_.author]])
            if (entry[1].length)
            {
                about ~= entry[0];
                putTextString(about, entry[1]);
            }
        about ~= ">>";
        writer_.put(info, about[]);
        return writer_.finish(root, info);
    }

    // The outline's tree: an entry's parent is the nearest one before it with
    // a lower level.
    private ObjectId writeOutline()
    {
        import std.format : formattedWrite;

        const root = writer_.reserve;
        const n = headings_.length;
        enum none = size_t.max;
        auto ids = new ObjectId[](n);
        auto parent = new size_t[](n), first = new size_t[](n + 1), last = new size_t[](n + 1);
        auto previous = new size_t[](n), next = new size_t[](n), below = new size_t[](n + 1);
        first[] = last[] = none;
        previous[] = next[] = none;
        foreach (i; 0 .. n)
        {
            ids[i] = writer_.reserve;
            size_t up = i ? i - 1 : none;
            while (up != none && headings_[up].level >= headings_[i].level)
                up = parent[up];
            parent[i] = up;
            const slot = up == none ? n : up;
            if (first[slot] == none)
                first[slot] = i;
            else
            {
                previous[i] = last[slot];
                next[last[slot]] = i;
            }
            last[slot] = i;
            // Every entry is open, so each counts for all above it.
            for (size_t a = up; a != none; a = parent[a])
                ++below[a];
            ++below[n];
        }
        foreach (i, ref const h; headings_)
        {
            auto d = appender!string;
            d ~= "<</Title";
            putTextString(d, h.title);
            d.formattedWrite!"/Parent %d 0 R/Dest[%d 0 R/XYZ null "(
                (parent[i] == none ? root : ids[parent[i]]).number, pages_[h.page].id.number);
            putNumber(d, pages_[h.page].height - h.y);
            d ~= " null]";
            if (previous[i] != none)
                d.formattedWrite!"/Prev %d 0 R"(ids[previous[i]].number);
            if (next[i] != none)
                d.formattedWrite!"/Next %d 0 R"(ids[next[i]].number);
            if (first[i] != none)
                d.formattedWrite!"/First %d 0 R/Last %d 0 R/Count %d"(ids[first[i]].number, ids[last[i]].number, below[i]);
            d ~= ">>";
            writer_.put(ids[i], d[]);
        }
        auto d = appender!string;
        d.formattedWrite!"<</Type/Outlines/First %d 0 R/Last %d 0 R/Count %d>>"(ids[first[n]].number,
            ids[last[n]].number, below[n]);
        writer_.put(root, d[]);
        return root;
    }

    private void closeText()
    {
        if (!pages_.length || !pages_[$ - 1].inText)
            return;
        flush(pages_[$ - 1]);
        pages_[$ - 1].content ~= "ET\n";
        pages_[$ - 1].inText = false;
    }

    private static void flush(ref Page p)
    {
        if (!p.shown)
            return;
        p.content ~= p.pending[];
        p.content ~= ">]TJ\n";
        p.pending = appender!string;
        p.shown = false;
    }

    private static void setFill(ref Page p, Color color)
    {
        foreach (c; [color.r, color.g, color.b])
        {
            putNumber(p.content, c / 255.0, 3);
            p.content ~= " ";
        }
        p.content ~= "rg\n";
        p.fill = color;
    }
}

private bool finite(float v) @safe pure nothrow @nogc => v > -1e6f && v < 1e6f;

private double hundredths(double v) @safe pure nothrow @nogc => rounded(v * 100) / 100.0;

@("pdf.document.refusals")
@safe unittest
{
    auto d = Document(DocumentOptions.init);
    assert(d.rectangle(0, 0, 1, 1, Color.init).error.kind == PdfErrorKind.invalidArgument); // no page
    assert(d.addPage(0, 10).error.kind == PdfErrorKind.invalidArgument);
    assert(d.addPage(float.nan, 10).error.kind == PdfErrorKind.invalidArgument);
    assert(d.addFont([1, 2, 3]).error.kind == PdfErrorKind.fontUnreadable);
    assert(d.addPage(100, 100).value == 0);
    assert(d.text(TextCluster(size: 10)).error.kind == PdfErrorKind.invalidArgument); // no font
    assert(d.link(0, 0, float.infinity, 1, "x").error.kind == PdfErrorKind.invalidArgument);
}

/// Shapes and links, readable by eye without compression.
@("pdf.document.shapesAndLinks")
@safe unittest
{
    import std.algorithm : canFind, count;

    auto d = Document(DocumentOptions(title: "T", compress: false));
    cast(void) d.addPage(200, 100).value;
    assert(d.rectangle(10, 20, 30, 40, Color(255, 0, 0)).hasValue);
    assert(d.rectangle(10, 70, 30, 1, Color(255, 0, 0)).hasValue);
    assert(d.link(10, 20, 30, 40, "https://example.org/a(b) é|%20").hasValue);
    assert(d.heading("One", 1, 0).hasValue && d.heading("Two", 2, 50).hasValue && d.heading("Three", 1, 60).hasValue);
    const file = () @trusted { return cast(string) d.finish; }();
    assert(file.canFind("1 0 0 rg\n10 40 30 40 re f\n10 29 30 1 re f\n")); // up from the bottom, colour set once
    assert(file.canFind(`/URI(https://example.org/a\(b\)%20%C3%A9%7C%20)`));
    assert(file.canFind("/Count 3>>") && file.count("/Count 1>>") == 1); // "Two" is under "One"
}
