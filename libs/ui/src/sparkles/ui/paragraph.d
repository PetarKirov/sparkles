/**
The seam between layout and a host that sets prose in proportional faces
(`STX`, `docs/specs/ui/shaped-text.md`).

A host with shaped text hands its measurer a $(LREF Paragraphs). `layout` asks
it once, before its passes, which nodes are paragraphs it sets
($(LREF Paragraphs.prepare)); those nodes then take their widths and heights
from it, and every other node is measured as before. A measurer without one, a
terminal's, lays all text out in cells.

Only this vocabulary is in the toolkit. The engine, its faces and the prepared
paragraphs belong to the host, so a consumer that draws cells links none of
them.
*/
module sparkles.ui.paragraph;

import sparkles.ui.canvas : GlyphLine;
import sparkles.ui.widget : Align, WidgetTree;

/**
A paragraph in its host's store: a slot, and the generation that says whose
the slot was. `init` names none.
*/
struct ParagraphId
{
    uint slot;       ///
    uint generation; /// 0 names no paragraph

    /// Whether this names a paragraph (the store says whether it still holds it).
    bool opCast(T : bool)() const @safe pure nothrow @nogc => generation != 0;
}

/// A grapheme cluster of a paragraph where it is painted, in cells and parts of
/// cells from its rect.
struct ParagraphCluster
{
    size_t item;   /// the index of the span it is of (0 for a text node)
    uint from, to; /// its bytes in that span's text
    uint line;     /// its line, from 0
    float x = 0, width = 0;    /// its left edge and advance
    float top = 0, height = 0; /// its line's box
    bool rtl;      /// whether it reads right to left
}

/**
The paragraphs a host sets in its own faces. Answers are whole cells, rounded
up, and functions of the paragraph and the width alone (`STX7`, `STX8`).
*/
interface Paragraphs
{
@safe:
    /**
    Prepares the paragraphs of `tree` this host sets, reusing those it holds:
    an id for each node, by index, `init` for one laid out in cells. The one
    call that shapes. The slice is the host's, valid until the next call.
    */
    const(ParagraphId)[] prepare(in WidgetTree tree);
    /// The width that holds every line whole.
    int naturalCells(ParagraphId id);
    /// The rows the paragraph takes broken at `cells`, never more at a wider one.
    int rows(ParagraphId id, int cells);
    /**
    The runs of the lines that start within its first `rows` rows, broken at
    `cells`, top to bottom and each line left to right. `item` is the index of
    the span the run shows (0 for a text node). What a run refers to is the
    host's, valid during the call.
    */
    void eachRun(ParagraphId id, int cells, int rows, Align align_,
        scope void delegate(size_t item, in GlyphLine run) @safe sink);
    /**
    The clusters those runs show, white space inside a line too, in the same
    order: what a pointer, a caret and a selection are resolved against
    (`STX26`). None for a paragraph no longer held.
    */
    void eachCluster(ParagraphId id, int cells, int rows, Align align_,
        scope void delegate(in ParagraphCluster cluster) @safe sink);
    /**
    The boxes of the stretches of those lines that show bytes `from .. to` of
    span `item`: runs without glyphs, for a background behind them.
    */
    void eachMark(ParagraphId id, int cells, int rows, Align align_, size_t item, size_t from, size_t to,
        scope void delegate(in GlyphLine box) @safe sink);
    /// Names a paragraph for this frame without preparing it: a frame laid out
    /// earlier is shown again. False where it is gone, and must be laid out.
    bool keep(ParagraphId id);
}

/// Whether a measurer of type `TM` may carry a $(LREF Paragraphs) (null: none).
enum bool hasParagraphs(TM) = __traits(compiles, (ref TM tm) { Paragraphs p = tm.paragraphs; });
