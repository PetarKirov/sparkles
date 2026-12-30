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

    package Fonts* fonts_;

    /**
    Sets prose in `files`: a regular face, and its bold, italic and bold
    italic, each empty where the family has no file of its own (a style is
    then a file's weight or slant axis, or the nearest there is), `stepPx` pixels from ascender to descender at each type
    step, with `cell` for code and what those lack. Every paragraph set in
    other faces or sizes is forgotten. No regular file unbinds.
    */
    void bind(const(ubyte)[][4] files, in int[TypeStep.max + 1] stepPx, const CellFont cell) @safe
    {
        const heights = fonts_ is null ? LineHeights.init : fonts_.heights;
        const budget = store is null ? ParagraphStore.defaultBudget : store.budget;
        store = null;
        fonts_ = null;
        if (!files[0].length)
            return;
        // A new engine for new faces: the old one keeps the old ones open.
        auto f = new Fonts;
        auto made = new ParagraphStore(&f.of, &f.covering);
        f.heights = heights;
        f.stepPx = stepPx;
        if (!f.open(made, files, cell))
            return;
        made.budget = budget;
        made.cell(cell.cellW, cell.cellH);
        store = made;
        fonts_ = f;
    }

    /// The theme's line heights, from the next paragraph prepared on.
    void lineHeights(in LineHeights heights) @safe
    {
        if (fonts_ is null || fonts_.heights == heights)
            return;
        fonts_.heights = heights;
        store.reset(); // whoever holds a paragraph lays it out again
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
        FontStack[4] prose;  // regular, bold, italic, bold italic
        FontStack[4] code;   // ditto
        // The primary faces' em and line, per pixel of their span.
        float[4] proseEm, proseLine, codeEm;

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

        bool open(ParagraphStore s, const(ubyte)[][4] styles, const CellFont cell) @safe
        {
            const regular = styles[0];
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
            foreach (i; 1 .. 4)
            {
                // Its own file; else the axes of the slanted, or the regular, one.
                const slanted = (i & 2) != 0;
                const own = styles[i].length != 0;
                const file = own ? styles[i] : slanted && styles[2].length ? styles[2] : regular;
                UserCoordinate[2] at;
                const n = own ? 0 : styleAxes(file, bold: (i & 1) != 0, slanted: slanted && !styles[2].length, at);
                auto id = own || n || file !is regular ? s.engine.openFace(file, 0, at[0 .. n]) : first;
                // Bold matters more than slant, where there is only one of them.
                const near = i == 3 ? 1 : 0;
                if (id.hasError || i == 3 && !own && n == 0
                        || !set(id.value, rest, prose[i], proseEm[i], proseLine[i]))
                {
                    prose[i] = prose[near];
                    proseEm[i] = proseEm[near];
                    proseLine[i] = proseLine[near];
                }
            }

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

        // The coordinates that make `file` bold, slanted, or both, where it has
        // the axes: how many were written to `at`.
        private static size_t styleAxes(const(ubyte)[] file, bool bold, bool slanted, ref UserCoordinate[2] at) @safe
        {
            import sparkles.font.instance : axes;
            import sparkles.font.errors : Tag;
            import sparkles.ui_vulkan.canvas : boldOnWeightAxis;

            size_t n;
            auto face = openFace(file);
            if (face.hasError)
                return 0;
            if (bold && boldOnWeightAxis(face.value, at[0]))
                n = 1;
            if (slanted)
                foreach (a; axes(face.value))
                {
                    if (a.hasError)
                        break;
                    // `ital` is 0 to 1; `slnt` in degrees, negative to the right.
                    if (a.value.axisTag == Tag("ital") && a.value.maxValue > a.value.defaultValue)
                        at[n++] = UserCoordinate(Tag("ital"), a.value.maxValue);
                    else if (a.value.axisTag == Tag("slnt") && a.value.minValue < a.value.defaultValue)
                        at[n++] = UserCoordinate(Tag("slnt"), a.value.minValue);
                    else
                        continue;
                    break;
                }
            return n;
        }

        // `base` and the first fallback for each cluster of `text` it lacks,
        // chosen by the engine's rule (`TextEngine.faceFor`).
        FontStack covering(in FontStack base, scope const(char)[] text) @safe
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

        Nullable!RoleFont of(in TextStyle style) @safe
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
                return nullable(RoleFont(Font(code[i], px * codeRatio * codeEm[i]), 0));
            }
            const b = style.bold + 2 * style.italic;
            const size = px * proseEm[b];
            return nullable(RoleFont(Font(prose[b], size), heights(style.fontRole, size, px * proseLine[b])));
        }
    }
}
