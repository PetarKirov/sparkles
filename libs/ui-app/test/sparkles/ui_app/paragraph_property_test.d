/**
Properties of paragraphs a native host sets, over generated ones
(`docs/specs/ui/shaped-text.md` STX-M1, STX-M2): what layout is told is what
paint draws, at any width, in the shell's real fonts.

Text-layout's own generator covers shaping and breaking; this one covers what a
widget adds to them — spans, hanging indents, alignment, whole cells.
*/
module sparkles.ui_app.paragraph_property_test;

version (UiAppGuiVulkan):
version (unittest):

import std.conv : text;
import std.math : abs, ceil;
import std.random : Mt19937_64, uniform;

import sparkles.base.term_color : RgbColor;
import sparkles.base.text.wrap : WhitespaceMode;
import sparkles.test_runner.attributes : slow;
import sparkles.ui.canvas : DrawOp, OpKind;
import sparkles.ui.display_list : buildDisplayList;
import sparkles.ui.geometry : Constraints, SizeSpec;
import sparkles.ui.layout : DelegateMeasure, layout;
import sparkles.ui.style : FontRole, Palette, TextStyle, TypeStep;
import sparkles.ui.widget : Align, Builder, Widget, WidgetKind, WidgetTree;
import sparkles.ui.wrap : TextSpan, TextWrap;
import sparkles.text_layout : LineRun, lineRuns, PlacedGlyph, placedGlyphs;
import sparkles.ui_app.prose_fonts : ProseFonts;
import sparkles.ui_app.prose_fonts_test : testCell, testFonts;

private immutable string[] words = ["A", "widget", "names", "AVATAR", "office", "naïve", "e\u0301tude", "To",
    "self-contained", "incompre\u00ADhensi\u00ADbility", "https://example.com/a/long/path?q=1", "שלום", "עולם",
    "مرحبا", "بالعالم", "日本語", "、漢字。", "한국어", "👍🏽", "👩‍💻", "❤️", "✓", "(quoted)", "—", "1,234.50", "fi",
    "Wa\u00A0Wa", "ไทย"];

private WidgetTree generated(ref Mt19937_64 rng)
{
    string some(int most)
    {
        string s;
        foreach (_; 0 .. uniform(1, most, rng))
        {
            s ~= words[uniform(0, $, rng)];
            s ~= uniform(0, 12, rng) == 0 ? "" : uniform(0, 25, rng) == 0 ? "\n" : uniform(0, 15, rng) == 0 ? "  " : " ";
        }
        return s;
    }

    const step = cast(TypeStep) uniform(0, TypeStep.max + 1, rng);
    const body = TextStyle(fontRole: FontRole.body, typeStep: step);
    const align_ = cast(Align) uniform(0, 3, rng);
    auto b = Builder();
    if (uniform(0, 4, rng) == 0)
        return b.finish(b.add(Widget(kind: WidgetKind.text, wrap: TextWrap.greedy, textStyle: body, alignX: align_,
            text: some(30))));
    TextSpan[] spans = [TextSpan(some(12))];
    foreach (_; 0 .. uniform(0, 5, rng))
        spans ~= TextSpan(some(8), textStyle: uniform(0, 2, rng)
            ? TextStyle(fontRole: FontRole.code, bold: uniform(0, 4, rng) == 0)
            : TextStyle(fontRole: FontRole.body, typeStep: step, bold: true), noBreak: uniform(0, 9, rng) == 0);
    return b.finish(b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, textStyle: body, spans: spans,
        alignX: align_, hangIndent: uniform(0, 5, rng),
        whitespace: uniform(0, 2, rng) ? WhitespaceMode.collapse : WhitespaceMode.preserve)));
}

private void holds(ref ProseFonts fonts, ulong seed)
{
    auto rng = Mt19937_64(seed);
    const tree = generated(rng);
    auto store = fonts.store;
    DelegateMeasure m;
    m.paragraphs = store;
    const id = store.prepare(tree)[0];
    assert(id, text("seed ", seed, ": not set as a paragraph"));
    enum cellW = testCell.width, cellH = testCell.height;
    enum eps = 1.0f / 64;

    // Its natural width breaks only where the text says to; one cell less
    // is too narrow for some line (`STX7`).
    const natural = store.naturalCells(id);
    const forced = store.lines(id, 100_000).length;
    assert(store.lines(id, natural).length == forced, text("seed ", seed, ": broken at its natural width"));

    // Narrower is never shorter, down and up alike.
    int last;
    int[] down;
    for (int cells = natural + 2; cells >= 1; --cells)
    {
        const rows = store.rows(id, cells);
        const lines = store.lines(id, cells).length;
        assert(rows == cast(int) ceil(lines * store.lineHeight(id) / cellH - eps), text("seed ", seed, ": rows round up"));
        assert(rows >= last, text("seed ", seed, ": ", cells, " cells take fewer rows than ", cells + 1));
        last = rows;
        down ~= rows;
    }
    foreach (i, rows; down)
        assert(store.rows(id, natural + 2 - cast(int) i) == rows, text("seed ", seed, ": another answer the second time"));

    // What it draws is what it measured, inside its rect.
    const cells = uniform(1, natural + 4, rng);
    auto frames = layout(tree, Constraints(cells, 10_000), m);
    const rect = frames[0].rect;
    assert(rect.width <= cells);
    const lines = store.lines(id, rect.width);
    const fits = rect.width >= store.minCells(id);
    // Half of what rounding up to rows left is over the first line.
    const above = cast(int)((rect.height * cellH - lines.length * store.lineHeight(id)) / 2);
    float[] right = new float[lines.length], left = new float[lines.length];
    right[] = 0;
    size_t painted;
    left[] = float.infinity;
    foreach (ref op; buildDisplayList(tree, frames, Palette.init, RgbColor.init, RgbColor.init, m))
    {
        if (op.kind != OpKind.glyphRun)
            continue;
        const line = op.glyphLine;
        assert(op.rect == rect);
        painted += line.glyphs.length;
        const i = cast(size_t)((line.top - above) / store.lineHeight(id) + 0.5f);
        assert(i < lines.length && line.top + line.height <= rect.height * cellH + eps,
            text("seed ", seed, ": a line below its rect"));
        left[i] = line.x < left[i] ? line.x : left[i];
        right[i] = line.x + line.width > right[i] ? line.x + line.width : right[i];
        assert(line.x >= -eps, text("seed ", seed, ": left of its rect"));
        foreach (ref g; line.glyphs)
            assert(g.x >= -line.face.size64 / 64.0f && g.x <= line.width + line.face.size64 / 64.0f,
                text("seed ", seed, ": a glyph away from its run"));
    }
    // Every glyph it was measured with, and no other.
    size_t shaped;
    foreach (ref line; lines)
        cast(void) lineRuns!((LineRun r) {
            cast(void) placedGlyphs!((PlacedGlyph g) { ++shaped; })(store.glyphs(id), store.prepared(id), r);
        })(store.prepared(id), line);
    assert(painted == shaped && shaped, text("seed ", seed, ": ", painted, " glyphs drawn of ", shaped));
    foreach (i, ref line; lines)
        if (right[i] > 0)
        {
            assert(right[i] - left[i] <= line.width + eps, text("seed ", seed, " line ", i, ": drawn ",
                right[i] - left[i], " px, measured ", line.width));
            assert(!fits || right[i] <= rect.width * cellW + eps, text("seed ", seed, " line ", i,
                ": past its rect by ", right[i] - rect.width * cellW));
        }
}

@("ui.paragraph.property.measureEqualsPaint")
@system unittest
{
    auto fonts = testFonts(real_: true);
    foreach (seed; 0 .. 150)
        holds(fonts, seed);
}

@("ui.paragraph.property.measureEqualsPaint.deep")
@slow @system unittest
{
    auto fonts = testFonts(real_: true);
    foreach (seed; 1000 .. 9000)
    {
        holds(fonts, seed);
        if (seed % 256 == 0)
            fonts.frameEnded();
    }
}
