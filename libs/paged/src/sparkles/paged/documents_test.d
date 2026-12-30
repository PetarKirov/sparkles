/**
Whole documents, set in the bundled fonts and read back by poppler: what a
reader can copy out of them, and in what order.
*/
module sparkles.paged.documents_test;

version (unittest):

import std.algorithm : all, canFind, count, countUntil, filter, map, startsWith;
import std.array : array, join, replicate, split;
import std.conv : text;
import std.file : exists, read;
import std.path : buildPath;
import std.process : environment, execute;
import std.string : indexOf, lineSplitter, strip;

import sparkles.paged;
import sparkles.pdf : Color;
import sparkles.syntax.md.model : extractMarkdown, MdDoc;
import sparkles.syntax.ts.registry : GrammarRegistry;
import sparkles.test_runner.skip : skipTest;

private const(ubyte)[] bundled(string name) @system
{
    const dir = environment.get("SPARKLES_FONTS_PATH");
    if (!dir.length || !exists(buildPath(dir, name)))
        skipTest(name ~ " is not in $SPARKLES_FONTS_PATH");
    return cast(const(ubyte)[]) read(buildPath(dir, name));
}

private PageFonts fonts() @system
{
    PageFonts f = {regular: FontFile(bundled("NotoSans.ttf")), mono: FontFile(bundled("DejaVuSansMono.ttf")),
        fallbacks: [FontFile(bundled("NotoSansArabic.ttf")), FontFile(bundled("NotoColorEmoji.ttf"), emoji: true)],
        icons: FontFile(bundled("FiraCodeNerdFontMono-Regular.ttf"))};
    return f;
}

private MdDoc parsed(string source) @system
{
    auto registry = GrammarRegistry.fromEnvironment();
    if (registry.grammar("markdown").hasError)
        skipTest("no Markdown grammar: $SPARKLES_TS_GRAMMAR_PATH is unset");
    return extractMarkdown(registry, source);
}

// The text of each page, as poppler reads it in drawing order.
private string[] pagesOf(const(ubyte)[] file) @system
{
    import std.file : deleteme, remove, write;

    const path = deleteme ~ ".pdf";
    write(path, file);
    scope (exit) remove(path);
    try
    {
        const r = execute(["pdftotext", "-raw", path, "-"]);
        assert(r.status == 0 && !r.output.canFind("Syntax Error", "Syntax Warning"), r.output);
        auto pages = r.output.split('\f');
        return pages[0 .. $ - 1]; // each page ends with a form feed
    }
    catch (Exception)
    {
        skipTest("pdftotext (poppler) is not on PATH");
        assert(0);
    }
}

// Words with one space between them; soft hyphens gone, and the direction
// marks poppler puts around right-to-left words.
private string flowed(string s) @system
    => s.filter!(c => c != '\u00AD' && !(c >= '\u202A' && c <= '\u202E')).text.split.join(" ");

@("paged.documents.everyBlock")
@system unittest
{
    enum source = `# A small document

It has *emphasis*, **weight**, ~~regret~~, ` ~ "`code spans`" ~ ` and a
[link](https://example.org/x), over two source lines.

3. three
4. four
    - nested

- [x] done
- [ ] open

> [!NOTE]
> Quoted advice.

| Name | Size |
| ---- | ---: |
| one  |    1 |
| two  |   22 |

` ~ "```d\nvoid main()\n{\n\twriteln(\"hi\");\n}\n```" ~ `

    indented {
        more

<div>raw</div>

![A chart](chart.png)

مرحبا بالعالم and 🚀.

R&amp;D, a&nbsp;&lt;tag&gt; and &nosuch;.
`;
    auto doc = parsed(source);
    CodeSpan[] highlight(scope const(char)[] language, scope const(char)[] code) @system
    {
        if (language != "d")
            return null;
        assert(code.startsWith("void main()"));
        return [CodeSpan(0, 4, Color(200, 0, 0))];
    }
    PageOptions options = {highlight: &highlight};
    const made = exportPdf(doc, fonts, options).value;
    assert(made.file == exportPdf(doc, fonts, options).value.file, "the same input gives the same bytes");
    assert(made.report.pages == 1 && made.report.htmlBlocks == 1 && made.report.images == 1 && made.report.boxed == 0);
    const page = flowed(pagesOf(made.file)[0]);
    foreach (part; ["A small document", "It has emphasis, weight, regret, code spans and a link, over two source lines.",
            "Note", "Quoted advice.", "Name Size", "one 1", "two 22", "void main()", "writeln(\"hi\");",
            "indented { more", "[image: A chart]", "مرحبا بالعالم", "🚀",
            "R&D, a <tag> and &nosuch;.", "1 / 1"])
        assert(page.canFind(part), text(part, " is not in ", page));
    foreach (part; ["3.", "three", "4.", "four", "–", "nested", "[x]", "done", "[ ]", "open"])
        assert(page.canFind(part), text(part, " is not in ", page));
    assert(!page.canFind("raw"));
    // Reading order is the document's.
    assert(page.indexOf("nested") < page.indexOf("done") && page.indexOf("done") < page.indexOf("Quoted"));
}

@("paged.documents.pagesBreakWell")
@system unittest
{
    string source = "# Long\n\n";
    enum sentence = "The quick brown fox jumps over the lazy dog while seventeen wizards file their paperwork. ";
    foreach (i; 0 .. 30)
        source ~= text("## Section ", i, "\n\n", sentence.replicate(1 + i * 7 % 9), "\n\n");
    source ~= "| Left | Right |\n| --- | --- |\n";
    foreach (i; 0 .. 60)
        source ~= text("| row ", i, " | value |\n");
    const made = exportPdf(parsed(source), fonts).value;
    const pages = pagesOf(made.file);
    assert(pages.length == made.report.pages && pages.length > 4);
    size_t heads;
    foreach (n, page; pages)
    {
        const lines = page.lineSplitter.map!strip.filter!(l => l.length).array;
        assert(lines[$ - 1] == text(n + 1, " / ", pages.length));
        assert(!lines[$ - 2].startsWith("Section"), "a heading ends no page");
        heads += lines.count("Left Right");
    }
    // Every word once, in order, whatever page it is on.
    string all;
    foreach (page; pages)
        all ~= page;
    foreach (i; 0 .. 30)
        assert(all.canFind(text("Section ", i, "\n")));
    assert(all.flowed.count("seventeen wizards") >= 30 && heads >= 2, "a table's head stands on each of its pages");
    foreach (i; 0 .. 60)
        assert(all.canFind(text("row ", i, " value")));
}

@("paged.documents.narrowAndEmpty")
@system unittest
{
    // A page too narrow for its words still holds every letter.
    PageOptions narrow = {width: 120, height: 200, margin: 10, pageNumbers: false};
    const made = exportPdf(parsed("Pneumonoultramicroscopicsilicovolcanoconiosis\n\n| a | incomprehensibilities |\n|-|-|\n| b | c |\n"),
        fonts, narrow).value;
    const letters = pagesOf(made.file).join.filter!(c => c > ' ').text;
    assert(letters.canFind("Pneumonoultramicroscopicsilicovolcanoconiosis") && letters.canFind("bc"), letters);

    // Nor is a cell of more columns than there is room for off the page.
    import std.array : replicate;
    const wide = exportPdf(parsed("|" ~ "x|".replicate(50) ~ "\n|" ~ "-|".replicate(50) ~ "\n|" ~ "y|".replicate(50) ~ "\n"), fonts).value;
    const cells = pagesOf(wide.file).join;
    assert(cells.filter!(c => c == 'x').count == 50 && cells.filter!(c => c == 'y').count == 50, cells);

    assert(exportPdf(parsed(""), fonts).value.report.pages == 1);
    PageOptions none = {margin: 400};
    assert(exportPdf(parsed("x"), fonts, none).error.kind == PagedErrorKind.invalidPage);
    PageFonts bad = fonts;
    bad.mono = FontFile([1, 2, 3]);
    const refused = exportPdf(parsed("x"), bad);
    assert(refused.error.kind == PagedErrorKind.fontUnreadable && refused.error.font == "mono");
}

@("paged.documents.rightToLeft")
@system unittest
{
    import std.file : deleteme, remove, write;
    import std.regex : matchAll, regex;
    import std.conv : to;

    // A short paragraph read from the right ends at the right margin.
    PageOptions options = {pageNumbers: false};
    const path = deleteme ~ ".pdf";
    write(path, exportPdf(parsed("مرحبا بالعالم\n"), fonts, options).value.file);
    scope (exit) remove(path);
    string boxes;
    try
        boxes = execute(["pdftotext", "-bbox", path, "-"]).output;
    catch (Exception)
        skipTest("pdftotext (poppler) is not on PATH");
    float right = 0;
    foreach (m; boxes.matchAll(regex(`xMax="([0-9.]+)"`)))
        right = m[1].to!float > right ? m[1].to!float : right;
    assert(right > options.width - options.margin - 2 && right < options.width - options.margin + 2, boxes);
}

@("paged.documents.pageNumberIsOnThePage")
@system unittest
{
    import std.array : replicate;
    import std.conv : to;
    import std.file : deleteme, remove, write;
    import std.regex : matchAll, regex;

    // A margin with no room for the number gives it the page's edge.
    foreach (margin; [0.0f, 4, 68])
    {
        PageOptions options = {margin: margin, height: 300};
        const path = deleteme ~ ".pdf";
        write(path, exportPdf(parsed("Words to fill it.\n\n".replicate(20)), fonts, options).value.file);
        scope (exit) remove(path);
        string boxes;
        try
            boxes = execute(["pdftotext", "-bbox", path, "-"]).output;
        catch (Exception)
            skipTest("pdftotext (poppler) is not on PATH");
        assert(boxes.canFind(">/</word>"), boxes);
        float text = 0, number = 0;
        foreach (m; boxes.matchAll(regex(`yMin="([0-9.]+)" xMax="[0-9.]+" yMax="([0-9.]+)">([^<]*)<`)))
        {
            assert(m[2].to!float <= options.height + 1, boxes); // a face's own box, not its ink
            if (m[3] == "/")
                number = m[1].to!float;
            else if (m[3] == "Words" && m[2].to!float > text)
                text = m[2].to!float;
        }
        assert(number > 0 && text <= number + 2, "the text stops above it");
    }
}

// The words of `source` on its one page, with their left and right edges.
private struct Word { string text; float left, right, top, bottom; }
private Word[] wordsOf(string source, PageFonts faces, PageOptions options = PageOptions(pageNumbers: false)) @system
{
    import std.conv : to;
    import std.file : deleteme, remove, write;
    import std.regex : matchAll, regex;

    const path = deleteme ~ ".pdf";
    write(path, exportPdf(parsed(source), faces, options).value.file);
    scope (exit) remove(path);
    string boxes;
    try
        boxes = execute(["pdftotext", "-bbox", path, "-"]).output;
    catch (Exception)
        skipTest("pdftotext (poppler) is not on PATH");
    Word[] words;
    foreach (m; boxes.matchAll(regex(`xMin="([0-9.]+)" yMin="([0-9.]+)" xMax="([0-9.]+)" yMax="([0-9.]+)">([^<]*)<`)))
        words ~= Word(m[5], m[1].to!float, m[3].to!float, m[2].to!float, m[4].to!float);
    return words;
}

// The tint of a code span has room of its own: it stops short of the words
// beside it, in either direction.
@("paged.documents.codeSpanRoom")
@system unittest
{
    import std.math : abs;

    PageOptions options = {pageNumbers: false, justify: false};
    foreach (source; ["before `code` after\n", "قبل `code` بعد\n"])
    {
        const plain = wordsOf(source.filter!(c => c != '`').text, fonts, options);
        const words = wordsOf(source, fonts, options);
        const at = words.countUntil!(w => w.text == "code");
        assert(words.length == 3 && at >= 0, words.text);
        // The gap a space leaves, and the tint's reach into it besides.
        float left = float.infinity, right = float.infinity;
        foreach (i, w; words)
            if (i != at)
            {
                if (w.right <= words[at].left + 0.1f)
                    left = words[at].left - w.right;
                else
                    right = w.left - words[at].right;
            }
        const space = plain[1].left > plain[0].right ? plain[1].left - plain[0].right : plain[0].left - plain[1].right;
        const reach = options.textSize * 0.9f * 0.25f;
        assert(abs(left - space - reach) < 0.3f && abs(right - space - reach) < 0.3f, text(left, " ", right, " ", space));
    }
}

// Icons: a callout's leads its title, tasks' are of one width, and each copies
// as what it stands for. Without an icon font the text stands there itself.
@("paged.documents.icons")
@system unittest
{
    enum source = "- [x] done\n- [ ] open\n\n> [!WARNING]\n> Mind.\n";
    const words = wordsOf(source, fonts);
    const(Word) of(string s) => words[words.countUntil!(w => w.text == s)];
    assert(words.canFind!(w => w.text == "Warning") && words.canFind!(w => w.text == "done"), words.text);
    assert(of("Warning").left > of("Mind.").left + 10, "the icon has room before the title");

    auto plain = fonts;
    plain.icons = FontFile.init;
    const page = flowed(pagesOf(exportPdf(parsed(source), fonts).value.file)[0]);
    const without = flowed(pagesOf(exportPdf(parsed(source), plain).value.file)[0]);
    foreach (p; [page, without])
        assert(p.canFind("[x] done") && p.canFind("[ ] open") && p.canFind("Warning Mind."), p);
    const bare = wordsOf(source, plain);
    assert(bare.countUntil!(w => w.text == "Mind.") >= 0
        && bare[bare.countUntil!(w => w.text == "Warning")].left < of("Mind.").left + 1);
}
