/**
The faces a native host sets prose in (`STX12`, `STX20`–`STX23`,
`docs/specs/ui/shaped-text.md`), and the store of the paragraphs set in them.

A run's role and type step resolve to the interface face the canvas draws
labels in, at the same size, so a paragraph beside a label reads as one text.
Code inside prose is the cell font with its x-height matched to that face's.
Clusters neither has fall back as the cell font's do; a host has a face for
every script it can find, so only the ones a text needs are opened.
*/
module sparkles.ui_app.prose_fonts;

version (UiAppGuiVulkan):

import std.algorithm.searching : canFind;
import std.typecons : Nullable, nullable;

import sparkles.base.text.grapheme : byGraphemeCluster;
import sparkles.base.text.tokens : byUtfToken;
import sparkles.base.text.utf : UtfMode;
import sparkles.font.cluster_shaping : hiddenByShaping;
import sparkles.font.cmap : CharMap, charMap;
import sparkles.font.face : openFace;
import sparkles.font.instance : UserCoordinate;
import sparkles.text_layout : FaceId, FaceRole, Font, FontStack, TextEngine;
import sparkles.text_layout.font : emojiPresentation;
import sparkles.ui.style : FontRole, TextStyle, TypeStep, uiStepOf;
import sparkles.ui.theme : LineHeights;
import sparkles.ui_app.interface_font : xHeightRatio;
import sparkles.ui_app.native_loop : CellFont, FallbackFont;
import sparkles.ui_app.paragraph_store : ParagraphStore, RoleFont;
import sparkles.ui_vulkan.glyph_atlas : hasColourGlyphs;

/// ditto
struct ProseFonts
{
    /// The host's paragraphs; null until an interface face is bound.
    ParagraphStore store;

    private Fonts* fonts_;

    /**
    Sets prose in `regular` and `bold` (empty: `regular`'s weight axis, or
    `regular` itself), `stepPx` pixels from ascender to descender at each type
    step, with `cell` for code and what those lack. Every paragraph set in
    other faces or sizes is forgotten. An empty `regular` unbinds.
    */
    void bind(const(ubyte)[] regular, const(ubyte)[] bold, in int[TypeStep.max + 1] stepPx, const CellFont cell) @safe
    {
        const heights = fonts_ is null ? LineHeights.init : fonts_.heights;
        const budget = store is null ? ParagraphStore.defaultBudget : store.budget;
        store = null;
        fonts_ = null;
        if (!regular.length)
            return;
        // A new engine for new faces: the old one keeps the old ones open.
        auto f = new Fonts;
        auto made = new ParagraphStore(&f.of);
        f.heights = heights;
        f.stepPx = stepPx;
        if (!f.open(made, regular, bold, cell))
            return;
        made.budget = budget;
        made.cell(cell.cellW, cell.cellH);
        store = made;
        fonts_ = f;
    }

    /// The theme's line heights, from the next paragraph prepared on.
    void lineHeights(in LineHeights heights) @safe pure nothrow @nogc
    {
        if (fonts_ !is null)
            fonts_.heights = heights; // a part of every paragraph's key
    }

    /// See `ParagraphStore.frameEnded`.
    void frameEnded() @safe
    {
        if (store !is null)
            store.frameEnded();
    }

    private static struct Fonts
    {
        LineHeights heights;
        int[TypeStep.max + 1] stepPx;
        float codeRatio = 1; // the cell font's span over the prose's
        FontStack[2] prose;  // regular, bold
        FontStack[4] code;   // regular, bold, italic, bold italic
        // The primary faces' em and line, per pixel of their span.
        float[2] proseEm, proseLine;
        float[4] codeEm;

        private static struct Fallback
        {
            const(ubyte)[] bytes;
            bool read;       // whether what follows was looked up
            bool usable;
            bool colour;
            CharMap map;
        }
        TextEngine* engine;       // the store's
        Fallback[] fallbacks;     // in the order they are asked
        FaceId[string] fallbackOf; // by cluster; invalid where none has it

        bool open(ParagraphStore s, const(ubyte)[] regular, const(ubyte)[] bold, const CellFont cell) @safe
        {
            import sparkles.ui_vulkan.canvas : boldOnWeightAxis;

            engine = &s.engine;
            foreach (fb; cell.fallbacks)
                fallbacks ~= Fallback(fb.bytes);
            auto mono = s.engine.openFace(cell.bytes, cell.index);
            const(FaceId)[] rest = mono.hasValue ? [mono.value] : null;

            bool set(FaceId id, const(FaceId)[] after, out FontStack stack, out float em, out float line)
            {
                const f = &s.engine.face(id);
                const m = f.metrics;
                const span = m.ascender + m.descender;
                if (span <= 0)
                    return false;
                stack = FontStack(id ~ after);
                em = f.unitsPerEm / cast(float) span;
                line = (span + m.lineGap) / cast(float) span;
                return true;
            }

            auto first = s.engine.openFace(regular);
            if (first.hasError || !set(first.value, rest, prose[0], proseEm[0], proseLine[0]))
                return false;
            prose[1] = prose[0];
            proseEm[1] = proseEm[0];
            proseLine[1] = proseLine[0];
            UserCoordinate[1] weight;
            auto parsed = openFace(regular);
            auto heavy = bold.length ? s.engine.openFace(bold)
                : parsed.hasValue && boldOnWeightAxis(parsed.value, weight[0])
                ? s.engine.openFace(regular, 0, weight[]) : first;
            if (heavy.hasValue)
                cast(void) set(heavy.value, rest, prose[1], proseEm[1], proseLine[1]);

            codeRatio = xHeightRatio(regular, cell.bytes);
            const(ubyte)[][4] files = [cell.bytes, cell.bold, cell.italic, cell.boldItalic];
            foreach (i, bytes; files)
            {
                auto id = bytes.length ? s.engine.openFace(bytes, i ? cell.styleIndices[i - 1] : cell.index) : mono;
                float line;
                if (id.hasError || !set(id.value, [first.value], code[i], codeEm[i], line))
                {
                    code[i] = i ? code[0] : prose[0];
                    codeEm[i] = i ? codeEm[0] : proseEm[0];
                }
            }
            return true;
        }

        // `base` and the first fallback for each cluster of `text` it lacks,
        // chosen by the engine's rule (`TextEngine.faceFor`).
        private FontStack covering(in FontStack base, scope const(char)[] text) @safe
        {
            FaceId[FontStack.capacity] ids;
            size_t n = base.length;
            ids[0 .. n] = base.faces[];
            foreach (c; byGraphemeCluster(text))
            {
                const cluster = c.slice;
                if (cluster.length == 1)
                    continue; // ASCII
                const emoji = emojiPresentation(cluster);
                bool has;
                foreach (id; ids[0 .. n])
                {
                    const f = &engine.face(id);
                    has = has || (f.role == FaceRole.emoji) == emoji && f.coversCluster(cluster);
                }
                if (has || n == ids.length)
                    continue;
                const id = fallbackFor(cluster, emoji);
                if (id.valid && !ids[0 .. n].canFind(id))
                    ids[n++] = id;
            }
            return FontStack(ids[0 .. n]);
        }

        private FaceId fallbackFor(scope const(char)[] cluster, bool emoji) @safe
        {
            if (auto known = () @trusted { return cast(string) cluster; }() in fallbackOf)
                return *known;
            FaceId found;
            foreach (ref fb; fallbacks)
            {
                if (!fb.read)
                {
                    fb.read = true;
                    auto face = openFace(fb.bytes);
                    if (face.hasError)
                        continue;
                    auto map = charMap(face.value);
                    fb.usable = map.hasValue;
                    if (fb.usable)
                        fb.map = map.value;
                    fb.colour = hasColourGlyphs(face.value);
                }
                if (!fb.usable || fb.colour != emoji)
                    continue;
                bool all = true;
                foreach (token; byUtfToken(cluster, UtfMode.replacement))
                    all = all && (hiddenByShaping(token.scalar) || fb.map.glyph(token.scalar) != 0);
                if (!all)
                    continue;
                auto id = engine.openFace(fb.bytes, 0, null, fb.colour ? FaceRole.emoji : FaceRole.text);
                if (id.hasValue)
                    found = id.value;
                break;
            }
            fallbackOf[cluster.idup] = found;
            return found;
        }

        Nullable!RoleFont of(in TextStyle style, scope const(char)[] text) @safe
        {
            const mono = style.fontRole == FontRole.code || style.fontRole == FontRole.uiMono;
            // Text of no role is the page's cells: a node of it is no prose.
            const step = mono ? cast(int) style.typeStep : uiStepOf(style.fontRole, style.typeStep, style.fontScale);
            if (step < 0)
                return typeof(return).init;
            const px = stepPx[step];
            if (mono)
            {
                // Lines are the prose's: code sits in them, and pitches none.
                const i = style.bold + 2 * style.italic;
                return nullable(RoleFont(Font(covering(code[i], text), px * codeRatio * codeEm[i]), 0));
            }
            const b = style.bold;
            const size = px * proseEm[b];
            return nullable(RoleFont(Font(covering(prose[b], text), size), heights(style.fontRole, size, px * proseLine[b])));
        }
    }
}

version (unittest)
{
    import sparkles.ui.geometry : Size;
    import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;
    import sparkles.ui.wrap : TextSpan, TextWrap;

    /// The cells `testFonts` is measured in.
    package enum testCell = Size(9, 18);

    /// Prose in the shell's fonts; `real`, with every one of them to fall back to.
    package ProseFonts testFonts(in int[TypeStep.max + 1] steps = [18, 15, 16, 22],
        FallbackFont[] fallbacks = null, bool real_ = false) @system
    {
        import std.file : read;
        import std.path : buildPath;
        import std.process : environment;

        const dir = environment.get("SPARKLES_FONTS_PATH");
        assert(dir !is null, "SPARKLES_FONTS_PATH is unset: run inside `nix develop`");
        CellFont cell;
        cell.bytes = cast(const(ubyte)[]) read(dir.buildPath("DejaVuSansMono.ttf"));
        cell.fallbacks = real_ ? shellFonts() : fallbacks;
        cell.cellW = testCell.width;
        cell.cellH = testCell.height;
        ProseFonts f;
        f.bind(cast(const(ubyte)[]) read(dir.buildPath("NotoSans.ttf")), null, steps, cell);
        assert(f.store !is null);
        return f;
    }

    private FallbackFont[] shellFonts() @system
    {
        import std.algorithm.searching : endsWith;
        import std.algorithm.sorting : sort;
        import std.file : dirEntries, read, SpanMode;
        import std.process : environment;

        string[] names;
        foreach (e; dirEntries(environment.get("SPARKLES_FONTS_PATH"), SpanMode.shallow))
            if (e.name.endsWith(".ttf"))
                names ~= e.name;
        FallbackFont[] all;
        foreach (name; names.sort)
            all ~= FallbackFont(cast(const(ubyte)[]) read(name), 18, 1);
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
    foreach (ref op; buildDisplayList(tree, frames, Palette.init, RgbColor.init, RgbColor.init, m))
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
    f.lineHeights(heights);
    f.bind(f.store.engine.face(FaceId(1)).bytes, null, [20, 20, 20, 20], CellFont.init);
    assert(f.store !is old && f.store.length == 0, "other sizes, other paragraphs");
    assert(f.store.budget == 1234, "the application's budget is kept");
    f.bind(null, null, [20, 20, 20, 20], CellFont.init);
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
    size_t faces(string text) => f.fonts_.of(body, text).get.font.stack.length;
    assert(faces("plain words, naïve ones") == 2, "the prose face and the cell font");
    const cjk = f.fonts_.of(body, "語 and 語").get.font.stack;
    assert(cjk.length == 3 && f.store.engine.face(cjk.faces[2]).coversCluster("語"));
    assert(f.fonts_.of(body, "語 and 語").get.font.stack == cjk, "the same text, the same key");
    const emoji = f.fonts_.of(body, "👍").get.font.stack;
    assert(f.store.engine.face(emoji.faces[$ - 1]).role == FaceRole.emoji);
    assert(faces("\U000F0000") <= 3, "a scalar no face has asks for none twice");
}
