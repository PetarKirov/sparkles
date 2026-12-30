/**
A committed line as an exporter reads it: its clusters, each with its place,
its glyphs, its face and the text it stands for.

A painter needs glyphs; a document writer also needs to know which text each
one shows, so what it writes can be searched and copied.
$(LREF lineClusters) reports, left to right, every cluster
$(REF lineRuns, sparkles,text_layout,paint) draws, with the glyphs measurement
kept ($(REF ParagraphGlyphs, sparkles,text_layout,glyphs)). Reading order is
the order of `sourceStart`; a hyphen a break shows is marked `synthetic`, for
it is in no source.

Positions are in layout pixels, right from the line's left edge and up from
its baseline. Scale, transform and pages are the exporter's; nothing here
names a texture or a rasterized glyph.
*/
module sparkles.text_layout.clusters;

import sparkles.base.buffer : UniqueBuffer;

import sparkles.text_layout.font : FaceId;
import sparkles.text_layout.glyphs : ParagraphGlyphs, PlacedGlyph, placedGlyphs;
import sparkles.text_layout.layout : LineRange;
import sparkles.text_layout.paint : LineRun, lineRuns, PaintOptions;
import sparkles.text_layout.prepare : noFace, Prepared;

/// The glyphs that show one piece of text, or a space, or an object.
struct LineCluster
{
    /// The text shown: a slice of the prepared text, or a hyphen's "-".
    const(char)[] text;
    /// The prepared text it stands for: `[sourceStart, sourceStart +
    /// text.length)`, or for a synthetic cluster the place it was put in.
    uint sourceStart;
    /// It is in no source: the hyphen of a break at a soft hyphen.
    bool synthetic;
    /// An inline object: the item's own box, `width` wide.
    bool object;
    /// The inline item it is of (an object's identity).
    size_t item;
    /// Its face, and pixels per em; no face for white space or an object.
    FaceId face;
    /// ditto
    float size = 0;
    /// Its bidi level: odd reads right to left.
    ubyte level;
    /// Its pen's start, and how far the pen moves, letter spacing aside.
    float x = 0, width = 0;
    /// Its glyphs, placed. They live for the call.
    const(PlacedGlyph)[] glyphs;
}

/**
Calls `onCluster(in LineCluster)` for each cluster of `line`, left to right,
white space between words included. Returns the line's visual width.
`glyphs` are those `p` was prepared with.
*/
float lineClusters(alias onCluster)(return ref const Prepared p, ref const ParagraphGlyphs glyphs, in LineRange line,
    in PaintOptions options = PaintOptions.init)
in (glyphs.of(p), "the glyphs of another paragraph, or of an earlier preparation")
{
    PaintOptions all = options;
    all.keepSpaces = true;
    UniqueBuffer!(PlacedGlyph, 64) placed;
    return lineRuns!((scope LineRun run) {
        scope LineCluster c = {text: run.text, sourceStart: run.start, synthetic: run.hyphen, object: run.box,
            item: run.item, level: run.level, x: run.x, width: run.width};
        if (run.box || run.face == noFace)
        {
            onCluster(c);
            return;
        }
        const font = &p.itemInfo[run.item].font;
        c.face = font.stack.faces[run.face];
        c.size = font.size;
        placed.clear(releaseStorage: false);
        placedGlyphs!((PlacedGlyph g) { placed ~= g; })(glyphs, p, run);
        if (run.hyphen)
        {
            c.glyphs = placed[];
            onCluster(c);
            return;
        }
        // Groups of glyphs with one source, in visual order: a group's text
        // ends where its neighbour in reading order starts.
        const end = cast(uint) (run.start + run.text.length);
        const n = placed.length;
        for (size_t a, b; a < n; a = b)
        {
            for (b = a + 1; b < n && placed[b].at == placed[a].at; ++b) {}
            const first = run.rtl ? b == n : a == 0;
            const from = first ? run.start : placed[a].at;
            const to = run.rtl ? (a ? placed[a - 1].at : end) : (b < n ? placed[b].at : end);
            c.text = run.text[from - run.start .. to - run.start];
            c.sourceStart = from;
            c.glyphs = placed[][a .. b];
            c.width = 0;
            float before = 0; // the first glyph's shaped offset from the pen
            foreach (i, ref const m; glyphs.between(placed[a].at, placed[a].at + 1))
            {
                if (i == 0)
                    before = m.xOffset;
                c.width += m.advance;
            }
            c.x = placed[a].x - before;
            onCluster(c);
        }
    })(p, line, all);
}

/// The text of a line read back from what it shows.
@("text_layout.clusters.lineClusters")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.font : fixedSetup, Font, TextEngine;
    import sparkles.text_layout.layout : Cursor, nextLine;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px a scalar
    Prepared p;
    ParagraphGlyphs g;
    assert(g.prepare(e, p, "a bc\u00ADde", f).hasValue);
    LineRange line;
    assert(nextLine(p, 26, Cursor.init, line) && line.hyphenated);
    UniqueBuffer!char text;
    UniqueBuffer!float xs;
    const width = lineClusters!((in LineCluster c) {
        text ~= c.text;
        xs ~= c.x;
        assert(c.synthetic == (c.x == 20) && c.face.valid == (c.text != " "));
    })(p, g, line);
    assert(text[] == "a bc-" && xs[] == [0f, 5, 10, 15, 20] && width == 25);
}
