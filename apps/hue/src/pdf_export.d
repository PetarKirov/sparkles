/**
`hue export`: a Markdown file set on pages and written as PDF
(`sparkles:paged`). What is hue's here is finding things: the font files, faces
for the characters those lack, and the colours of code.
*/
module pdf_export;

import std.algorithm.searching : canFind;
import std.conv : text;
import std.file : exists, read, readText;
import std.path : baseName, setExtension;
import std.stdio : stderr;

import sparkles.font.instance : UserCoordinate;
import sparkles.paged;
import sparkles.raylib_text.font_discovery : FontSources;
import sparkles.syntax.ts.registry : GrammarRegistry;

import cli : ExportCmd, Paper;

/// Runs `hue export`; the exit status.
int runExport(in ExportCmd cmd, ref GrammarRegistry registry) @system
{
    import std.file : write;

    int fail(Parts...)(Parts parts)
    {
        stderr.writeln("hue: ", parts);
        return 1;
    }

    try
    {
        import sparkles.syntax.md.include : expandIncludesFromDisk;
        import sparkles.syntax.md.model : extractMarkdown;

        const source = expandIncludesFromDisk(readText(cmd.path), cmd.path);
        if (registry.grammar("markdown").hasError)
            return fail("no Markdown grammar is installed");
        auto doc = extractMarkdown(registry, source);

        auto sources = fontSources();
        FaceFiles files;
        if (!findFaces(cmd.textFont, sources, files.regular, files.bold, files.italic, files.boldItalic))
            return fail("no font named '", cmd.textFont, "'");
        string bold, italic, boldItalic;
        if (!findFaces(cmd.codeFont, sources, files.mono, bold, italic, boldItalic))
            return fail("no font named '", cmd.codeFont, "'");
        auto fonts = files.load(source, sources);

        PageOptions options = {justify: !cmd.ragged};
        if (cmd.paper == Paper.letter)
            options = letterPage(options);
        auto highlighter = CodeColors(&registry, cmd.codeTheme);
        if (!highlighter.found)
            return fail("no theme named '", cmd.codeTheme, "'");
        options.highlight = &highlighter.spans;

        const made = exportPdf(doc, fonts, options);
        if (made.hasError)
            return fail(explained(made.error, files));
        const target = cmd.outPath.length ? cmd.outPath : cmd.path.baseName.setExtension("pdf");
        write(target, made.value.file);
        said(target, made.value.report);
        return 0;
    }
    catch (Exception e)
        return fail(e.msg);
}

private string explained(in PagedError e, in FaceFiles files)
{
    const file = e.font == "bold" ? files.bold : e.font == "italic" ? files.italic
        : e.font == "bold italic" ? files.boldItalic : e.font == "mono" ? files.mono : files.regular;
    final switch (e.kind)
    {
    case PagedErrorKind.fontUnreadable: return text("the font ", file, " cannot be read");
    case PagedErrorKind.embeddingRestricted: return text("the licence of ", file, " forbids embedding it in a document");
    case PagedErrorKind.invalidPage: return "the page leaves no room for text";
    case PagedErrorKind.notSet: return "a paragraph is too long to set";
    }
}

private void said(string target, in ExportReport r)
{
    stderr.writeln("hue: wrote ", target, ", ", r.pages, r.pages == 1 ? " page" : " pages");
    if (r.images)
        stderr.writeln("  ", r.images, " image(s) shown as their description");
    if (r.htmlBlocks)
        stderr.writeln("  ", r.htmlBlocks, " block(s) of raw HTML left out");
    if (r.boxed)
        stderr.writeln("  ", r.boxed, " character(s) no font can show drawn as a box");
    if (r.skippedFonts)
        stderr.writeln("  ", r.skippedFonts, " fallback font(s) passed over");
}

// hue's own fonts where it was installed with them, so a document looks the
// same on every machine.
private FontSources fontSources() @safe
{
    import std.process : environment;

    FontSources s;
    const dir = environment.get("SPARKLES_FONTS_PATH");
    if (dir.length && dir.exists)
        s.dirs = [dir];
    s.useSystemFontDb = s.dirs.length == 0;
    return s;
}

// A family's files, from `sources`, else from the system's fonts.
private bool findFaces(string family, FontSources sources, out string regular, out string bold, out string italic,
    out string boldItalic) @system
{
    import sparkles.raylib_text.font_resolve : resolveUiFace;

    if (!sources.useSystemFontDb && resolveUiFace(family, sources, regular, bold, italic, boldItalic))
        return true;
    if (!resolveUiFace(family, FontSources.init, regular, bold, italic, boldItalic))
        return false;
    // The system answers with its nearest font for a family it lacks.
    if (regular != family)
        stderr.writeln("hue: '", family, "' is ", regular, " here");
    return true;
}

private struct FaceFiles
{
    string regular, bold, italic, boldItalic, mono;

    /// The files read, with a face for each character of `source` the text's lacks.
    PageFonts load(string source, FontSources sources) const @system
    {
        import sparkles.raylib_text.font_resolve : systemFallbackFacePaths;

        static FontFile file(string path)
            => path.length ? FontFile(cast(const(ubyte)[]) read(path)) : FontFile.init;

        PageFonts f = {file(regular), file(bold), file(italic), file(boldItalic), file(mono)};
        string nerd, plain, emoji;
        systemFallbackFacePaths(regular, sources, nerd, plain, emoji);
        f.icons = file(nerd);
        f.fallbacks = covering(source, f.regular, regular, sources);
        return f;
    }
}

/**
Font files, at most as many as a document takes, for the characters of
`source` that `own`, the text's font, lacks: of the installed fonts the one
with the most of them, then the one with the most of the rest. A monospaced
one is asked last, for its letters are spaced for a grid.
*/
private const(FontFile)[] covering(string source, in FontFile own, string ownPath, FontSources sources) @system
{
    import std.algorithm.iteration : filter;
    import std.array : array;
    import std.mmfile : MmFile;
    import sparkles.base.text.html : characterReference;
    import sparkles.font.cmap : charMap;
    import sparkles.font.face : openFace;
    import sparkles.raylib_text.font_resolve : scriptFallbackFacePaths, systemFallbackFacePaths;

    // Those of `wanted` that the face at `bytes` has.
    static dchar[] had(const(ubyte)[] bytes, const(dchar)[] wanted)
    {
        auto face = openFace(bytes, 0);
        if (face.hasError)
            return null;
        auto map = charMap(face.value);
        return map.hasError ? null : wanted.filter!(c => map.value.glyph(c) != 0).array.dup;
    }

    bool[dchar] seen;
    dchar[] missing;
    void want(dchar c)
    {
        // Not the controls and joiners, which no font need have.
        if (c >= 0xA0 && c != '\u00AD' && !(c >= '\u200B' && c <= '\u200F') && !(c >= '\u2028' && c <= '\u202E')
            && !(c >= '\u2060' && c <= '\u206F') && !(c >= '\uFE00' && c <= '\uFE0F') && c != '\uFEFF' && c !in seen)
        {
            seen[c] = true;
            missing ~= c;
        }
    }
    foreach (size_t i, dchar c; source)
    {
        want(c);
        if (c == '&') // `&rarr;` wants an arrow
        {
            const r = characterReference(source[i .. $]);
            foreach (said; r.chars[0 .. r.count])
                want(said);
        }
    }
    const covered = had(own.bytes, missing);
    missing = missing.filter!(c => !covered.canFind(c)).array;
    const(FontFile)[] found;
    if (!missing.length)
        return found;

    static struct Candidate { string path; dchar[] has; bool mono; }
    string nerd, plain, emoji;
    systemFallbackFacePaths(ownPath, sources, nerd, plain, emoji);
    auto paths = scriptFallbackFacePaths(sources, [ownPath]);
    if (emoji.length && !paths.canFind(emoji))
        paths ~= emoji;
    Candidate[] candidates;
    foreach (path; paths)
        try
        {
            scope file = new MmFile(path);
            if (auto has = had(cast(const(ubyte)[]) file[], missing))
                candidates ~= Candidate(path, has, path.baseName.canFind("Mono"));
        }
        catch (Exception) { /* a file that cannot be read has nothing */ }

    while (missing.length && found.length < 6)
    {
        size_t best = size_t.max, most;
        foreach (i, ref c; candidates)
        {
            c.has = c.has.filter!(x => missing.canFind(x)).array;
            if (c.has.length && (best == size_t.max || !c.mono && candidates[best].mono
                    || c.mono == candidates[best].mono && c.has.length > most))
            {
                best = i;
                most = c.has.length;
            }
        }
        if (best == size_t.max)
            break;
        const chosen = candidates[best];
        auto bytes = cast(const(ubyte)[]) read(chosen.path);
        found ~= FontFile(bytes, 0, regularWeight(bytes), chosen.path == emoji);
        missing = missing.filter!(x => !chosen.has.canFind(x)).array;
    }
    return found;
}

// Where a variable face is regular: some start at their thinnest.
private const(UserCoordinate)[] regularWeight(const(ubyte)[] bytes) @system
{
    import sparkles.font.errors : Tag;
    import sparkles.font.face : openFace;
    import sparkles.font.instance : axes;

    enum regular = 400 << 16; // 16.16
    auto face = openFace(bytes, 0);
    if (face.hasValue)
        foreach (a; axes(face.value))
            if (a.hasValue && a.value.axisTag == Tag("wght") && a.value.defaultValue != regular
                && a.value.minValue <= regular && a.value.maxValue >= regular)
                return [UserCoordinate(a.value.axisTag, regular)];
    return null;
}

// Colours code as hue does, in a light theme.
private struct CodeColors
{
    import sparkles.base.buffer : SharedBuffer;
    import sparkles.syntax : HighlightEvent, LabelSet, ResolvedTheme, resolveTheme;
    import sparkles.syntax.ts.injection : TsConfigCache;

    bool found;
    private ResolvedTheme theme;
    private TsConfigCache cache;

    this(GrammarRegistry* registry, string themeName) @system
    {
        import sparkles.ui.theme_file : themeNamed;

        auto named = themeNamed(themeName);
        if (named.hasError)
            return;
        const labels = LabelSet.standard();
        theme = resolveTheme(*named.value, labels);
        cache = TsConfigCache.create(registry, labels);
        found = true;
    }

    const(CodeSpan)[] spans(scope const(char)[] language, scope const(char)[] code) @system
    {
        import sparkles.base.term_color : RgbColor, toRgb;
        import sparkles.pdf : Color;
        import sparkles.syntax.event : byStyledSpan;
        import sparkles.syntax.ts.highlighter : highlightInjected;

        SharedBuffer!HighlightEvent events;
        if (!language.length || highlightInjected(cache, language.idup, code, events).hasError)
            return null;
        const(CodeSpan)[] out_;
        const plain = toRgb(theme.defaults.fg, RgbColor(26, 28, 31));
        foreach (s; events[].byStyledSpan)
        {
            const c = toRgb(theme[s.label].fg, plain);
            if (c != plain)
                out_ ~= CodeSpan(s.start, s.end, Color(c.r, c.g, c.b));
        }
        return out_;
    }
}

@("export.covering.onlyWhatIsMissing")
@system unittest
{
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.test_runner.skip : skipTest;

    auto sources = fontSources();
    if (sources.useSystemFontDb)
        skipTest("$SPARKLES_FONTS_PATH is unset");
    FaceFiles files;
    string none;
    assert(findFaces("Noto Sans", sources, files.regular, files.bold, files.italic, files.boldItalic));
    assert(files.regular.baseName == "NotoSans.ttf" && files.italic.baseName == "NotoSans-Italic.ttf");
    assert(findFaces("DejaVu Sans Mono", sources, files.mono, none, none, none));
    assert(files.load("plain, déjà vu — Ελληνικά", sources).fallbacks.length == 0);
    assert(files.load("مرحبا", sources).fallbacks.length == 1);
    assert(files.load("&#x645; or &nbsp;", sources).fallbacks.length == 1);
    assert(files.load("", sources).icons.bytes.length, "a Nerd Font is bundled");
    const both = files.load("مرحبا 春 🚀", sources).fallbacks;
    assert(both.length == 3);
    size_t emoji, weighted;
    foreach (ref const f; both)
    {
        emoji += f.emoji;
        weighted += f.coordinates.length;
    }
    // The CJK face starts thin and is asked for its regular weight.
    assert(emoji == 1 && weighted == 1);
}
