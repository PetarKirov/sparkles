/**
 * `sparkles:text-layout`'s side: each fixture prepared once in the stack the
 * browsers use, from the same font files, then laid out at each width with
 * `nextLine`, one line after another from the paragraph's start.
 */
module tlo.tl;

import std.algorithm : sort, startsWith;
import std.conv : to;
import std.file : read, readText;
import std.json : JSONValue;
import std.path : buildPath;

import sparkles.font.errors : Tag;
import sparkles.font.instance : UserCoordinate;
import sparkles.text_layout;

import tlo.fixture : Fixture, visibleCount;
import tlo.fonts : face, faceFiles, stackFor;
import tlo.page : probeSamples;

/// Lays every fixture out at every width; the run, shaped like an engine's.
/// With `languageData` (`$SPARKLES_LANGUAGE_DATA`), as browsers tailor them:
/// ICU's word lists, and CSS `line-break: normal` in the fixture's language.
JSONValue layoutAll(in Fixture[] fixtures, string fontDir, string languageData = null)
{
    auto e = new TextEngine;
    // The browsers apply `font-weight: 400` and `font-stretch: 100%` to a
    // variable face; the same instance here (an axis a face lacks is ignored).
    UserCoordinate[2] regular = [UserCoordinate(Tag("wght"), 400 << 16), UserCoordinate(Tag("wdth"), 100 << 16)];
    FaceId[string] ids;
    const(ubyte)[][] keep;
    foreach (f; faceFiles)
    {
        auto bytes = cast(const(ubyte)[]) read(buildPath(fontDir, f.file));
        keep ~= bytes;
        auto id = f.emoji ? e.openFace(bytes, 0, null, FaceRole.emoji) : e.openFace(bytes, 0, regular[]);
        if (id.hasError)
            throw new Exception("cannot open " ~ f.file);
        ids[f.role] = id.value;
    }
    Font fontOf(in string[] roles)
    {
        FaceId[8] s;
        foreach (i, r; roles)
            s[i] = ids[r];
        return Font(FontStack(s[0 .. roles.length]), 16);
    }

    WordListId words;
    if (languageData.length)
    {
        import sparkles.text_layout.language_compiler : compileWordList, parseWordLines, WordListSource;

        string[] all;
        foreach (list; ["thai", "lao", "khmer", "burmese"])
            all ~= parseWordLines(readText(buildPath(languageData, "word-lists", list ~ "dict.txt")));
        words = e.openWordList(compileWordList(all, WordListSource("icu", "Unicode-3.0"))).value;
    }

    Prepared p;
    // A probe is one line of a paragraph in that face alone (bidi resolved,
    // so right-to-left samples are shaped right to left, as the browsers do).
    float oneLine(in string[] roles, string text)
    {
        auto r = prepare(*e, p, text, fontOf(roles));
        if (r.hasError)
            throw new Exception("cannot prepare probe " ~ text);
        LineRange l;
        nextLine(p, 1e6, Cursor.init, l);
        return l.width;
    }

    JSONValue[string] samples, glyphs, runs;
    foreach (pr; probeSamples)
    {
        samples[pr[0]] = JSONValue(oneLine([pr[0]], pr[1]));
        // One shaping call over the whole sample, as a browser shapes a run.
        runs[pr[0]] = JSONValue(e.width(fontOf([pr[0]]), pr[1]));
        glyphs[pr[0]] = JSONValue([oneLine([pr[0]], pr[2]), oneLine([pr[0]], pr[2] ~ pr[2] ~ pr[2] ~ pr[2])]);
    }

    // The page's hang probe: what the spaces ending a wrapped pre-wrap line
    // add to its width (right-aligned, the gap they leave after the "c").
    JSONValue[string] hang;
    foreach (n; [3, 40])
    {
        import std.array : replicate;

        PrepareOptions o;
        o.whiteSpace = WhiteSpace.preWrap;
        if (prepare(*e, p, "abc" ~ " ".replicate(n) ~ "x".replicate(30), fontOf(["latin"]), o).hasError)
            throw new Exception("cannot prepare the hang probe");
        LineRange l;
        nextLine(p, 100, Cursor.init, l);
        hang[n.to!string] = JSONValue(l.width - oneLine(["latin"], "abc"));
    }

    // The page's padded-hang probe: "abc " then an item padded 20 px that
    // opens with a space separator, wrapped at 100 px and right-aligned:
    // where the separator starts against the line's end.
    JSONValue[string] paddedHang;
    foreach (sep; [["U+3000", "\u3000"], ["U+2009", "\u2009"]])
    {
        import std.array : replicate;

        InlineItem[2] items = [InlineItem.of("abc ", fontOf(stackFor("latin"))),
            InlineItem.of(sep[1] ~ "x".replicate(30), fontOf(stackFor("latin")), false, 20)];
        if (prepareInline(*e, p, items[]).hasError)
            throw new Exception("cannot prepare the padded-hang probe");
        LineRange l;
        nextLine(p, 100, Cursor.init, l);
        const before = e.width(fontOf(stackFor("latin")), "abc ") + 20;
        paddedHang[sep[0]] = JSONValue(["sepLeft": JSONValue(before - l.width), "lineWidth": JSONValue(l.width)]);
    }

    JSONValue[] cases;
    JSONValue[string] facesUsed;
    foreach (fx; fixtures)
    {
        PrepareOptions o;
        o.whiteSpace = fx.preWrap ? WhiteSpace.preWrap : WhiteSpace.normal;
        o.wordBreak = fx.keepAll ? WordBreak.keepAll : WordBreak.normal;
        if (languageData.length)
        {
            o.words = words;
            o.lineBreak = LineBreak.normal;
            o.chineseOrJapanese = fx.lang.startsWith("ja") || fx.lang.startsWith("zh");
        }
        InlineItem[] items;
        foreach (it; fx.items)
            items ~= InlineItem.of(it.text, fontOf(stackFor(fx.primary)), false, cast(float) it.padding);
        auto r = items.length ? prepareInline(*e, p, items, o) : prepare(*e, p, fx.text, fontOf(stackFor(fx.primary)), o);
        if (r.hasError)
        {
            foreach (w; fx.widths)
                cases ~= JSONValue(["name": JSONValue(fx.name), "width": JSONValue(w),
                    "error": JSONValue("prepare failed")]);
            continue;
        }
        // The faces the text is set in (cmap coverage through the stack): an
        // engine votes on the fixture only if its probe passes in each.
        const stack = stackFor(fx.primary);
        bool[string] used;
        foreach (i; 0 .. p.length)
            foreach (k; 0 .. p.pieceCount(i))
                if (p.piece(i, k).face != noFace)
                    used[stack[p.piece(i, k).face]] = true;
        auto usedRoles = used.keys;
        usedRoles.sort;
        facesUsed[fx.name] = JSONValue(usedRoles);
        const textVis = visibleCount(p.text);
        foreach (w; fx.widths)
        {
            JSONValue[] lines;
            Cursor at;
            LineRange line;
            while (nextLine(p, cast(float) w, at, line))
            {
                size_t start = p.starts[line.start.segment];
                if (line.start.cluster) // inside a segment broken between clusters
                {
                    const t = lineText(p, line);
                    start = (() @trusted => cast(size_t)(t.ptr - p.text.ptr))();
                }
                lines ~= JSONValue([
                    "vis": JSONValue(visibleCount(p.text[0 .. start])),
                    "width": JSONValue(cast(double) line.width),
                    "forced": JSONValue(line.forced),
                    "hyphenated": JSONValue(line.hyphenated),
                ]);
                if (!(at < line.end))
                    break;
                at = line.end;
            }
            cases ~= JSONValue(["name": JSONValue(fx.name), "width": JSONValue(w), "lines": JSONValue(lines),
                "textVis": JSONValue(textVis), "unshaped": JSONValue(p.unshaped)]);
        }
    }
    return JSONValue(["probe": JSONValue(["samples": JSONValue(samples), "glyphs": JSONValue(glyphs),
        "runs": JSONValue(runs), "hang": JSONValue(hang),
        "paddedHang": JSONValue(paddedHang)]),
        "faces": JSONValue(facesUsed), "cases": JSONValue(cases)]);
}
