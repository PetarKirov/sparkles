/// The caller's font files, opened for measuring and for the document alike.
module sparkles.paged.fonts;

import sparkles.font.errors : Tag;
import sparkles.font.instance : axes, UserCoordinate;
import sparkles.paged.options;
import sparkles.pdf : Document, FontId, PdfErrorKind;
import sparkles.text_layout : FaceId, FaceRole, FontStack, TextEngine;

/// How text is styled.
enum Style : ubyte
{
    regular = 0,
    bold = 1,
    italic = 2,
    mono = 4, /// code: it has no bold or italic
    icon = 8, /// a mark from the icon font, alone
}

/// ditto
struct Faces
{
    /// By `Style` bits.
    FontStack[6] stacks;
    /// Whether there is an icon font.
    bool icons;
    /// The document's font for each face.
    FontId[FaceId] written;

    /// The faces text in `style` is set in, best first.
    FontStack of(uint style) const @safe pure nothrow @nogc
        => stacks[style & Style.icon ? 5 : style & Style.mono ? Style.mono : style];

    /// Opens `fonts` in `engine` and adds them to `document`.
    PagedResult!bool open(ref TextEngine engine, ref Document document, in PageFonts fonts, ref ExportReport report)
    {
        import sparkles.font.face : openFace;

        // Opens one file; `name` null for a fallback, which may be passed over.
        PagedResult!FaceId face(in FontFile file, string name)
        {
            const added = document.addFont(file.bytes, file.index, file.coordinates);
            if (added.hasError)
                return pagedErr!FaceId(added.error.kind == PdfErrorKind.embeddingRestricted
                    ? PagedErrorKind.embeddingRestricted : PagedErrorKind.fontUnreadable, name);
            const opened = engine.openFace(file.bytes, file.index, file.coordinates,
                file.emoji ? FaceRole.emoji : FaceRole.text);
            if (opened.hasError)
                return pagedErr!FaceId(PagedErrorKind.fontUnreadable, name);
            written[opened.value] = added.value;
            return pagedOk(FaceId(opened.value.value));
        }

        const(FaceId)[] others;
        foreach (ref const f; fonts.fallbacks)
        {
            // A stack holds eight: the style's own, code's or the text's, and these.
            const r = others.length < FontStack.capacity - 2 ? face(f, null)
                : pagedErr!FaceId(PagedErrorKind.fontUnreadable);
            if (r.hasError)
                ++report.skippedFonts;
            else
                others ~= r.value;
        }
        FaceId[4] text;
        static immutable names = ["regular", "bold", "italic", "bold italic"];
        foreach (style, ref const own; [fonts.regular, fonts.bold, fonts.italic, fonts.boldItalic])
        {
            auto r = own.bytes.length || style == 0 ? face(own, names[style])
                : face(styled(fonts, style), names[style]);
            if (r.hasError)
                return pagedErr!bool(r.error.kind, r.error.font);
            text[style] = r.value;
        }
        auto mono = text[0];
        if (fonts.mono.bytes.length)
        {
            const r = face(fonts.mono, "mono");
            if (r.hasError)
                return pagedErr!bool(r.error.kind, r.error.font);
            mono = r.value;
        }
        if (fonts.icons.bytes.length)
        {
            const r = face(fonts.icons, null);
            icons = r.hasValue;
            if (icons)
                stacks[5] = FontStack(r.value);
            else
                ++report.skippedFonts;
        }
        // Code's face comes last for text: many hold monospaced letters of a
        // script that a fallback has properly spaced.
        foreach (style; 0 .. 4)
            stacks[style] = FontStack(text[style] ~ (others ~ mono));
        stacks[Style.mono] = FontStack(mono ~ (text[0] ~ others));
        return pagedOk(true);
    }

    // The nearest file to a style that has none, at its own axes.
    private static const(FontFile) styled(return scope const ref PageFonts fonts, size_t style)
    {
        import sparkles.font.face : openFace;

        const bold = (style & Style.bold) != 0, italic = (style & Style.italic) != 0;
        const fromItalic = italic && fonts.italic.bytes.length;
        const base = fromItalic ? fonts.italic : fonts.regular;
        FontFile file = {bytes: base.bytes, index: base.index};
        UserCoordinate[] at = base.coordinates.dup;
        const opened = openFace(file.bytes, file.index);
        bool slanted, heavy;
        if (opened.hasValue)
            foreach (a; axes(opened.value))
            {
                if (a.hasError)
                    continue;
                const axis = a.value;
                if (bold && axis.axisTag == Tag("wght") && axis.maxValue > axis.defaultValue)
                {
                    enum seven = 700 << 16;
                    at ~= UserCoordinate(axis.axisTag, axis.maxValue < seven ? axis.maxValue : seven);
                    heavy = true;
                }
                else if (italic && !fromItalic && !slanted && axis.axisTag == Tag("ital"))
                {
                    at ~= UserCoordinate(axis.axisTag, axis.maxValue);
                    slanted = true;
                }
                else if (italic && !fromItalic && !slanted && axis.axisTag == Tag("slnt"))
                {
                    at ~= UserCoordinate(axis.axisTag, axis.minValue); // negative leans right
                    slanted = true;
                }
            }
        // Weight matters more than slant where one file has neither axis.
        if (bold && !heavy && fonts.bold.bytes.length)
            return fonts.bold;
        file.coordinates = at;
        return file;
    }
}
