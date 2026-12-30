/**
An editor over text a host sets in proportional faces (`STX26`,
`docs/specs/ui/shaped-text.md`; `EDT7`, `docs/specs/ui/editor.md`).

$(LREF ProseContext) answers a step's questions from the clusters of the very
paragraph the host paints: the host's store holds each logical line once,
whoever asks for it, so motion, clicks and the caret agree with the letters on
screen. Columns and areas are in 1/64 of a cell. Without a host, a terminal's,
it is $(REF LayoutContext, sparkles,ui,editor,layout), and columns are cells.
*/
module sparkles.ui.editor.prose;

import sparkles.base.text.unicode_tables : BidiClass, bidiClass;
import sparkles.base.text.utf : decodeToken, UtfMode;
import sparkles.base.text.wrap : WhitespaceMode;
import sparkles.text_buffer.text : Text;
import sparkles.ui.editor.context : CaretTarget, isEditContext;
import sparkles.ui.editor.layout : LayoutContextOf, LayoutOptions, ParagraphLayout, PlacedCluster;
import sparkles.ui.geometry : SizeSpec;
import sparkles.ui.paragraph : ParagraphCluster, Paragraphs;
import sparkles.ui.style : FontRole, TextStyle;
import sparkles.ui.widget : Align, Builder, Widget, WidgetKind;
import sparkles.ui.wrap : TextSpan, TextWrap;

@safe:

/// The node that shows a logical line of prose being edited: its white space
/// kept, wrapped at its width.
Widget proseLine(const(TextSpan)[] spans, TextStyle style) pure nothrow
    => Widget(kind: WidgetKind.rich, spans: spans.dup, textStyle: style, wrap: TextWrap.greedy,
        whitespace: WhitespaceMode.preserve, width: SizeSpec.grow());

/// Logical lines laid out as `host` sets them.
struct ProseLayouts
{
    /// Parts of a cell in a column.
    enum unitsPerCell = 64;
    /// Lines are the host's to break.
    enum oneCellAByte = false;

    /// Null for a target that draws cells.
    Paragraphs host;
    /// What the text is set in: a role the host has a face for.
    TextStyle style = TextStyle(fontRole: FontRole.body);

    /// Logical line `line` of `text`, `options.wrapCells` cells wide.
    ParagraphLayout of(in Text text, size_t line, in LayoutOptions options)
    {
        if (host is null)
            return ParagraphLayout.of(text, line, options);
        const start = text.lineStart(line), end = text.lineEnd(line);
        auto bytes = new char[end - start];
        text.copyTo(start, end, bytes);
        return placed(bytes, start, line, options.wrapCells);
    }

    /// How far the first `upTo` bytes of `run` reach, on a line of its own.
    size_t extentOf(in Text run, size_t upTo)
    {
        auto bytes = new char[run.length];
        run.copyTo(0, bytes.length, bytes);
        const p = host is null ? ParagraphLayout.ofBytes(bytes, LayoutOptions.init) : placed(bytes, 0, 0, 0);
        size_t extent;
        foreach (ref const c; p.clusters[])
            if (c.end <= upTo)
                extent += c.cells;
        return extent;
    }

    /// The visual row of logical line `line` at `y` cells below its top.
    size_t rowAt(in Text text, size_t line, in LayoutOptions options, float y)
    {
        if (host is null)
            return y > 0 ? cast(size_t) y : 0;
        const start = text.lineStart(line);
        auto bytes = new char[text.lineEnd(line) - start];
        text.copyTo(start, start + bytes.length, bytes);
        size_t row;
        eachCluster(bytes, options.wrapCells, (in ParagraphCluster c) {
            if (c.top <= y && c.line > row)
                row = c.line;
        });
        return row;
    }

    // The clusters of `bytes`, a paragraph `cells` wide, or as wide as it is.
    private void eachCluster(const(char)[] bytes, size_t cells, scope void delegate(in ParagraphCluster) @safe sink)
    {
        Builder b;
        const tree = b.finish(b.add(proseLine([TextSpan(bytes)], style)));
        const id = host.prepare(tree)[tree.root];
        assert(id, "the host sets no text in this style");
        const width = cells ? cast(int) cells : host.naturalCells(id) + 1;
        host.eachCluster(id, width, host.rows(id, width), Align.start, sink);
    }

    private ParagraphLayout placed(const(char)[] bytes, size_t start, size_t line, size_t cells)
    {
        PlacedCluster[] all;
        static uint units(float v) => v > 0 ? cast(uint)(v * unitsPerCell + 0.5f) : 0;
        eachCluster(bytes, cells, (in ParagraphCluster c) {
            const first = decodeToken(bytes[c.from .. c.to], UtfMode.replacement).token.scalar;
            const cls = bidiClass(first);
            all ~= PlacedCluster(start + c.from, start + c.to, c.line, units(c.x), units(c.x + c.width), c.rtl,
                cls == BidiClass.WS || cls == BidiClass.S);
        });
        import std.algorithm.sorting : sort;

        all.sort!((a, b) => a.start < b.start); // reported as painted
        return ParagraphLayout.ofPlaced(bytes, start, line, readsRightToLeft(bytes), all);
    }
}

// UAX #9 P2 and P3, as the host's paragraphs take their direction: by the
// first strong letter outside an isolate.
private bool readsRightToLeft(scope const(char)[] bytes) pure nothrow @nogc
{
    size_t isolates;
    while (bytes.length)
    {
        const d = decodeToken(bytes, UtfMode.replacement);
        const cls = bidiClass(d.token.scalar);
        with (BidiClass)
            if (cls == LRI || cls == RLI || cls == FSI)
                ++isolates;
            else if (cls == PDI && isolates)
                --isolates;
            else if (!isolates && (cls == L || cls == R || cls == AL))
                return cls != L;
        bytes = bytes[d.result.consumed ? d.result.consumed : 1 .. $];
    }
    return false;
}

/// An edit context over prose: set `layouts.host` to the measurer's
/// `paragraphs` and `options.wrapCells` to the width it is shown at, and
/// `forget` when the host's fonts change.
alias ProseContext = LayoutContextOf!ProseLayouts;

static assert(isEditContext!ProseContext);

/**
The caret nearest (`x`, `y`), in cells and parts of cells from the top left of
the node that shows logical line `line` of `text`. Not while composing: the
preedit shown is no part of `text`, and moves what follows it.
*/
CaretTarget caretNear(ref ProseContext context, in Text text, size_t line, float x, float y)
{
    const rows = context.paragraph(text, line).rows.length;
    const row = context.layouts.rowAt(text, line, context.options, y);
    const at = context.paragraph(text, line).rows[row < rows ? row : rows - 1].line;
    const unit = context.layouts.host is null ? 1 : ProseLayouts.unitsPerCell;
    return context.caretAt(text, at, x > 0 ? cast(size_t)(x * unit) : 0);
}
