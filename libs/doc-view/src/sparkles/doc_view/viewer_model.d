// The shared document pipeline's Whole (`PRN1`/`MIG9`, Sean Parent's C1
// diagnosis): one value owns the document, its theme-resolved colors, widget
// artifacts, folding, document scroll and search for both GUI and TUI.
// Raylib-free, so the whole view/relayout/search/fold surface is unit-testable
// without a window. The remaining window-level interaction groups still live
// in gui.d (`HUE-O1`), beside windowing, native-input translation and painting.
module sparkles.doc_view.viewer_model;


import sparkles.doc_view.document_session : DocumentSession;

import sparkles.base.term_color : mix;
import sparkles.base.term_style : UnderlineStyle;
import sparkles.code_instrumentation : CoverageGutterItem, CoveragePlan, LineState;
import core.time : MonoTime;

import sparkles.diff.model : DiffDoc, RowKind;
import sparkles.input.events : KeyEvent;
import sparkles.input.gesture : PointF;
import sparkles.ui.editor.field : EditorField;
import sparkles.ui.editor.keys : EditorTarget;
import sparkles.ui.editor.state : EditorOptions;
import sparkles.syntax : HighlightEvent, LabelSet, ResolvedTheme, resolveTheme,
    RgbColor, toRgb;
import sparkles.ui.theme : Theme;
version (unittest) import sparkles.ui.themes : builtinDark;
import sparkles.syntax.md.model : codeLineCount, fenceBody, MdBlock,
    MdBlockKind, MdDoc, Span;
import sparkles.source_view.code : CodeViewOptions, viewCodeDocumentInto;
import sparkles.source_view.markdown : FenceScroll, isWrap, OverflowPolicy,
    TableScroll, fenceShiftKeyBase, shiftKeyMask, tableShiftKeyBase,
    foldableSpans, highlightedFenceRenderer, MdLinkRange, MdLinkTable,
    mdLinkRanges, MdSegment, MdViewOptions, MdViewTheme, viewMarkdownInto,
    viewMarkdownWindowInto;
import sparkles.doc_view.preview_window : PreviewWindow, RawRowMap, SegmentIndex, widestLine;
import core.time : Duration;
import sparkles.ui.components.gutter : blankCell, cellOf, GutterCell,
    GutterChannel, gutterWidth, lineNumberCell, lineNumberWidth, withGutterColumns, withinBudget;
import sparkles.code_instrumentation : maxCountWidth;
import sparkles.syntax.ts.highlighter : ParsedLayer;
import sparkles.syntax.ts.injection : TsConfigCache;
import sparkles.twoslash.protocol : TwoslashReturn;
import sparkles.twoslash.render_widgets : viewTwoslashDocumentInto;
import sparkles.ui.canvas : DrawOp, OpKind, PushShift, Scrollbar;
import sparkles.ui.cmd_buffer : GcCmdBuffer;
import sparkles.ui.display_list : buildDisplayList, buildDisplayListInto;
import sparkles.ui.geometry : Constraints, Point, Rect;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.layout : CellMeasure, DelegateMeasure, Frame, layout, LayoutStore;
import sparkles.ui.components.scroll_view : ScrollView;
import sparkles.ui.paragraph : Paragraphs;
import sparkles.ui.paragraph_state : CellSpan, keepParagraphs, selectionSpans, sourceBoundaryAt, sourceNearestAt,
    sourceOffsetAt;
import sparkles.ui.state : Axis, ScrollbarState, DisclosureState, DocRow, DocRowStore, documentRows, ElementStore,
    HoverTarget, hoverTargets, KeyedRect, keyedRects;
import sparkles.base.term_control : PointerShape;
import sparkles.base.term_color : Color;
import sparkles.ui.style : defaultTwoslashPalette, FontRole, Palette,
    schemeForBackground, Slot, TextStyle;
import sparkles.ui.widget : Builder, TextSpan, WidgetKind, WidgetTree;

import sparkles.doc_view.ansi_model : anchorAnsiLines, AnsiLine, Attr;
import sparkles.doc_view.conflict_view : ConflictSession, Pick, viewConflict;
import sparkles.doc_view.diff_comments : LocalComment;
import sparkles.doc_view.diff_edit : DiffEdit, writeFileAtomically;
import sparkles.doc_view.diff_session : DiffSession;
import sparkles.doc_view.diff_view : diffCaretKey, diffFileKey, diffRowCursorKey, diffGapKeyBase, diffHunkIndexOf, DiffLayout,
    DiffTextDomains, FileTypes, isDiffGapKey, isDiffHunkKey, viewDiffDoc;
import sparkles.doc_view.document : coverageChannel, coverageChannelId, coverageTintedRanges, DiffEmphasis,
    DiffSides, Document, hueFenceRenderer;
import sparkles.doc_view.preview_model : PreviewModel, quoteBarColors, quoteBarCycle;
import sparkles.source_view.search : buildLineStarts, findMatches, lineCount, Match, SearchPolicy;

/// Sane concrete fallbacks when a theme leaves the page fore-/background unset
/// (a GPU/grid surface has no "terminal default" to defer to).
enum RgbColor hardFallbackFg = RgbColor(0xcd, 0xd6, 0xf4);
/// ditto
enum RgbColor hardFallbackBg = RgbColor(0x1e, 0x1e, 0x2e);

/// A fenced code block's identity artifacts: its body span, whether it is
/// a pre-styled ` ```ansi ` fence (copy honors the ansi-copy mode for those),
/// and its body as CODE (a quoted fence's `> ` continuation prefixes
/// dropped — what the copy button copies and the scroll clamp measures).
struct MdFence
{
    Span body;
    bool isAnsi;
    const(char)[] text;
}

/// One table cell in document order: its table index, grid position, and
/// source span — the resolving context for keyed-cell hits and table copy.
struct MdCell
{
    int table;
    size_t row, col;
    Span span;
}

/// One fence's scroll geometry, in content units. (Module scope on purpose:
/// inside the model it would sit under the `@system:` label, which stamps
/// FIELDS too — and `@safe` code touching a `@system` field is deprecated.)
struct FenceExtent
{
    int widest;    /// widest body line, in cells
    int lines;     /// body line count
    int innerW;    /// the panel's code viewport width (top-level fence)
    int shownRows; /// rows the vertical viewport shows
}

/// What `tableExtent` reads off a framed table's retained scrollbar leaves
/// (`TBL7`/`TBL8`); zeros where an axis has no bar.
struct TableExtent
{
    int content;    /// interior width in cells (h bar present)
    int viewport;   /// visible interior width
    int lines;      /// interior line count (v bar present)
    int shownLines; /// visible interior lines
}

/// A table's grid dimensions.
struct Dims
{
    size_t rows, cols;
}

/// A gutter fold marker (`FLD5`): the visual row a foldable region begins
/// on (the outermost when several start there), its fold key, and whether
/// the region is currently open (`▾`) or folded (`▸`).
struct FoldMarker
{
    size_t row;
    size_t key;
    bool open;
}

/**
`NAV5`: what a re-layout pins when the wrapped row count changes under it.

The scroll offset is a **visual row index**, and a visual row is a function of
the laid-out width — so a window resize, a `Ctrl-±` font step or a pane toggle
re-wraps the document and silently moves the reader. The offset is therefore
defined against the **source**: capture the byte offset showing at the top of
the pane, re-find it after the rebuild, and put it back where it was.

The two modes differ only in where inside a wrapped source line they land.
*/
enum ScrollAnchorMode : ubyte
{
    /// Keep the exact wrap segment: the top row after the rebuild is the last
    /// one whose content starts at or before the captured byte. A reader
    /// parked in the middle of a long paragraph stays in the middle of it.
    segment,
    /// Keep the source line: the captured byte snaps back to its line start,
    /// so the top row is that line's FIRST wrapped segment. Always exact, at
    /// the cost of a small upward jump when the top row was a continuation.
    line,
}

/**
The captured scroll position, in source terms (`NAV5`).

`src` is the byte offset of the first content visible at the top of the pane;
`rowsAbove` is how many rows of it sat above that content — the blank lines and
synthetic rows (borders, icons, spacing) that carry no source identity, so that
a gap above a heading survives the reflow too. An `src` of `size_t.max` means
"nothing to restore" (an empty document, or a view of pure chrome).
*/
struct ScrollAnchor
{
    size_t src = size_t.max;
    int rowsAbove;
    /// `src` is the first block of a windowed preview's segment, taken where
    /// no row was built: it restores to that segment's first row.
    bool segmentStart;

    bool valid() const @safe pure nothrow @nogc => src != size_t.max;
}

/// Maps `gui_ansi.Attr` bits onto the toolkit's per-span text chrome — the
/// decoded-ANSI fence renderer stamps these on its resolved-color spans.
TextStyle attrsToTextStyle(ubyte attrs) pure nothrow @nogc @safe
{
    TextStyle t;
    t.bold = (attrs & Attr.bold) != 0;
    t.italic = (attrs & Attr.italic) != 0;
    t.strikethrough = (attrs & Attr.strikethrough) != 0;
    if (attrs & Attr.underline)
        t.underline = UnderlineStyle.single;
    return t;
}

// Where a model builds its display list before copying it out: one buffer per
// thread, kept across builds, since a build finishes before the next starts.
private GcCmdBuffer displayScratch;

/**
The hit blocks a viewer stamps on its controls (`INP27`), one per kind, each
indexed by the source offset its control is anchored at: a fold by its
region's start, a fence's copy band, tab and bars by its `codeBody.start`, a
table's copy cutout and bars by its `span.start`.

$(LREF ViewerModel.claimHits) asks the host's registry for them under
`HitKey("doc-view.<member>", instance)`; each block is its key's whole slot,
so any offset of a document the slot can number is a valid index whatever
document the frame ends up showing. `ViewerHits.init` — a viewer nobody
claimed for — stamps no ids at all.
*/
struct ViewerHits
{
    HitBlock fold;          /// fold placeholders and gutter arrows
    HitBlock fence;         /// fence header (copy) bands
    HitBlock codeTab;       /// code-group tabs
    HitBlock tableCopy;     /// tables' copy cutouts
    HitBlock fenceHBar;     /// fences' horizontal bars
    HitBlock fenceVBar;     /// fences' vertical bars
    HitBlock tableHBar;     /// tables' horizontal bars
    HitBlock tableVBar;     /// tables' vertical bars

    /// Which bar `hit` is: its owner's source offset and axis.
    bool barOf(size_t hit, out size_t owner, out bool horizontal, out bool isFence) const @safe pure nothrow @nogc
    {
        if (fenceHBar.indexOf(hit, owner)) { horizontal = isFence = true; return true; }
        if (fenceVBar.indexOf(hit, owner)) { isFence = true; return true; }
        if (tableHBar.indexOf(hit, owner)) { horizontal = true; return true; }
        return tableVBar.indexOf(hit, owner);
    }
}

/// The ids each of a viewer's blocks spans: the whole slot, so a block covers
/// every source offset the registry can number.
enum size_t viewerHitSpan = HitRegistry.stride - 1;

/**
The shared document-pipeline Whole. The host configures the theme
list once, feeds documents through $(LREF setDocument), and drives
$(LREF applyTheme) / $(LREF relayout); every derived artifact (the laid-out
tree, its ops, the row identity index, hit targets, keyed cells, fence and
cell structure, match rects) is owned here and stays mutually consistent. GUI
interaction groups outside the document pipeline remain host-owned until
`HUE-O1`; no painter owns a second copy of document state.
*/
struct ViewerModel
{
    // ── configuration (set once by the host) ────────────────────────────────
    const(string)[] names;          /// theme names, parallel to `themes`
    immutable(Theme)[] themes;
    LabelSet labels;
    TsConfigCache* cache;           /// fence highlighting (null ⇒ plain bodies)
    /// Optional ` ```ansi ` fence decoder (the GUI's off-screen VT); without
    /// it ansi fences degrade to SGR-stripped plain text (hueFenceRenderer).
    AnsiLine[] delegate(const(char)[]) @system decodeAnsi;

    // ── the document ────────────────────────────────────────────────────────
    string title;
    string summary;
    /// Filesystem path of the viewed document when it has one (`.editorconfig`
    /// discovery and external formatters' `{path}` — the format preview).
    /// Empty for stdin/synthetic documents; hosts set it beside `setDocument`.
    string docPath;
    /// The format-preview session (`FMV`), lazily created on first toggle.
    /// Lives here — the one document model both backends drive — so the
    /// preview has exactly one owner and no per-backend state split (`RUL8`).
    DocumentSession fmt;
    const(char)[] source;
    string lang;                    /// canonical language (CST fold provider)
    /// The document's retained parse (`TSI`): the root tree + injected layer
    /// trees, parsed once per (lang, source) and shared by the fold provider
    /// and the tree-sitter inspector. `parsedFor` keys the validity — a new
    /// document (or reload) reparses lazily on first use.
    ParsedLayer*[] layers;
    private const(char)[] parsedFor; /// ditto
    private string parsedLang;       /// ditto
    const(HighlightEvent)[] events;
    PreviewModel preview;
    TwoslashReturn tw;              /// empty `code` ⇒ not a twoslash document
    DiffDoc diff;                   /// non-empty `files` ⇒ a diff document
    const(DiffSides)[] diffSides;   /// per-file side texts (`DVM5`)
    /// The changed-file session (`DVS4`): selection and fold state live here
    /// because they are view state — the `Document` supplies the initial value
    /// and this model is what `DVG1`/`DVG3` mutate.
    DiffSession diffSession;
    /// `DVG2`: show the unchanged regions the context window hid. Off by
    /// default — they render as a band saying how many lines they stand for.
    bool expandContext;
    /// `DVG2`: the individual regions the reviewer expanded, indexed by the
    /// document-global gap index. Independent of `expandContext`, so
    /// "expand this one" survives an "expand everything / fold everything"
    /// round trip.
    bool[] expandedGaps;
    /// `DVL3`: the diff layout the reviewer asked for. The view degrades it
    /// to unified when the pane is too narrow to read two panes in.
    DiffLayout diffLayout;
    /// `DVN2`: show the hunks classified formatting-only. Off by default —
    /// they fold to a dimmed badge — and a keystroke away, which is the
    /// demote-never-hide contract.
    bool showFormattingHunks;
    /// `DVN3`: the word- and token-level emphasis variants of `diff`'s rows.
    /// Both were computed at load (the parse is already paid for), so the
    /// structural view is a swap on this model's own rows.
    DiffEmphasis diffEmphasis;
    /// `DVT1`: per-file type overlays, parallel to `diff.files`. The host
    /// owns the analyzer sessions and attaches payloads here as they land;
    /// an unattached (or refused) entry simply renders plain rows.
    FileTypes[] diffTypes;
    /// `SEL9`: what the diff view shows, pane by pane, for a selection to
    /// read; `null` unless a diff is shown.
    DiffTextDomains diffText;
    size_t srcTotal;                /// source (physical) line count
    size_t[] lineStarts;
    bool showPreview;               /// decorated view vs raw source (Tab)
    /// The raw view with highlighting OFF — the third Tab stop (`VIW`):
    /// md cycles preview → highlighted → plain; non-md highlighted ↔ plain.
    bool plainSyntax;
    int tabWidth = 4;               /// tab stops in the raw view (--tab-width)
    bool listWhitespace;            /// vim `list` (--list-whitespace)
    bool codeLineNumbers = true;    /// in-panel fence numbers ('c' toggles)
    /// The host's text measurer: a GUI host's lays interface-face runs out at
    /// their real widths (`GLY10`); none measures in cells.
    DelegateMeasure measure;
    /// The face the preview's prose reads in (`MdViewOptions.proseRole`).
    FontRole proseRole = FontRole.inherit;

    // The document laid out in the host's faces only when its prose reads in
    // one: the measured wrap search asks the host for every candidate line,
    // minutes on a long document such as the credits, and a document all in
    // the cell font measures the same by its cells.
    // The frames land in `store`: `frames` in `layoutStore`, a layout read
    // only while it is made in `scratchLayout`.
    private Frame[] layoutDoc(in WidgetTree t, in Constraints c)
        => layoutDoc(t, c, layoutStore);

    // ditto
    private Frame[] layoutDoc(in WidgetTree t, in Constraints c, ref LayoutStore store)
        => proseRole == FontRole.inherit ? layout(t, c, CellMeasure.init, store)
            : layout(t, c, measure, store);
    private LayoutStore layoutStore, scratchLayout;

    /**
    Sets the preview's prose in `role` by the paragraphs of `host`: a window's
    (`STX4`, `docs/specs/ui/shaped-text.md`). A null host, and a view that is no
    preview, stays in cells. Lays the document out again when either changed.
    */
    void setProse(FontRole role, DelegateMeasure host)
    {
        const same = proseRole == role && measure.paragraphs is host.paragraphs;
        proseRole = host.paragraphs is null ? FontRole.inherit : role;
        measure = host;
        if (same)
            return;
        segmentKey = SegmentKey.init; // other fonts, other heights
        rebuild();
    }

    /// Before each frame that shows the document: names its paragraphs to
    /// their host, and lays it out again where any is gone. True if it did.
    bool keepProse()
    {
        if (!built || keepParagraphs(frames, paragraphs))
            return false;
        rebuild();
        return true;
    }

    // Who set the prose, null for cells. The host is no part of the model:
    // asking it where a letter is changes nothing here.
    private Paragraphs paragraphs() const @trusted pure nothrow @nogc
        => proseRole == FontRole.inherit ? null : cast(Paragraphs) measure.paragraphs;

    /// The source byte of what is shown at (`x`, `y`), in cells and parts of
    /// cells of the document, or -1.
    long sourceAt(float x, float y) const @safe => sourceOffsetAt(tree, frames, paragraphs, x, y);

    /// The boundary a drag at (`x`, `y`) selects to: the nearest edge of a
    /// letter in prose, a cell's character elsewhere; or -1.
    long boundaryAt(float x, float y) const @safe => sourceBoundaryAt(tree, frames, paragraphs, x, y);

    /// The boundary a press or drag anywhere in the document anchors to: as
    /// $(LREF boundaryAt) over text, else the nearest line's edge (`SEL12`).
    long nearestAt(float x, float y) const @safe => sourceNearestAt(tree, frames, paragraphs, x, y);

    /// ditto, finding only what is shown from the selection domain `domain`
    /// (`SEL9`).
    long nearestAt(float x, float y, size_t[2] domain) const @safe
        => sourceNearestAt(tree, frames, paragraphs, x, y, domain[0], domain[1]);

    /**
    `SEL9`: the selection domain a press at (`x`, `y`) starts in, as the
    first and last offset it holds: the pane of a diff under the point, its
    column when unified; elsewhere the whole document.
    */
    size_t[2] selectionDomainAt(float x, float y) const @safe
        => diffText is null ? wholeDomain : diffText.extent(diffText.paneAt(frames, x, y));

    /// ditto, the domain a selection anchored at `off` stays in.
    size_t[2] selectionDomainOf(long off) const @safe pure nothrow @nogc
    {
        DiffTextDomains.Pane p;
        return diffText !is null && off >= 0 && diffText.paneOf(cast(size_t) off, p)
            ? diffText.extent(p) : wholeDomain;
    }

    private enum size_t[2] wholeDomain = [0, size_t.max];

    /// The text a selection of `[lo, hi)` copies (`SEL4`, `SEL9`): the
    /// source's bytes, or what the diff pane holding the range shows.
    const(char)[] selectedText(size_t lo, size_t hi) const @safe pure nothrow @nogc
    {
        DiffTextDomains.Pane p;
        if (diffText !is null && diffText.paneOf(lo, p))
            return diffText.slice(lo, hi);
        return lo <= hi && hi <= source.length ? source[lo .. hi] : null;
    }

    // A row's source starts a scroll anchor (`NAV5`) only inside the
    // document's own bytes: a diff pane's text (`SEL9`) is laid out again
    // in the other layout on a resize, so an anchor there would land
    // anywhere.
    private static bool anchorsAt(size_t src) @safe pure nothrow @nogc
        => src < DiffTextDomains.base(DiffTextDomains.Pane.unified);

    /// Where the source bytes `[lo, hi)` are shown.
    CellSpan[] spansOf(size_t lo, size_t hi) const @safe => selectionSpans(tree, frames, paragraphs, lo, hi);

    // ditto, for its display list: built in the thread's scratch, then copied
    // into `opsStore`, the block every rebuild overwrites.
    private DrawOp[] displayListOf(in WidgetTree t, in Frame[] f)
    {
        displayScratch.reset();
        if (proseRole == FontRole.inherit)
            buildDisplayListInto(t, f, palette, pageFg, pageBg, displayScratch);
        else
            buildDisplayListInto(t, f, palette, pageFg, pageBg, displayScratch, measure);
        opsStore.length = displayScratch.length;
        () @trusted { opsStore.assumeSafeAppend(); }();
        opsStore[] = displayScratch.ops[];
        return opsStore;
    }

    // What `ops` is copied into: one block, overwritten by every rebuild,
    // rather than a fresh list per width.
    private DrawOp[] opsStore;
    /// `--code-overflow`: long fence lines scroll behind a per-fence
    /// viewport (default) or wrap in-panel.
    OverflowPolicy codeOverflow;
    /// `--code-max-lines`: a taller fence shows a vertical viewport of
    /// exactly this height plus an inner right track. 0 = never; -1 (the
    /// default) = auto — fit the whole box, borders included, in the pane.
    int codeMaxLines = -1;
    /// The document pane's height in cells, chrome excluded (the hosts keep
    /// it current) — what `auto` resolves against.
    int viewRows;

    /**
    Whether a rebuild lays out the markdown preview: the only view whose
    layout reads `viewRows` (the auto max-lines of its fences and tables).

    A host that re-fits fences when the pane's height changes asks this
    first. Every other view lays out the same at any height, so rebuilding
    one for a taller pane re-did the whole document for nothing — on a large
    source file, as long as the reflow the width change itself was waiting
    for.
    */
    bool buildsPreview() const @safe pure nothrow @nogc
        => !conflictOpen && showPreview && !diff.files.length && !tw.code.length
            && preview.present;

    /// The `viewRows` the preview's fences and tables were last fitted to: a
    /// host that debounces a pane-height change re-fits once the height it
    /// settles on differs from this.
    int fittedRows() const @safe pure nothrow @nogc => fittedRows_;
    private int fittedRows_ = -1;

    /// `codeMaxLines` resolved: an explicit value wins; `auto` fits the
    /// whole box — the body plus its two border rows — in the pane, so a
    /// document holding one long fence never needs a scroll to reach the
    /// bottom border. An unknown pane height (a static sink) never clips.
    int resolvedCodeMaxLines() const @safe pure nothrow @nogc
        => codeMaxLines >= 0 ? codeMaxLines : autoMaxLines;

    /// `--table-overflow` (`TBL7`): how a table wider than the pane behaves —
    /// the same `OverflowPolicy` the fences use.
    OverflowPolicy tableOverflow;
    /// `--table-max-lines` (`TBL8`): a table whose interior exceeds this many
    /// lines scrolls vertically (negative = auto, 0 = never).
    int tableMaxLines = -1;
    /// ditto — auto follows the code-max-lines formula.
    int resolvedTableMaxLines() const @safe pure nothrow @nogc
        => tableMaxLines >= 0 ? tableMaxLines : autoMaxLines;

    /// The auto clamp both max-lines options share: the whole box, borders
    /// included, fits the pane; unknown pane height never clips.
    private int autoMaxLines() const @safe pure nothrow @nogc
        => viewRows > 6 ? viewRows - 2 : 0;
    /// Per-fence scroll offsets, keyed by `codeBody.start` (scroll mode).
    FenceScroll[size_t] fenceScrollAt;
    /// Per-table scroll offsets, keyed by the table's `span.start`
    /// (scroll / wrap-at modes).
    TableScroll[size_t] tableScrollAt;
    /**
    The host paints code blocks' and tables' scroll itself — a window,
    whose canvas moves a keyed shift (`paintShift`, `LAY7`): scrolling one
    never rebuilds the document, which on a phone cost a frame at every
    cell crossed. A cell target (hue's terminal) leaves it off and rebuilds.
    */
    bool paintsBlockScroll;
    // The scrolls the tree was built at, so a painter shifts by the
    // difference (`paintShift`).
    private FenceScroll[size_t] builtFenceAt;
    private TableScroll[size_t] builtTableAt;
    /// The per-bar drag/hover machines (`SCV5`): one `ScrollView` per bar
    /// owner — a fence's (and a table's) — keyed by the owner's canonical
    /// bar key, so every bar keeps its own hover and easing phase instead of
    /// inheriting the previously touched bar's.
    ElementStore!ScrollView barSv;
    /// The canonical bar key being interacted with (`size_t.max` = none).
    size_t barSvActive = size_t.max;
    /// Fold placeholders keep their inline `▸ ` prefix — the TUI's one fold
    /// affordance; the GUI leaves this false (its gutter column carries it).
    bool inlineFoldMarker;

    // ── theme-resolved values ───────────────────────────────────────────────
    size_t themeIdx;
    ResolvedTheme current;
    RgbColor pageFg, pageBg, gutterFg;
    RgbColor[quoteBarCycle] quoteBars;
    RgbColor sbTrack, sbThumb;      /// link-tinted scrollbar chrome
    /// The slot palette every buildDisplayList call resolves against — the
    /// theme's effective palette with the link-tinted `track`/`thumb`
    /// entries written in, so the scrollbar COMPONENT paints the same
    /// chrome the hosts used to hand-mix (B-1, one color authority).
    Palette palette;

    // ── the widget pipeline (derived; rebuilt as one) ───────────────────────
    /// The widget arena, kept across rebuilds (`DSN9`). Every view kind
    /// builds into this one builder, and `rebuildTree` empties it first, so a
    /// scroll notch writes its nodes over storage the model already owns
    /// instead of asking the GC for a fresh ~850 KB. `tree` always aliases
    /// it — which is why the reset is the rebuild's FIRST act, after the
    /// anchor has been captured off the outgoing rows and before anything
    /// reads the outgoing tree.
    private Builder arena_;

    // What `rows` is built in: one block a rebuild overwrites, sized once to
    // the document (a window's rows included) rather than once per width.
    private DocRowStore rowStore;
    // ditto, for the rows `gutter` fills its channels from.
    private DocRowStore gutterRowStore;

    /**
    Everything the raw view's widget tree is built from, other than the width.

    The raw view never wraps (`TextWrap.none`), so its tree — the highlighted
    lines and the gutter numbered from them — is the same at any width, as
    long as these are: arrays by identity (a new document, parse or coverage
    is a new array), the rest by value. The channels are the ones reserved at
    the width being laid out, since the gutter's budget is a share of it.
    */
    private static struct RawTreeKey
    {
        const(char)[] source;
        const(HighlightEvent)[] events;
        string lang;
        const(void)* parse;
        bool plainSyntax;
        bool defaultOpen;
        const(size_t)[] foldExceptions;
        HitBlock foldHits;
        int tabWidth;
        bool listWhitespace, inlineFoldMarker;
        size_t themeIdx;
        RgbColor pageFg, gutterFg;
        bool hasCoverage;
        const(void)[] coverageGutter, coverageSpans;
        GutterChannel[] channels;

        bool same(in RawTreeKey o) const @safe pure nothrow @nogc
        {
            if (!(source is o.source && events is o.events && lang == o.lang
                && parse is o.parse && plainSyntax == o.plainSyntax
                && defaultOpen == o.defaultOpen && foldExceptions == o.foldExceptions
                && foldHits == o.foldHits && tabWidth == o.tabWidth
                && listWhitespace == o.listWhitespace
                && inlineFoldMarker == o.inlineFoldMarker && themeIdx == o.themeIdx
                && pageFg == o.pageFg && gutterFg == o.gutterFg
                && hasCoverage == o.hasCoverage && coverageGutter is o.coverageGutter
                && coverageSpans is o.coverageSpans && channels.length == o.channels.length))
                return false;
            foreach (i, ref const c; channels)
                if (c.id != o.channels[i].id || c.enabled != o.channels[i].enabled
                    || c.width != o.channels[i].width)
                    return false;
            return true;
        }
    }

    // The key the tree in the arena was built for; valid only while the raw
    // view built it.
    private RawTreeKey rawTreeKey;
    private bool rawTreeKept;
    // Set by `relayout` for the length of a rebuild that only changes the width.
    private bool reflowing;
    // Trees built since the model was made: what a test reads to tell a kept
    // tree from a rebuilt one, which look alike from outside.
    private size_t treeBuilds;
    private size_t layouts_;

    /// Layouts since the model was made: every rebuild lays the tree out
    /// again, kept or built. The display list and rows reuse their storage, so
    /// this, not their address, tells a caller one happened.
    size_t layouts() const @safe pure nothrow @nogc => layouts_;

    WidgetTree tree;
    Frame[] frames;
    DrawOp[] ops;
    DocRow[] rows;                  /// the identity channel, per visual row
    HoverTarget[] targets;
    KeyedRect[] cells;              /// source-keyed table-cell rects
    MdFence[] fences;
    MdCell[] cellList;
    size_t[] tableSpans;            /// each table's `span.start`, by table index
    Span[] tableSpanRanges;         /// each table's full span (wheel targeting)
    size_t copiedFenceSrc = size_t.max; /// body start of the just-copied fence
    size_t copiedTableSrc = size_t.max; /// span start of the just-copied table
    DisclosureState!size_t folds = DisclosureState!size_t(true);
    Span[] foldable;
    /// Every markdown link's source range + destination, derived with the
    /// tree. A link cannot be a hover target — a whole prose row is one `rich`
    /// widget and a `TextSpan` carries no `hitId` — so "is the pointer over a
    /// link?" is answered through the identity channel instead:
    /// `sourceOffsetAt` then a lookup here (`linkAt`).
    MdLinkRange[] mdLinks;
    /// The OSC 8 destinations the preview's spans index, in the order the view
    /// interned them. Handed to the TUI renderer so the terminal itself makes
    /// link text clickable; the GUI ignores it (there the hand cursor is the
    /// affordance).
    MdLinkTable mdLinkTable;
    /// The showing fence of each code group, by `codeBody.start` (`MDP22`)
    /// — source-anchored like the fold set, so a rebuild keeps the
    /// reader's tab.
    size_t[] activeCodeTabs;
    /// Horizontal overflow (IXB2): the widest laid-out right edge in doc
    /// cells, and the document's ScrollView (SCV1) — BOTH backends step
    /// the same machines; `hsb` remains the horizontal bar's short name.
    int contentCols;
    ScrollView scroll;
    ref inout(ScrollbarState) hsb() inout return @safe pure nothrow @nogc
        => scroll.h;
    FoldMarker[] foldMarkers;       /// gutter markers, derived with the rows
    int widthCols = -1;             /// the width the pipeline is laid out for
    // Built at least once; until then `held` is the position to show.
    private bool built;
    private ScrollAnchor held;

    /// The hit blocks the tree was built with — the host's, through
    /// `claimHits`; empty (nothing hit-testable) until it claims.
    ViewerHits hits;
    enum size_t tableKeyBase = 1;

    /**
    Asks `registry` for the viewer's hit blocks (`INP27`), under
    `HitKey("doc-view.<kind>", instance)` — `instance` tells this viewer from
    the application's others (a pane id). Call it on every frame the viewer is
    shown, after the registry's `beginFrame` and before the frame builds or
    hit-tests the document: the retained tree carries these blocks' ids, and a
    block not asked for is freed when the next frame begins.

    The blocks are the same frame after frame, so asking costs a lookup. When
    they are not — the viewer was hidden for a frame and its slots went back
    to the registry — the tree is rebuilt with the new ones; true then.
    */
    bool claimHits(ref HitRegistry registry, size_t instance = 0) @system
    {
        ViewerHits next;
        static foreach (name; __traits(allMembers, ViewerHits))
            static if (is(typeof(__traits(getMember, next, name)) == HitBlock))
                __traits(getMember, next, name) = registry.block(
                    HitKey("doc-view." ~ name, instance), viewerHitSpan);
        if (next == hits)
            return false;
        hits = next;
        rebuild();
        return true;
    }

    // ── scroll + search ─────────────────────────────────────────────────────
    long top;                       /// first visible visual row
    /// `NAV5`: how a re-layout re-finds the row it must keep at the top.
    ScrollAnchorMode anchorMode = ScrollAnchorMode.segment;
    /// `NAV6`: set while a resize has legitimately parked `top` past the
    /// last full screen, so the per-frame clamp leaves it alone.
    package bool anchorOvershoot;
    /// How `search` matches. Resolved from `SearchSettings` by the host, so the
    /// window and the terminal cannot hold different policies (`UIA13`).
    SearchPolicy searchPolicy;

    Match[] matches;
    size_t curMatch;
    CellSpan[][] matchRects;        /// per-match boxes via the identity channel
    CoveragePlan coverage;          /// code coverage overlay plan
    bool hasCoverage;

    /// The document's gutter channels, left to right. Rebuilt with the
    /// document rather than per frame: a channel's width is a property of the
    /// file, and recomputing it under the layout is how a gutter oscillates.
    GutterChannel[] channels;

    /// Horizontal cells per keystroke scroll (`scroll.hScrollStep`); a
    /// field since the config owns it, seeded with the historical 8.
    long hScrollStep = 8;

@system:

    /// Whether the file line-number channel is on (`NUM2`; `l` toggles it).
    bool lineNumbers = true;

    /// Whether the shared icon channel is on. Off leaves no strip at all, so
    /// the code moves one column left — every channel is toggleable and none
    /// renders an empty lane when disabled.
    bool foldColumn = true;

    /// Whether the coverage counts get a strip. Separate from `hasCoverage`:
    /// one says an artifact was found, this says the reader wants the column.
    bool coverageColumn = true;

    /**
    Applies a `--gutter` selection, addressing channels by name.

    Channels are addressable by `id` (`GUT5`/`GUT9`), so the selection is a list
    of them rather than one flag per strip — which is what keeps the surface
    from growing a `--blame-column` and a `--diagnostics-column` as providers
    land. The short names are the ids without their `chrome.`/`overlay.` prefix,
    and the full id is accepted too so what the model calls a channel and what
    the reader types are the same word.

    Params:
        spec = `all`, `none`, or a comma-separated list of channel names

    Returns: `false` when a name matched nothing, having applied the rest — the
        caller reports it; an unknown channel is a typo worth a message, not a
        reason to render no gutter at all.
    */
    bool setGutterChannels(const(char)[] spec)
    {
        GutterSelection sel;
        const ok = sel.parse(spec);
        lineNumbers = sel.numbers;
        foldColumn = sel.icons;
        coverageColumn = sel.coverage;
        return ok;
    }

    /// The channels this document shows, with their widths but no cells yet.
    ///
    /// Widths are **reserved**, never derived from the data. A channel's data
    /// arrives asynchronously — a coverage artifact is read after the first
    /// paint, live types a second later — and a gutter that sizes itself to
    /// what it happens to hold widens when the data lands, shifting every line
    /// of code sideways under the reader. Reserving is also structural here:
    /// the document is laid out at the content width *before* its rows exist,
    /// so the chrome's width has to be known first.
    GutterChannel[] reservedChannels()
    {
        GutterChannel[] chans;
        // The shared icon slot, one cell wide. Reserved only when the document
        // has foldable regions, because folds are its sole provider today —
        // once a second one exists the condition becomes "any provider has
        // something to say about this file", not "this file folds".
        if (foldColumn && foldable.length)
            chans ~= GutterChannel(id: iconChannelId, width: 1,
                priority: iconChannelPriority);
        // `NUM3`: from the source line count, so wrapping never changes it.
        if (lineNumbers && srcTotal > 0)
            chans ~= GutterChannel(id: lineNumberChannelId,
                width: lineNumberWidth(srcTotal), priority: lineNumberChannelPriority);
        if (coverageColumn && hasCoverage)
            chans ~= GutterChannel(id: coverageChannelId,
                width: cast(int) maxCountWidth, priority: coverageChannelPriority);
        return withinBudget(chans, gutterBudget);
    }

    /// The cells the gutter may occupy on the current pane.
    ///
    /// A third, which is a judgement rather than a derivation — but a bounded
    /// one. Three strips already come to nine or ten cells and a blame lane
    /// would roughly double that, so on a split pane the chrome can outgrow the
    /// code it annotates. A share rather than a constant because the thing
    /// being protected is the *reader's text*, and how much of it a fixed nine
    /// cells costs depends entirely on how wide the pane is.
    ///
    /// Before the first layout there is no pane to take a share of, so nothing
    /// is dropped — the channels are reserved in full and the next relayout
    /// applies the budget for real.
    int gutterBudget() const => widthCols <= 0 ? int.max : widthCols / 3;

    /**
    Composes the document's gutter around `docRoot`, in two layout passes.

    The chrome cannot be built before the document is laid out: which visual
    row carries which source line is not knowable until then, and a wrapped
    line must be numbered once rather than per row (`NUM1`). So the document is
    laid out alone at the *content* width, its rows are read back, the channels
    are filled from them, and the same arena is re-rooted around it.

    The content width is `widthCols` minus the reserved chrome, so the document
    wraps identically in both passes — the cells are indexed by visual row, and
    a row count that changed between them would slide every one.
    */
    /**
    The leading columns that must not scroll sideways with the content.

    The gutter is inside the document tree, which is what gives every backend
    the same chrome from one producer — and it is also why a host cannot simply
    pan the whole display list any more. Panning it takes the line numbers off
    the left edge with the code, which is exactly the thing a line-number gutter
    must never do.

    So the horizontal camera is split at this column: ops entirely left of it
    are painted unscrolled, everything else is panned. Both hosts read it, and
    it is `0` whenever the gutter is off — in which case the split is a no-op
    and the paint is one pass, as it was.
    */
    int pinnedCols() const @safe pure nothrow @nogc => gutterWidth(channels);

    /// The width the document itself is laid out at: the pane minus the chrome
    /// the reserved channels take. Every producer that wraps its own content
    /// asks for this rather than subtracting a gutter width it would first have
    /// to know about.
    int contentWidthCols() => widthCols - gutterWidth(reservedChannels());

    WidgetTree gutter(ref Builder b, uint docRoot, size_t firstRow = 0)
    {
        channels = reservedChannels();
        const chrome = gutterWidth(channels);
        // The document scrolls sideways under the pane's clip, and its bar is
        // sized from how far its lines run past the pane (`contentCols`), so
        // they must keep their width in the display list (`LAY16`).
        b.nodes[docRoot].scrollsX = true;
        auto pass1 = b.finish(docRoot);
        const rows1 = documentRows(pass1,
            layoutDoc(pass1, Constraints(maxW: widthCols - chrome), scratchLayout), gutterRowStore,
            paragraphs: paragraphs);
        if (channels.length == 0)
            return pass1;
        fillChannels(channels, rows1);
        return b.finish(withGutterColumns(b, channels, rows1.length, docRoot, firstRow));
    }

    /// Fills `chans` from the laid-out rows.
    void fillChannels(ref GutterChannel[] chans, in DocRow[] rows)
    {
        size_t lineOf(size_t off) @safe => srcLineOf(lineStarts, off);

        foreach (ref ch; chans)
        {
            if (ch.id == lineNumberChannelId)
                ch.cells = lineNumberCells(rows, ch.width, &lineOf);
            else if (ch.id == coverageChannelId)
                ch.cells = coverageChannel(coverage, rows, &lineOf).cells;
            else if (ch.id == iconChannelId)
            {
                // Derived here rather than left to `derive`: the arrows are
                // indexed by visual row, and the rows only exist once the
                // document has been laid out. `derive` recomputes the same
                // list from the final tree for the host's other readers.
                foldMarkers = foldMarkersOf(rows, foldable, folds);
                ch.cells = iconCells(foldMarkers, rows.length, ch.width,
                    hits.fold);
            }
        }
    }

@system:

    /// Overload that loads state directly from a `Document`.
    void setDocument(Document doc)
    {
        setDocument(doc.title, "", doc.source, doc.events, doc.preview,
            doc.twoslash, doc.lang, doc.diffDoc, doc.diffSides,
            doc.diffSession, doc.diffEmphasis, doc.coverage, doc.hasCoverage);
    }

    /// Replaces the viewed document: content swaps, scroll/search/folds
    /// reset, the pipeline rebuilds at the current width.
    void setDocument(string title_, string summary_, const(char)[] source_,
        const(HighlightEvent)[] events_, PreviewModel preview_,
        TwoslashReturn tw_, string lang_ = null, DiffDoc diff_ = DiffDoc.init,
        const(DiffSides)[] diffSides_ = null,
        DiffSession diffSession_ = DiffSession.init,
        DiffEmphasis diffEmphasis_ = DiffEmphasis.init,
        CoveragePlan coverage_ = CoveragePlan.init,
        bool hasCoverage_ = false)
    {
        title = title_;
        summary = summary_.length ? summary_ : (hasCoverage_ ? coverage_.summaryBanner : "");
        source = source_;
        lang = lang_;
        events = events_;
        preview = preview_;
        tw = tw_;
        diff = diff_;
        diffSides = diffSides_;
        diffSession = diffSession_;
        // `DST5`: an edit belongs to the document it was opened on.
        diffEditOpen = diffEditing = diffEditSaved = false;
        diffRowCursor = size_t.max;
        conflictOpen = false;
        composing = false;
        diffEmphasis = diffEmphasis_;
        coverage = coverage_;
        hasCoverage = hasCoverage_;
        srcTotal = lineCount(source);
        lineStarts = buildLineStarts(source);
        showPreview = preview.present || tw.code.length != 0
            || diff.files.length != 0;
        top = 0;
        matches = null;
        matchRects = null;
        curMatch = 0;
        copiedFenceSrc = size_t.max;
        copiedTableSrc = size_t.max;
        plainSyntax = false;
        fenceScrollAt = null;
        barSv = typeof(barSv).init;
        barSvActive = size_t.max;
        folds = DisclosureState!size_t(true);
        // A new document invalidates the format preview's restore pair —
        // the session drops to off (`FMV4` must never restore across docs).
        if (fmt !is null)
            fmt.documentChanged();
        // `NAV5`: a new document has nowhere to keep. The outgoing rows
        // describe the outgoing buffer, so drop them before the rebuild —
        // otherwise the anchor would restore the previous file's position.
        rows = null;
        rebuild();
    }

    /**
    `FMV3`/`FMV4`: replaces only the displayed text and its highlight stream
    (the format preview's buffer swap), keeping the document identity and the
    diff/preview state. The viewport survives clamped (`FMV5`); search and
    folds reset so they recompute against the new buffer (`FMV6`). The
    retained parse re-keys automatically: `ensureParsed` compares by slice
    identity, and every formatted buffer is a fresh allocation — pass
    `layers_` when the caller already parsed `source_` (the layer-returning
    `highlightInjected` overload) so that re-parse never happens.
    */
    void swapContent(const(char)[] source_, const(HighlightEvent)[] events_,
        ParsedLayer*[] layers_ = null)
    {
        source = source_;
        events = events_;
        // A caller that highlighted `source_` already parsed it, and the
        // parse is the expensive half. Adopting its layers here is what
        // stops `ensureParsed` from parsing the same bytes a second time
        // during the rebuild below — the format preview's per-width cost.
        if (layers_ !is null)
        {
            layers = layers_;
            parsedFor = source_;
            parsedLang = lang;
        }
        srcTotal = lineCount(source);
        lineStarts = buildLineStarts(source);
        matches = null;
        matchRects = null;
        curMatch = 0;
        // Everything keyed by a SOURCE OFFSET or an element identity dies with
        // the old buffer: a reformat moves every fence, table and copy anchor.
        // `setDocument` clears the same set — the difference here is that the
        // viewport (`FMV5`) and the user's view mode survive the swap.
        copiedFenceSrc = size_t.max;
        copiedTableSrc = size_t.max;
        fenceScrollAt = null;
        barSv = typeof(barSv).init;
        barSvActive = size_t.max;
        folds = DisclosureState!size_t(true);
        // `FMV5` is `NAV5` here: the reformat moves every byte, but the
        // anchor is a byte offset into the OLD buffer and the new one is a
        // reflow of the same text — near enough that the reader stays put.
        rebuild();
    }

    /**
    `DSN4`: re-materializes a WINDOWED document's content — new rows for the
    same document, at the same place in the same view.

    A scroll is not a document swap and must not read as one. `setDocument`
    and `swapContent` both drop everything keyed by an element identity,
    including the scrollbar's drag machine — which is fatal here, because
    the drag is what asked for the new rows: the first delta wiped the
    machine that was tracking the pointer, and the bar lost capture after
    one step. The projection, the viewport, the drag and the selection all
    describe the VIEW, and the view did not change; only the slice of it
    that is built did.
    */
    void remateralizeWindow(const(char)[] source_,
        const(HighlightEvent)[] events_, PreviewModel preview_)
    {
        source = source_;
        events = events_;
        preview = preview_;
        srcTotal = lineCount(source);
        lineStarts = buildLineStarts(source);
        // Offsets into the outgoing buffer name cells that are no longer
        // built, so the copy-flash anchors go; the search rects recompute
        // from `derive`. Everything else — `barSv`, `tableScrollAt`, the
        // folds, the view mode — belongs to the view and stays.
        matches = null;
        matchRects = null;
        curMatch = 0;
        copiedFenceSrc = size_t.max;
        copiedTableSrc = size_t.max;
        rows = null;
        rebuild();
    }

    /**
    Ensures the retained parse matches the current document. Lazy: the parse
    runs on first use (a fold rebuild, the inspector opening), not in
    `setDocument` — many documents never need a tree. A failed parse is
    cached as "no layers" so a broken document does not reparse per frame;
    a reload (new `source` value) invalidates by identity.
    */
    void ensureParsed()
    {
        import sparkles.syntax.ts.highlighter : parseLayers;

        if (cache is null || lang.length == 0 || source.length == 0)
        {
            layers = null;
            parsedFor = null;
            parsedLang = null;
            return;
        }
        if (parsedFor is source && parsedLang == lang)
            return;
        layers = null;
        ParsedLayer*[] fresh;
        if (!parseLayers(*cache, lang, source, fresh).hasError)
            layers = fresh;
        parsedFor = source;
        parsedLang = lang;
    }

    /// The retained root layer, or `null` when the document has none (no
    /// grammar, plain text, a failed parse).
    ParsedLayer* rootLayer() return @safe pure nothrow @nogc
        => layers.length ? layers[0] : null;

    /// Whether the horizontal bar is live (content wider than the pane).
    bool hOverflows() const @safe pure nothrow @nogc
        => contentCols > widthCols && widthCols > 2;

    /**
    Scrolls the view sideways by `delta` cells, clamped to the content.

    `IXB2` gave the view a horizontal offset and a bar to drag, and that is
    all it gave: content wider than the pane — a box-drawn table, a long code
    line — could only be reached with a pointer, on a scrollbar one cell tall.
    Over SSH on a phone that is not a scrollbar, it is a dare. So the offset
    is a model operation now, and the keys and the wheel both drive it.

    Returns `false` when there is nothing to scroll (the content fits, or the
    offset is already at that end), so a caller can leave the key unhandled
    rather than redrawing for nothing.
    */
    bool scrollHorizontal(long delta) @safe pure nothrow @nogc
    {
        if (delta == 0 || !hOverflows)
            return false;
        const limit = contentCols - widthCols;
        auto next = cast(long) hsb.offset + delta;
        if (next < 0)
            next = 0;
        if (next > limit)
            next = limit;
        if (next == hsb.offset)
            return false;
        hsb = hsb.scrolledTo(next);
        return true;
    }

    /// Out to the right edge. The pair to $(LREF scrollHomeHorizontal), and
    /// not just for symmetry: a wide table's last columns are usually the
    /// point of scrolling at all, and stepping there eight cells at a time is
    /// the thing this whole change exists to stop asking of a reader.
    bool scrollEndHorizontal() @safe pure nothrow @nogc
    {
        if (!hOverflows)
            return false;
        const limit = contentCols - widthCols;
        if (hsb.offset == limit)
            return false;
        hsb = hsb.scrolledTo(limit);
        return true;
    }

    /// Back to the left edge — the cheap way out of a wide table, and the
    /// reason the offset is not sticky state a reviewer has to undo by hand.
    bool scrollHomeHorizontal() @safe pure nothrow @nogc
    {
        if (hsb.offset == 0)
            return false;
        hsb = hsb.scrolledTo(0);
        return true;
    }

    /// Resolves theme `i` (colors + quote bars + scrollbar tint) and rebuilds
    /// the pipeline so the view follows.
    void applyTheme(size_t i)
    {
        themeIdx = i;
        current = resolveTheme(themes[i], labels);
        pageFg = toRgb(current.defaults.fg, hardFallbackFg);
        pageBg = toRgb(current.defaults.bg, hardFallbackBg);
        gutterFg = mix(pageFg, pageBg, 0.5); // muted line numbers
        quoteBars = quoteBarColors(current, pageFg, pageBg);
        // Scrollbar chrome: tint toward the theme's link color so the hover
        // track and thumb read as a distinct hue against the grayscale bands.
        const linkC = toRgb(current[current.labels.resolve("markup.link")].fg,
            pageFg);
        sbTrack = mix(pageBg, linkC, 0.22);
        sbThumb = mix(pageBg, linkC, 0.5);
        palette = themes[i].effectivePalette;
        palette.fg[Slot.track] = Color.fromRgb(sbTrack);
        palette.fgAlpha[Slot.track] = 0xFF;
        palette.fg[Slot.thumb] = Color.fromRgb(sbThumb);
        palette.fgAlpha[Slot.thumb] = 0xFF;
        rebuild();
    }

    /// Lays the pipeline out for a new width.
    ///
    /// A width change keeps what the width does not reach: while every input
    /// of the raw view's tree is unchanged (`RawTreeKey`), the tree is laid
    /// out again rather than rebuilt — on a large source file, the
    /// highlighting walk and the gutter's own layout pass, half the reflow.
    /// Every other view, and any rebuild not caused by a width change,
    /// rebuilds in full.
    void relayout(int widthCols_)
    {
        reflowing = widthCols >= 0 && widthCols_ != widthCols;
        scope (exit)
            reflowing = false;
        widthCols = widthCols_;
        rebuild();
    }

    // The raw view's tree key, as the model stands now.
    private RawTreeKey currentRawTreeKey()
    {
        return RawTreeKey(
            source: source,
            events: events,
            lang: lang,
            parse: rootLayer,
            plainSyntax: plainSyntax,
            defaultOpen: folds.defaultOpen,
            foldExceptions: folds.exceptions,
            foldHits: hits.fold,
            tabWidth: tabWidth,
            listWhitespace: listWhitespace,
            inlineFoldMarker: inlineFoldMarker,
            themeIdx: themeIdx,
            pageFg: pageFg,
            gutterFg: gutterFg,
            hasCoverage: hasCoverage,
            coverageGutter: coverage.gutterItems,
            coverageSpans: coverage.inlineSpans,
            channels: reservedChannels());
    }

    // Whether this rebuild is a width change the raw view's tree survives.
    private bool keepsRawTree()
    {
        if (!reflowing || !rawTreeKept || conflictOpen
            || (showPreview && (diff.files.length || tw.code.length || preview.present)))
            return false;
        ensureParsed();
        return currentRawTreeKey().same(rawTreeKey);
    }

    /**
    `NAV5`: the source position showing at the top of the pane.

    Walks DOWN from `top` to the first row carrying source identity — the
    first thing the reader can actually see — and records how far it had to
    walk, so the blank rows above it come back too. Walking down rather than
    up matters at a section break: the anchor becomes the heading, not the
    trailing line of the paragraph before the gap.
    */
    ScrollAnchor captureAnchor() const @safe pure nothrow @nogc
    {
        if (!built)
            return held;
        if (rows.length == 0 || top < 0)
            return ScrollAnchor.init;
        // A windowed preview scrolled past its window: the rows there were
        // never built, so the anchor is the first segment starting at or
        // below the top, placed by its height.
        if (windowLive && rawWindow && (top < window.top || top >= window.bottom))
        {
            const line = rawRows.lineOfRow(cast(size_t) top);
            return ScrollAnchor(line < lineStarts.length ? lineStarts[line] : source.length, 0);
        }
        if (windowLive && segments.length && (top < window.top || top >= window.bottom))
        {
            size_t at = segments.segmentAtRow(top);
            if (segments.topOf(at) < top && at + 1 < segments.length)
                ++at;
            return ScrollAnchor(segmentSource(at), cast(int)(segments.topOf(at) - top),
                segmentStart: true);
        }
        auto from = cast(size_t) top;
        if (from >= rows.length)
            from = rows.length - 1;
        foreach (i; from .. rows.length)
            if (anchorsAt(rows[i].srcStart))
                return ScrollAnchor(rows[i].srcStart, cast(int)(i - from));
        return ScrollAnchor.init;
    }

    /**
    `NAV5`: the row that puts `a` back where it was, or `-1` when the anchor
    finds nothing in the rebuilt rows.

    A single forward scan, deliberately: the row list is only *mostly* ordered
    by source offset (a table's cells, a code group's tabs and a diff's two
    sides all interleave), so a binary search would answer confidently and
    wrongly. The scan costs what `documentRows` already cost to build.
    */
    long rowForAnchor(in ScrollAnchor a) const @safe pure nothrow @nogc
    {
        if (!a.valid || rows.length == 0)
            return -1;
        if (a.segmentStart && windowLive && segments.length)
            return segments.topOf(segments.segmentOfSource(preview.doc.root.children, a.src));
        // `line` mode re-targets the anchor at its source line's start, so
        // the "first row at or after" branch lands on segment 0 of that line.
        size_t target = a.src;
        if (anchorMode == ScrollAnchorMode.line)
            foreach_reverse (start; lineStarts)
                if (start <= target)
                {
                    target = start;
                    break;
                }
        // Ties are the whole difficulty: a fence's header row and the
        // paragraph above it can both report the same start (the header
        // carries the fence's own span), so "the last row at or before" would
        // scroll past the paragraph. Take the FIRST row achieving the closest
        // start on each side — the earliest row that shows that content.
        long atOrBefore = -1, atOrAfter = -1;
        size_t bestBefore, bestAfter;
        foreach (idx, ref const r; rows)
        {
            if (!anchorsAt(r.srcStart))
                continue;
            if (r.srcStart <= target)
            {
                if (atOrBefore < 0 || r.srcStart > bestBefore)
                {
                    atOrBefore = cast(long) idx;
                    bestBefore = r.srcStart;
                }
            }
            else if (atOrAfter < 0 || r.srcStart < bestAfter)
            {
                atOrAfter = cast(long) idx;
                bestAfter = r.srcStart;
            }
        }
        final switch (anchorMode)
        {
            // The exact segment: the last row that starts no later than the
            // captured byte still shows it.
            case ScrollAnchorMode.segment:
                return atOrBefore >= 0 ? atOrBefore : atOrAfter;
            // The line: its first row is the first one reaching the line
            // start, which is `atOrBefore` when a row starts exactly there.
            case ScrollAnchorMode.line:
                if (atOrBefore >= 0 && rows[cast(size_t) atOrBefore].srcStart == target)
                    return atOrBefore;
                return atOrAfter >= 0 ? atOrAfter : atOrBefore;
        }
    }

    /**
    `NAV5`/`NAV6`: puts the captured position back at the top of the pane.

    The bottom clamp deliberately does NOT apply: a taller pane must not drag
    the first line up to keep the document's tail flush with the bottom edge
    (issue #299). `top` may legally exceed the last full screen afterwards —
    `anchorOvershoot` records that so the per-frame clamp allows it, and a
    downward scroll simply refuses to go further.
    */
    void restoreAnchor(in ScrollAnchor a) @safe pure nothrow @nogc
    {
        // No rows yet: the first build lays out around this position.
        if (!built)
        {
            held = a;
            return;
        }
        const row = rowForAnchor(a);
        if (row < 0)
        {
            clampView();
            return;
        }
        auto want = row - a.rowsAbove;
        if (want < 0)
            want = 0;
        top = want;
        clampView();
        anchorOvershoot = true;
    }

    /**
    `NAV6`: the row extent to publish to a scroll container.

    Normally the document's own row count. While a resize has parked the view
    past the last full screen, it is the document PLUS that trailing space —
    the container's clamp would otherwise snap the offset back the moment it
    round-trips through the scroll model, undoing the pinned first line. The
    inflation lasts exactly as long as the overshoot does.
    */
    long scrollExtent(long visRows) const @safe pure nothrow @nogc
    {
        const total = cast(long) rows.length;
        const reach = top + visRows;
        return anchorOvershoot && reach > total ? reach : total;
    }

    /// ditto, against the pane height the backends publish in `viewRows`.
    long scrollExtent() const @safe pure nothrow @nogc
        => scrollExtent(viewRows);

    /// The last `top` that fills a `visRows`-tall pane with content.
    long maxTopFor(long visRows) const @safe pure nothrow @nogc
    {
        const over = cast(long) rows.length - visRows;
        return over > 0 ? over : 0;
    }

    /**
    `NAV3`: the per-frame safety clamp — `top` must address a real row.

    It is no longer the `[0, maxTop]` clamp it was: `maxTop` depends on the
    pane height, and enforcing it every frame is exactly what moved the first
    line when the window grew (issue #299). Filling the pane is the job of the
    scroll operations (`scrollVertical`), which is where the user asks for it.
    */
    void clampView() @safe pure nothrow @nogc
    {
        const last = rows.length ? cast(long) rows.length - 1 : 0;
        if (top > last)
            top = last;
        if (top < 0)
            top = 0;
    }

    /**
    `NAV6`: scrolls `delta` visual rows in a `visRows`-tall pane.

    Downward travel stops at `maxTopFor(visRows)` as it always has — with one
    exception: when a resize has already parked `top` beyond that (`NAV5` kept
    the first line pinned over a document tail too short to fill the pane),
    down is simply refused rather than snapping the view. Scrolling up out of
    the overshoot clears it, and normal clamping resumes.

    Returns `true` iff `top` moved.
    */
    bool scrollVertical(long delta, long visRows) @safe pure nothrow @nogc
    {
        const before = top;
        auto next = top + delta;
        const limit = maxTopFor(visRows);
        if (next > limit)
        {
            // Inside a resize overshoot the clamp does not snap the view: it
            // only refuses to travel FURTHER down. Upward travel is free, and
            // re-entering the clamp below restores ordinary behaviour.
            if (anchorOvershoot && top > limit)
                next = next > top ? top : next;
            else
                next = limit;
        }
        if (next < 0)
            next = 0;
        top = next;
        clampView();
        if (top <= limit)
            anchorOvershoot = false;
        return top != before;
    }

    /// `NAV6`, against the pane height both backends already publish in
    /// `viewRows` — the form ordinary scrolling uses.
    bool scrollVertical(long delta) @safe pure nothrow @nogc
        => scrollVertical(delta, viewRows);

    /// The last `top` filling the current pane (`viewRows`).
    long maxTop() const @safe pure nothrow @nogc => maxTopFor(viewRows);

    /// `NAV6`: jumps straight to `row` (goto, search, fold, diff navigation).
    /// Unlike `scrollVertical` this is not a clamp against the pane height —
    /// the caller named the row it wants at the top.
    void scrollTo(long row) @safe pure nothrow @nogc
    {
        top = row;
        clampView();
        anchorOvershoot = false;
    }

    /// Rebuilds the active view's pipeline: view → layout → display list,
    /// plus the derived row index, hit targets, keyed cells, document
    /// structure, and the search-match rects — all in lockstep.
    ///
    /// `NAV5`: every rebuild re-wraps, so every rebuild pins the reader's
    /// place — the anchor is captured from the OUTGOING rows and restored
    /// against the incoming ones. Callers that mean to move the view (a
    /// goto, a diff jump) set `top` *after* the rebuild and win.
    void rebuild()
    {
        // Not laid out yet (`widthCols < 0`): a document set and themed
        // before its pane has a width is built once, by the first
        // `relayout`, not at a width nothing will show. Restoring a session
        // built every document two or three times before its first frame.
        if (widthCols < 0)
            return;
        const anchor = captureAnchor();
        built = true;
        held = ScrollAnchor.init;
        rebuildTree(anchor);
        restoreAnchor(anchor);
    }

    private void rebuildTree(ScrollAnchor anchor = ScrollAnchor.init)
    {
        ++layouts_;
        if (keepsRawTree())
        {
            // Laid out again at the new width; nothing in the tree moved.
            frames = layoutDoc(tree, Constraints(maxW: widthCols));
            ops = displayListOf(tree, frames);
            derive(withTargets: foldable.length != 0);
            padRawWindow();
            return;
        }
        rawTreeKept = false;
        windowLive = rawWindow = false;
        ++treeBuilds;
        // The outgoing tree dies here: from this point on `tree` aliases
        // storage the builder is about to overwrite.
        arena_.reset();
        diffText = null;
        if (conflictOpen)
        {
            // `CFV2`: the conflicted file as its plain text and its aligned
            // conflicts, or the file in the editor while it is edited.
            foldable = null;
            tree = viewConflict(conflict, widthCols, conflictHint);
            tree.nodes[tree.root].scrollsX = true;
            frames = layoutDoc(tree, Constraints(maxW: widthCols));
            ops = displayListOf(tree, frames);
            derive(withTargets: false);
            cells = keyedRects(tree, frames);
            fences.length = 0;
            cellList.length = 0;
            return;
        }
        if (showPreview && diff.files.length)
        {
            // A diff document (`DVL1`/`DVL4`): the unified diff widget view;
            // Tab (`showPreview = false`) falls through to the raw view of
            // the backing patch text.
            import sparkles.doc_view.diff_view : DiffViewOptions;

            // DVM5: per-file re-highlight of the known sides; the view
            // layers the diff tints over the syntax colors.
            foldable = null;   // the diff view has its own channels; see above
            DiffViewOptions dopt;
            dopt.foldFormattingOnly = !showFormattingHunks;
            dopt.layout = diffLayout;
            // `DCM1`/`DCM2`: the comment cursor, once moved, and a comment being
            // written under its row.
            dopt.cursorRow = diffRowCursor;
            if (composing)
            {
                dopt.composer = &composer.state;
                dopt.composerRow = composerRow;
                dopt.composerHint = composerHint;
            }
            dopt.expandContext = expandContext;
            dopt.expandedGaps = expandedGaps;
            // `SEL9`: the text the view's selection reads, pane by pane.
            diffText = new DiffTextDomains;
            dopt.selectable = diffText;
            // The SIDES always go in; only the re-highlighting renderer is
            // conditional. They carry the texts `DVG2` expands an unchanged
            // region from, which needs no grammar — passing null here cost
            // expansion its source whenever no cache was configured.
            if (diffEditOpen)
            {
                // `DST5`: the edited file alone, its new side the editor's
                // text, every line shown so the caret is never in a fold.
                // Highlighting waits until the edit settles (`EDR3`).
                import sparkles.doc_view.diff_session : buildDiffSession;
                import sparkles.doc_view.document : DiffSides;

                auto live = buildDiffSession(diffEdit.doc);
                live.threads = diffSession.threads;
                if (live.entries.length && diffEdit.dirty)
                    live.entries[0].display ~= " · edited";
                dopt.expandContext = true;
                if (diffEditing)
                    dopt.editing = &diffEdit.state();
                const lang = diffEdit.entry < diffSides.length ? diffSides[diffEdit.entry].lang : null;
                const sides = [DiffSides(lang, diffEdit.oldText, diffEdit.text)];
                tree = viewDiffDoc(diffEdit.doc, dopt, sides,
                    cache !is null && diffEdit.styled
                        ? highlightedFenceRenderer(cache, &current, pageFg) : null,
                    live, null, widthCols);
            }
            else
                tree = viewDiffDoc(diff, dopt, diffSides,
                    cache !is null
                        ? highlightedFenceRenderer(cache, &current, pageFg) : null,
                    diffSession, diffTypes, widthCols);
            // Scrolled sideways by this model, like every document (`LAY16`).
            tree.nodes[tree.root].scrollsX = true;
            frames = layoutDoc(tree, Constraints(maxW: widthCols));
            ops = displayListOf(tree, frames);
            derive(withTargets: false);
            // `DVG1`: the file containers are keyed, so their laid-out rows
            // are a lookup rather than a re-walk of the tree.
            cells = keyedRects(tree, frames);
            fences.length = 0;
            cellList.length = 0;
            return;
        }
        if (showPreview && tw.code.length)
        {
            // A twoslash document: the whole-document widget view (code lines
            // as resolved spans + fused decorations + interleaved blocks).
            // The coverage overlay is attached to the *file*, and this view
            // renders the same file — so it carries the same channels. Live
            // types arrive asynchronously and switch to this producer a second
            // or two after open; without this the gutter vanished exactly then.
            //
            // Cleared BEFORE the channels are reserved, not after the build:
            // `reservedChannels` reads it, and the previous document's regions
            // would reserve an icon strip this view puts no arrows in.
            foldable = null;
            alias b = arena_;
            const docRoot = viewTwoslashDocumentInto(b, tw, events,
                thisCurrent(), pageFg, cache,
                contentWidthCols,
                CodeViewOptions(
                    tintedRanges: hasCoverage ? coverageTintedRanges(coverage) : null));
            tree = gutter(b, docRoot);
            frames = layoutDoc(tree, Constraints(maxW: widthCols));
            ops = buildDisplayList(tree, frames,
                defaultTwoslashPalette(schemeForBackground(pageBg)),
                pageFg, pageBg);
            derive(withTargets: true);
            cells = null;
            fences.length = 0;
            cellList.length = 0;
            return;
        }
        if (!showPreview || !preview.present)
        {
            // The raw view: the highlighted source as the same widget
            // pipeline (one painter for every view kind). Fold ranges come
            // from the CST provider (FSR1/FSR2) when a grammar is known.
            import sparkles.syntax.ts.folds : foldableSpansFromTree;
            import sparkles.ui.wrap : TextWrap;

            // The retained parse (ensureParsed) serves the fold provider and
            // the inspector alike — one parse per document, not one per
            // rebuild.
            ensureParsed();
            // One fold walk per parse: a windowed source rebuilds as the pane
            // scrolls.
            if (rootLayer !is foldableParse || lang != foldableLang || !rawFoldableSet)
            {
                rawFoldable = cache !is null && lang.length && rootLayer !is null
                    ? foldableSpansFromTree(*cache, lang, rootLayer.tree) : null;
                foldableParse = rootLayer;
                foldableLang = lang;
                rawFoldableSet = true;
            }
            foldable = rawFoldable;
            Span[] closed;
            foreach (sp; foldable)
                if (!folds.isOpen(sp.start))
                    closed ~= sp;
            // Plain view (VIW4): ONE unstyled span over the whole source —
            // not an empty stream, which yields no runs at all and renders
            // every line blank. The label-less span resolves to the theme's
            // default foreground.
            const(HighlightEvent)[] evs = plainSyntax
                ? [HighlightEvent.sourceSpan(0, source.length)] : events;

            // A windowed source builds the rows around the anchor only.
            size_t firstRow, endRow = size_t.max;
            if (windowed)
            {
                rawRows = RawRowMap(lineStarts, source.length, closed);
                const screen = viewRows > 0 ? viewRows : 60;
                const at = anchor.valid ? rawRows.rowOfLine(srcLineOf(lineStarts, anchor.src))
                    : top > 0 ? cast(size_t) top : 0;
                const before = screen + (anchor.rowsAbove > 0 ? anchor.rowsAbove : 0);
                firstRow = at > before ? at - before : 0;
                endRow = at + 2 * screen;
                if (endRow > rawRows.length)
                    endRow = rawRows.length;
                window = PreviewWindow(0, 1, firstRow, endRow);
                if (rawWidestOf !is source || rawWidestTab != tabWidth)
                {
                    rawWidest = widestLine(source, tabWidth);
                    rawWidestOf = source;
                    rawWidestTab = tabWidth;
                }
            }

            alias b = arena_;
            const docRoot = viewCodeDocumentInto(b, source, evs,
                thisCurrent(), pageFg,
                CodeViewOptions(wrap: TextWrap.none, foldedRegions: closed,
                    foldHits: hits.fold, tabWidth: tabWidth,
                    listWhitespace: listWhitespace,
                    whitespaceFg: gutterFg, hasWhitespaceFg: true,
                    inlineFoldMarker: inlineFoldMarker,
                    tintedRanges: hasCoverage ? coverageTintedRanges(coverage) : null,
                    firstRow: firstRow, endRow: endRow));
            tree = gutter(b, docRoot, firstRow);
            frames = layoutDoc(tree, Constraints(maxW: widthCols));
            ops = displayListOf(tree, frames);
            if (windowed)
            {
                windowLive = rawWindow = true;
                rawDocRoot = docRoot;
            }
            derive(withTargets: foldable.length != 0);
            padRawWindow();
            rawTreeKey = currentRawTreeKey();
            rawTreeKept = true;
            cells = null;
            fences.length = 0;
            cellList.length = 0;
            return;
        }
        MdViewOptions opt = {
            theme: MdViewTheme.derive(current, pageFg, pageBg),
            // The width bound sizes the per-fence scrollbar's track/thumb
            // (the layout constraint below is the same number).
            maxWidth: widthCols > 0 ? widthCols : 0,
            fenceHits: hits.fence,
            codeTabHits: hits.codeTab,
            activeCodeTabs: activeCodeTabs,
            tableKeyBase: tableKeyBase,
            tableCopyHits: hits.tableCopy,
            copiedFence: copiedFenceSrc,
            copiedTable: copiedTableSrc,
            fenceRenderer: fenceRenderer(),
            foldedSpans: folds.exceptions,
            foldHits: hits.fold,
            inlineFoldMarker: inlineFoldMarker,
            codeLineNumbers: codeLineNumbers,
            proseRole: proseRole,
            codeOverflow: codeOverflow,
            codeMaxLines: resolvedCodeMaxLines(),
            fenceScrolls: snapshotBuilt(),
            fenceHBarHits: hits.fenceHBar,
            fenceVBarHits: hits.fenceVBar,
            hotFenceHBar: fenceHotGlyphs && activeBarH()
                ? activeFenceOwner : size_t.max,
            hotFenceVBar: fenceHotGlyphs && activeBarV()
                ? activeFenceOwner : size_t.max,
            tableOverflow: tableOverflow,
            tableMaxLines: resolvedTableMaxLines(),
            tableExtras: preview.tableExtras,
            tableScrolls: tableScrollList(),
            tableHBarHits: hits.tableHBar,
            tableVBarHits: hits.tableVBar,
            hotTableHBar: fenceHotGlyphs && activeBarH()
                ? activeTableOwner : size_t.max,
            hotTableVBar: fenceHotGlyphs && activeBarV()
                ? activeTableOwner : size_t.max,
            diffBlocks: preview.decorations, // `DVN6`
        };
        fittedRows_ = viewRows;
        foldable = parsed.foldable;
        // The preview shares the file's chrome with every other view: the same
        // line numbers over the same source, and the same icon strip carrying
        // the same fold arrows. `maxWidth` above is the CONTENT width, which is
        // what sizes the per-fence scrollbars — it must match the width the
        // first pass lays out at or the two passes wrap differently.
        opt.maxWidth = contentWidthCols;
        // Rebuilt with the tree: the hyperlink table the spans index describes
        // THIS build. The link ranges the pointer is tested against are the
        // parse's.
        mdLinkTable = MdLinkTable.init;
        opt.linkTable = &mdLinkTable;
        mdLinks = parsed.links;
        if (windowed)
            buildWindow(opt, anchor);
        else
        {
            const mdRoot = viewMarkdownInto(arena_, preview.doc, opt);
            tree = gutter(arena_, mdRoot);
            frames = layoutDoc(tree, Constraints(maxW: widthCols));
            ops = displayListOf(tree, frames);
            derive(withTargets: true);
        }
        cells = keyedRects(tree, frames);
        collectStructure();
    }

    // ── the windowed preview ───────────────────────────────────────────────

    /**
    Lays a markdown preview out as a window around the pane rather than
    whole: the segments from about a screen above the scroll anchor to two
    below it are built, every other one is only placed by its height in
    `segments`, exact once a layout measured it and estimated until then.
    A width change then costs what the pane shows, not what the document
    holds.

    A host that sets this calls `settleLayout` once a frame: it moves the
    window when the pane scrolls out of it, and measures the estimated
    segments a few at a time, so the document's length (the scrollbar)
    becomes exact over the following frames. Without it the window would
    stay where the last build put it. Every other view is built whole.
    */
    bool windowed;
    private SegmentIndex segments;
    private PreviewWindow window;
    // Whether the tree is a window (`window`), not the whole document.
    private bool windowLive;
    // The window is a source view's rows (`rawRows`), not a preview's
    // segments.
    private bool rawWindow;
    private RawRowMap rawRows;
    private uint rawDocRoot;
    // The source's widest line in cells, so the horizontal bar reaches it
    // wherever the window is.
    private int rawWidest;
    private const(char)[] rawWidestOf;
    private int rawWidestTab;
    // The fold provider's spans, per parse.
    private const(void)* foldableParse;
    private string foldableLang;
    private Span[] rawFoldable;
    private bool rawFoldableSet;
    // What the segment heights were measured under, other than the width.
    private SegmentKey segmentKey;
    private int segmentWidth = -1;
    // The options the window was built with: what a segment is measured
    // under between builds.
    private MdViewOptions windowOptions;

    // The options a segment's height depends on, other than the width and
    // the fold set (which re-segments).
    private static struct SegmentKey
    {
        const(MdBlock)[] blocks;
        size_t themeIdx;
        int codeMaxLines, tableMaxLines;
        OverflowPolicy codeOverflow, tableOverflow;
        bool codeLineNumbers, inlineFoldMarker;
        FontRole proseRole;
        size_t[] activeCodeTabs;
    }

    // Brings the segment index up to the document, folds and options the
    // window is about to be built under.
    private void syncSegments(in MdViewOptions opt)
    {
        const blocks = preview.doc.root.children;
        const width = contentWidthCols;
        auto key = SegmentKey(blocks, themeIdx, opt.codeMaxLines, opt.tableMaxLines,
            opt.codeOverflow, opt.tableOverflow, opt.codeLineNumbers, opt.inlineFoldMarker,
            opt.proseRole, activeCodeTabs.dup);
        if (key.blocks !is segmentKey.blocks)
            segments.clear();
        segments.resegment(blocks, folds.exceptions, preview.doc.source, width);
        if (width != segmentWidth)
            segments.reflow(blocks, width);
        else if (key != segmentKey)
            segments.invalidate();
        segmentKey = key;
        segmentWidth = width;
    }

    // A windowed source's widest line (its rows past the window are blank:
    // `derive` sized them).
    private void padRawWindow()
    {
        if (!windowLive || !rawWindow)
            return;
        window.bottom = frames[tree.root].rect.height;
        const reach = frames[rawDocRoot].rect.x + rawWidest;
        if (reach > contentCols)
            contentCols = reach;
    }

    // The rows a window's document has, built or not.
    private long windowDocRows() const @safe pure nothrow @nogc
        => rawWindow ? cast(long) rawRows.length : segments.total();

    // Builds the window around `anchor` (or the row `top` shows).
    private void buildWindow(MdViewOptions opt, ScrollAnchor anchor)
    {
        syncSegments(opt);
        const blocks = preview.doc.root.children;
        size_t at;
        if (anchor.valid)
            at = segments.segmentOfSource(blocks, anchor.src);
        else if (top > 0)
            at = segments.segmentAtRow(top);
        const screen = viewRows > 0 ? viewRows : 60;
        window = segments.around(at, before: screen + (anchor.rowsAbove > 0 ? anchor.rowsAbove : 0),
            after: 2 * screen);
        windowOptions = opt;
        windowOptions.linkTable = null;
        arena_.reset();
        mdLinkTable = MdLinkTable.init;
        const above = cast(int) window.top;
        const run = window.empty ? MdSegment(0, 0)
            : MdSegment(segments.segments[window.first].first, segments.segments[window.end - 1].end);
        const mdRoot = viewMarkdownWindowInto(arena_, preview.doc, opt, run, above);
        tree = gutter(arena_, mdRoot, firstRow: above);
        frames = layoutDoc(tree, Constraints(maxW: widthCols));
        ops = displayListOf(tree, frames);
        // The window's segments are laid out: their heights are exact now.
        // Those before it are untouched, so the window stays where it was
        // placed; those after it move.
        auto built = tree.nodes[mdRoot].children;
        if (above > 0)
            built = built[1 .. $];
        assert(built.length == window.end - window.first, "a child per segment");
        foreach (i, child; built)
            segments.measured(window.first + i, frames[child].rect.height, contentWidthCols);
        segments.commit();
        window.bottom = window.empty ? 0 : segments.topOf(window.end) - 1;
        windowLive = true;
        // The rows past the window, blank, stand for the segments not built.
        derive(withTargets: true);
    }

    /**
    One frame's share of the windowed preview's work (`windowed`): when the
    pane has scrolled out of the window, the window is built again where the
    pane is; otherwise estimated segments are measured, nearest the window
    first, until `budget` is spent. True when the model changed (rows,
    tree, or the document's length).
    */
    bool settleLayout(Duration budget)
    {
        if (!windowLive || !windowed)
            return false;
        const pane = viewRows > 0 ? viewRows : 1;
        if (top < window.top || top + pane > window.bottom && window.bottom < windowDocRows())
        {
            rebuild();
            return true;
        }
        return measureSegments(budget);
    }

    /**
    Whether a rebuild lays out a window (`windowed`) rather than the whole
    document: the markdown preview and the raw source view. A host may then
    relayout on the frame a resize arrives instead of debouncing it, since
    the cost is the pane's, not the document's.
    */
    bool laysOutWindow() const @safe pure nothrow @nogc
        => windowed && !conflictOpen && !(showPreview && (diff.files.length || tw.code.length));

    /// Whether `settleLayout` has work left: a windowed preview with
    /// estimated segments, or a pane scrolled out of its window. A host that
    /// draws only when asked asks for another frame while it does.
    bool layoutPending() const @safe pure nothrow @nogc
    {
        if (!windowLive || !windowed)
            return false;
        foreach (e; segments.exact)
            if (!e)
                return true;
        const pane = viewRows > 0 ? viewRows : 1;
        return top < window.top || top + pane > window.bottom && window.bottom < windowDocRows();
    }

    // Measures estimated segments within `budget`: below the window first,
    // then above it, nearest first. A height below moves only the
    // document's end; one above moves the window, which is built again (the
    // reader's line staying put) once this frame's measuring is done.
    private bool measureSegments(Duration budget)
    {
        import core.time : MonoTime;

        // Small batches: the budget is checked between them, and one fence
        // or table can cost a millisecond.
        enum batch = 2;
        const start = MonoTime.currTime;
        bool changedBelow, changedAbove;
        while (MonoTime.currTime - start < budget)
        {
            size_t first = size_t.max, end;
            foreach (i; window.end .. segments.length)
                if (!segments.exact[i])
                {
                    first = i;
                    end = i + batch < segments.length ? i + batch : segments.length;
                    break;
                }
            if (first == size_t.max)
                foreach_reverse (i; 0 .. window.first)
                    if (!segments.exact[i])
                    {
                        end = i + 1;
                        first = end > batch ? end - batch : 0;
                        break;
                    }
            if (first == size_t.max)
                break;
            const before = segments.height[first .. end].dup;
            measureRun(first, end);
            foreach (i; first .. end)
                if (segments.height[i] != before[i - first])
                {
                    if (i < window.first)
                        changedAbove = true;
                    else
                        changedBelow = true;
                }
        }
        segments.commit();
        if (changedAbove)
        {
            rebuild();
            return true;
        }
        if (changedBelow)
        {
            rows.length = cast(size_t) segments.total();
            return true;
        }
        return false;
    }

    /**
    Builds a windowed preview's window around source offset `src` when it
    does not hold it, so that `visualOfSrc`/`visualOfMatch` answer its row
    exactly: what a jump calls before it scrolls. Nothing to do otherwise.
    */
    void materializeAt(size_t src)
    {
        if (windowHolds(src))
            return;
        rebuildTree(ScrollAnchor(src, 0));
    }

    // Whether source offset `src` falls in the built rows: always, unless a
    // windowed preview's window does not reach it.
    private bool windowHolds(size_t src) const @safe pure nothrow @nogc
    {
        if (!windowLive || window.empty)
            return true;
        if (rawWindow)
        {
            const row = rawRows.rowOfLine(srcLineOf(lineStarts, src));
            return window.top <= row && row < window.bottom;
        }
        const from = window.first == 0 ? 0 : segmentSource(window.first);
        const to = window.end >= segments.length ? size_t.max : segmentSource(window.end);
        return from <= src && src < to;
    }

    // The first block's source offset of segment `seg`.
    private size_t segmentSource(size_t seg) const @safe pure nothrow @nogc
        => preview.doc.root.children[segments.segments[seg].first].span.start;

    // Where `src` would be laid out, by the segments' heights: its segment's
    // first row plus its share of the segment's rows.
    private long estimatedRowOf(size_t src) const @safe pure nothrow @nogc
    {
        if (rawWindow)
            return rawRows.rowOfLine(srcLineOf(lineStarts, src));
        const blocks = preview.doc.root.children;
        const at = segments.segmentOfSource(blocks, src);
        const seg = segments.segments[at];
        const from = blocks[seg.first].span.start;
        const to = blocks[seg.end - 1].span.end;
        long within;
        if (to > from && src > from)
            within = cast(long)((src < to ? src - from : to - from) * cast(ulong) segments.height[at]
                / (to - from));
        return segments.topOf(at) + within;
    }

    // Lays segments `[first, end)` out alone, at the content width the
    // window is laid out at, and records their heights.
    private void measureRun(size_t first, size_t end)
    {
        if (first >= end)
            return;
        auto b = Builder();
        MdLinkTable scratchLinks;
        auto opt = windowOptions;
        opt.linkTable = &scratchLinks;
        const run = MdSegment(segments.segments[first].first, segments.segments[end - 1].end);
        const root = viewMarkdownWindowInto(b, preview.doc, opt, run, 0);
        auto t = b.finish(root);
        const f = layoutDoc(t, Constraints(maxW: contentWidthCols), scratchLayout);
        foreach (i, child; t.nodes[root].children)
            segments.measured(first + i, f[child].rect.height, contentWidthCols);
    }

    private void derive(bool withTargets)
    {
        // The widest painted right edge: TEXT ops carry their natural
        // extent even where the pane clips them (a table row — emitSpanRow
        // advances past the clamp and the scissor crops), so the display
        // list, not the frames, knows what the horizontal bar must reach
        // (IXB2). Ops inside a widget's own clip (a fence body's viewport)
        // clamp to it — content the panel scrolls internally must not
        // engage the document-wide bar.
        contentCols = 0;
        int[] clipStack;
        int clipRight = int.max;
        foreach (ref const op; ops)
        {
            if (op.kind == OpKind.pushClip)
            {
                clipStack ~= clipRight;
                clipRight = op.rect.x + op.rect.width; // effective, pre-intersected
            }
            else if (op.kind == OpKind.popClip)
            {
                clipRight = clipStack.length ? clipStack[$ - 1] : int.max;
                if (clipStack.length)
                    clipStack = clipStack[0 .. $ - 1];
            }
            else if (op.kind == OpKind.textRun || op.kind == OpKind.glyph)
            {
                int right = op.rect.x + op.rect.width;
                if (right > clipRight)
                    right = clipRight;
                if (right > contentCols)
                    contentCols = right;
            }
        }
        if (showPreview && preview.present)
        {
            // Markdown documents in preview mode are not supposed to have
            // document-level horizontal scrollbars: prose, headings, quotes,
            // and lists wrap to pane width, while tables and code blocks scroll
            // internally within their own viewports.
            contentCols = widthCols > 0 ? widthCols : 0;
            hsb = hsb.scrolledTo(0);
        }
        else if (cast(long) contentCols <= widthCols)
            hsb = hsb.scrolledTo(0);
        rows = documentRows(tree, frames, rowStore, minRows: windowLive ? cast(size_t) windowDocRows() : 0,
            paragraphs: paragraphs);
        targets = withTargets ? hoverTargets(tree, frames) : null;
        rebuildMatchRects();
        rebuildInspectRects();

        foldMarkers = foldMarkersOf(rows, foldable, folds);
    }

    // The address of `current` for the view functions — a small @trusted
    // escape because `this` is addressable for the model's whole life.
    private const(ResolvedTheme)* thisCurrent() @trusted
        => &current;

    // The fence renderer, memoized per fence (`FenceMemo`): a width change
    // lays the preview out again, and re-highlighting every fence of a large
    // document was the largest part of building its tree.
    private TextSpan[][] delegate(const(char)[], const(char)[]) @safe
        fenceRenderer()
    {
        auto render = unmemoizedFenceRenderer();
        if (render is null)
            return null;
        const owner = FenceMemo.Owner(themeIdx, pageFg, cache, decodeAnsi.ptr,
            cast(const(void)*) decodeAnsi.funcptr, preview.doc.source);
        if (fenceMemo is null || !fenceMemo.owner.same(owner))
            fenceMemo = new FenceMemo(owner);
        auto memo = fenceMemo;
        return delegate TextSpan[][] (const(char)[] lang, const(char)[] body_) @safe {
            const key = FenceMemo.Key(lang, body_);
            if (auto hit = key in memo.lines)
                return copyLines(*hit);
            auto lines = render(lang, body_);
            memo.lines[key] = copyLines(lines);
            return lines;
        };
    }

    // The highlighted lines of each fence, by its language and body, for as
    // long as nothing they were rendered with changes: the theme and page
    // colour, the highlighter, the ANSI decoder, and the document (whose
    // replacement drops the last one's fences).
    private static final class FenceMemo
    {
        static struct Key
        {
            const(char)[] lang, body_;
        }

        static struct Owner
        {
            size_t themeIdx;
            RgbColor pageFg;
            const(void)* cache;
            const(void)* decodeCtx, decodeFn;
            const(char)[] source;

            bool same(in Owner o) const @safe pure nothrow @nogc
                => themeIdx == o.themeIdx && pageFg == o.pageFg && cache is o.cache
                    && decodeCtx is o.decodeCtx && decodeFn is o.decodeFn
                    && source is o.source;
        }

        Owner owner;
        TextSpan[][][Key] lines;

        this(Owner owner_) @safe pure nothrow @nogc
        {
            owner = owner_;
        }
    }

    private FenceMemo fenceMemo;

    // A copy a consumer may anchor in place (`viewCodeFence` rewrites each
    // span's source offsets) without reaching the memoized lines.
    private static TextSpan[][] copyLines(const(TextSpan[])[] lines) @safe pure nothrow
    {
        auto copy = new TextSpan[][](lines.length);
        foreach (i, line; lines)
            copy[i] = line.dup;
        return copy;
    }

    // The fence renderer itself: ` ```ansi ` fences decode through the host's
    // off-screen VT (resolved fg + bg + attrs) when it supplied a decoder;
    // every other language goes through the shared injection-aware
    // highlighter; without a cache, plain bodies.
    private TextSpan[][] delegate(const(char)[], const(char)[]) @safe
        unmemoizedFenceRenderer()
    {
        if (decodeAnsi is null)
            return cache !is null
                ? hueFenceRenderer(cache, thisCurrent(), pageFg) : null;
        auto highlight = cache !is null
            ? hueFenceRenderer(cache, thisCurrent(), pageFg) : null;
        auto decode = decodeAnsi;
        auto fg = pageFg;
        return delegate TextSpan[][] (const(char)[] lang, const(char)[] body_)
            @trusted {
            if (lang != "ansi")
                return highlight !is null ? highlight(lang, body_) : null;
            TextSpan[][] lines;
            foreach (ref ln; decode(body_))
            {
                TextSpan[] spans;
                foreach (ref sp; ln.spans)
                    spans ~= TextSpan(sp.text,
                        textStyle: attrsToTextStyle(sp.attrs),
                        fg: sp.fgDefault ? fg : sp.fg, hasFg: true,
                        bg: sp.bg, hasBg: !sp.bgDefault);
                lines ~= spans;
            }
            // `SEL6`: each decoded span keeps the source bytes it came from.
            return anchorAnsiLines(lines, body_);
        };
    }

    // What a parse holds that no layout changes: its fences, tables, fold
    // regions and links. A relayout keeps the document, so the blocks are
    // walked (and an omitting fence's body copied) once per parse, not once
    // per width.
    private static struct Structure
    {
        const(MdBlock)[] blocks; // the parse walked, by identity
        const(char)[] source;
        MdFence[] fences;
        MdCell[] cells;
        size_t[] tableSpans;
        Span[] tableSpanRanges;
        Span[] foldable;
        MdLinkRange[] links;
    }
    private Structure structure;

    // `structure`, walked again only for a new parse.
    private ref Structure parsed() return
    {
        if (structure.blocks !is preview.doc.root.children || structure.source !is preview.doc.source)
            structure = walkStructure();
        return structure;
    }

    // Document structure: fence bodies (for the copy affordance) and table
    // cells in document order. The fields slice `structure`; a view that
    // clears them shrinks its slice and leaves the walk intact.
    private void collectStructure()
    {
        parsed();
        fences = structure.fences;
        cellList = structure.cells;
        tableSpans = structure.tableSpans;
        tableSpanRanges = structure.tableSpanRanges;
    }

    private Structure walkStructure() const
    {
        Structure s = { blocks: preview.doc.root.children, source: preview.doc.source,
            foldable: foldableSpans(preview.doc), links: mdLinkRanges(preview.doc) };
        int tableIdx = -1;
        void collect(in MdBlock blk)
        {
            if (blk.kind == MdBlockKind.codeFence)
                s.fences ~= MdFence(blk.codeBody, blk.infoLang == "ansi",
                    fenceBody(blk, preview.doc.source).text);
            if (blk.kind == MdBlockKind.table)
            {
                ++tableIdx;
                s.tableSpans ~= blk.span.start;
                s.tableSpanRanges ~= blk.span;
                foreach (ri, ref const row; blk.children)
                    foreach (ci, ref const cell; row.children)
                        s.cells ~= MdCell(tableIdx, ri, ci, cell.span);
            }
            foreach (ref const c; blk.children)
                collect(c);
        }
        collect(preview.doc.root);
        return s;
    }

    /// A table's grid dimensions from the collected cell list.
    Dims tableDims(int table) const @safe pure nothrow @nogc
    {
        Dims d;
        foreach (ref const mc; cellList)
            if (mc.table == table)
            {
                if (mc.row + 1 > d.rows)
                    d.rows = mc.row + 1;
                if (mc.col + 1 > d.cols)
                    d.cols = mc.col + 1;
            }
        return d;
    }

    // ── search ──────────────────────────────────────────────────────────────

    /// Recomputes the match set (and its on-screen rects) for `query`.
    void search(scope const(char)[] query)
    {
        // Search needs a line index, and a caller that assigned `source`
        // directly (rather than through `setDocument`) has none. Building it
        // here removes a precondition the matcher would otherwise impose on
        // every caller — and one the terminal never had to satisfy while it
        // ran its own per-row scan.
        if (lineStarts.length == 0 && source.length != 0)
            lineStarts = buildLineStarts(source);
        matches = findMatches(source, query, lineStarts, searchPolicy.caseFor(query));
        curMatch = 0;
        rebuildMatchRects();
    }

    /// Clears the query's matches (Esc).
    void clearSearch()
    {
        matches = null;
        matchRects = null;
        curMatch = 0;
    }

    // Before the first build there is no tree to find a match in; that build
    // derives the rects.
    private void rebuildMatchRects()
    {
        matchRects.length = matches.length;
        matchRects[] = null;
        if (!built)
            return;
        auto ranges = new size_t[2][matches.length];
        foreach (i, ref const m; matches)
            ranges[i] = [m.start, m.end];
        selectionSpans(tree, frames, paragraphs, ranges, matchRects);
    }

    // ── The inspector's extent tint (`TSI2` / `INS6`) ───────────────────────

    /// The selected CST node's extent, as visual rects (same identity
    /// channel as the search matches). Empty = no inspector selection.
    CellSpan[] inspectRects;
    private size_t inspStart = size_t.max, inspEnd;

    /// Sets / clears the tinted extent; rects recompute here and on every
    /// rebuild (a resize or fold re-lays the document out from under them).
    void setInspectExtent(size_t start, size_t end)
    {
        inspStart = start;
        inspEnd = end;
        rebuildInspectRects();
    }

    /// ditto
    void clearInspectExtent()
    {
        inspStart = size_t.max;
        inspEnd = 0;
        inspectRects = null;
    }

    /// Gets the inspector start byte offset.
    size_t inspectStart() const pure nothrow @nogc => inspStart;
    /// Gets the inspector end byte offset.
    size_t inspectEnd() const pure nothrow @nogc => inspEnd;
    /// Whether an inspector extent is active.
    bool hasInspectExtent() const pure nothrow @nogc
        => inspStart != size_t.max && inspEnd > inspStart;

    private void rebuildInspectRects()
    {
        inspectRects = built && inspStart != size_t.max && inspEnd > inspStart
            ? spansOf(inspStart, inspEnd) : null;
    }

    /// Whether any part of the tinted extent is inside the viewport — the
    /// sync contract scroll-follows $(B only) when this is false (the
    /// off-screen-only rule that keeps the panel pleasant, not jumpy).
    /// (`@system` by inheritance, like every member here: the fields under
    /// the label are `@system` variables, and an explicit `@safe` reading one
    /// is deprecated.)
    bool inspectExtentVisible(long visRows) const pure nothrow @nogc
    {
        foreach (ref const r; inspectRects)
            if (r.y >= top && r.y < top + visRows)
                return true;
        return inspectRects.length == 0;
    }

    /// Scrolls the extent's first row into view (top-third placement).
    void scrollInspectIntoView(long visRows)
    {
        if (inspectRects.length == 0)
            return;
        long first = long.max;
        foreach (ref const r; inspectRects)
            if (r.cells.y < first)
                first = r.cells.y;
        // A reveal fills the pane where it can — the caller asked to SEE the
        // extent, so the bottom clamp is right here (`NAV6`, unlike a resize).
        const want = first - visRows / 3;
        const limit = maxTopFor(visRows);
        scrollTo(want > limit ? limit : want);
    }

    /// The first visual row at/after source line `srcLine` (goto-line).
    ///
    /// In a windowed preview, a line outside the window answers its place
    /// by the segments' heights, which may be estimates: `materializeAt` the
    /// line first for the exact row a jump needs.
    long visualOfSrc(size_t srcLine) const @safe pure nothrow @nogc
    {
        const target = srcLine < lineStarts.length
            ? lineStarts[srcLine] : source.length;
        if (!windowHolds(target))
            return estimatedRowOf(target);
        foreach (idx, ref const r; rows)
            if (r.srcStart != size_t.max
                && (r.srcStart >= target || r.srcEnd > target))
                return cast(long) idx;
        return rows.length ? cast(long) rows.length - 1 : 0;
    }

    /**
    Go to 0-based source `line`, unfolding whatever hides it (`FLD6`).

    The two halves of a jump — reveal, then scroll — were written out at
    every call site, and a caller that forgot the reveal scrolled to a row
    folded out of existence. Naming the pair makes that unforgettable, and
    gives the picker's grep source somewhere to land a hit (`PKC3`).

    Placement is the top of the viewport, which is what `:N` already does:
    a grep hit and a typed goto arriving at different scroll positions
    would be a difference with no reason behind it.

    `column` is accepted and currently unused for placement — a byte column
    only moves the view once the pane scrolls horizontally, which it does
    per-fence rather than per-document today. It is taken now so the seam
    does not change shape when that lands.
    */
    void gotoSrcLine(size_t line, uint column = 0)
    {
        if (line < lineStarts.length)
        {
            revealOffset(lineStarts[line]); // `FLD6`: a fold must not hide it
            materializeAt(lineStarts[line]);
        }
        scrollTo(visualOfSrc(line));
    }

    /// The visual row a match falls on (the row whose source range covers
    /// its byte offset), else its source line's first row.
    long visualOfMatch(in Match m) const @safe pure nothrow @nogc
    {
        if (!windowHolds(m.start))
            return estimatedRowOf(m.start);
        foreach (idx, ref const r; rows)
            if (r.srcStart != size_t.max && r.srcStart <= m.start
                && m.start < r.srcEnd)
                return cast(long) idx;
        return visualOfSrc(m.line);
    }

    // ── folding ─────────────────────────────────────────────────────────────

    /// A directed fold operation at a byte offset (`FLD5`'s vim family).
    enum FoldOp : ubyte
    {
        toggle, /// `za`: unfold the innermost folded region, else fold
        close,  /// `zc`: fold the innermost still-open foldable region
        open,   /// `zo`: unfold the innermost folded region
    }

    /// Applies `op` to the innermost qualifying region containing byte
    /// `off`. Returns true (and rebuilds) when a region changed.
    bool foldAt(long off, FoldOp op = FoldOp.toggle)
    {
        if (off < 0)
            return false;
        // The innermost region containing `off` in the given disclosure
        // state — folded regions for open/toggle, open ones for close.
        size_t innermost(bool wantOpen)
        {
            size_t best = size_t.max, bestLen = size_t.max;
            foreach (sp; foldable)
                if (folds.isOpen(sp.start) == wantOpen
                    && off >= cast(long) sp.start && off < cast(long) sp.end
                    && sp.end - sp.start < bestLen)
                {
                    best = sp.start;
                    bestLen = sp.end - sp.start;
                }
            return best;
        }

        size_t best = op == FoldOp.close ? innermost(true) : innermost(false);
        if (best == size_t.max && op == FoldOp.toggle)
            best = innermost(true);
        if (best == size_t.max)
            return false;
        folds = folds.toggled(best);
        rebuild();
        return true;
    }

    /// ditto — the unfold-first toggle (`za`).
    bool toggleFoldAt(long off) => foldAt(off, FoldOp.toggle);

    /// `zR` / `zM`: open every fold, or fold every foldable region — O(1)
    /// resets on the disclosure machine's polarity + exception set.
    void setAllFolds(bool folded)
    {
        folds = DisclosureState!size_t(true);
        if (folded)
            foreach (sp; foldable)
                folds = folds.closed(sp.start);
        rebuild();
    }

    /// `z1`–`z9`: fold to nesting level (vim's foldlevel) — regions nested
    /// `level` deep or deeper fold, shallower ones open. `level` 0 folds
    /// everything (`zM`); a level past the deepest nesting opens all (`zR`).
    void foldToLevel(int level)
    {
        folds = DisclosureState!size_t(true);
        // Depth via an enclosing-ends stack: the regions are source-ordered
        // and properly nested, so the stack depth at each region's start is
        // its nesting level.
        size_t[] ends;
        foreach (sp; foldable)
        {
            while (ends.length && ends[$ - 1] <= sp.start)
                ends = ends[0 .. $ - 1];
            if (cast(int) ends.length >= level)
                folds = folds.closed(sp.start);
            ends ~= sp.end;
        }
        rebuild();
    }

    /// `FLD6`: unfolds every folded region containing byte `off` (a search
    /// or goto target inside a fold becomes visible before the jump).
    /// Returns true (and rebuilds) when anything opened.
    bool revealOffset(size_t off)
    {
        bool changed;
        foreach (sp; foldable)
            if (!folds.isOpen(sp.start) && off >= sp.start && off < sp.end)
            {
                folds = folds.opened(sp.start);
                changed = true;
            }
        if (changed)
            rebuild();
        return changed;
    }

    /// Marks fence `bodyStart` as just-copied (its header shows the ✔) and
    /// rebuilds; `clearCopied` reverts when the host's flash ends.
    /**
    Shows the fence whose body starts at `bodyStart` in its code group
    (`MDP22`), and rebuilds.

    The set holds at most one entry per group, so activating a tab drops
    its siblings' selections rather than accumulating them — which is why
    this takes the group from the document rather than trusting the
    caller to have cleared anything.
    */
    void activateCodeTab(size_t bodyStart)
    {
        import sparkles.syntax.md.model : MdBlockKind;

        bool inGroup(in MdBlock[] blocks)
        {
            foreach (ref const g; blocks)
            {
                if (g.kind == MdBlockKind.codeGroup)
                {
                    bool mine;
                    foreach (ref const f; g.children)
                        if (f.codeBody.start == bodyStart)
                            mine = true;
                    if (mine)
                    {
                        // Drop every selection belonging to THIS group.
                        size_t[] kept;
                        foreach (a; activeCodeTabs)
                        {
                            bool sibling;
                            foreach (ref const f; g.children)
                                if (f.codeBody.start == a)
                                    sibling = true;
                            if (!sibling)
                                kept ~= a;
                        }
                        activeCodeTabs = kept ~ bodyStart;
                        return true;
                    }
                }
                if (g.children.length && inGroup(g.children))
                    return true;
            }
            return false;
        }

        if (inGroup(preview.doc.root.children))
            rebuild();
    }

    private bool fenceHotH, fenceHotV;

    /// Whether hover/grab feedback resolves the semantic fence scrollbar's
    /// thumb to the accent color. The GUI also varies the retained op's
    /// expansion percent at paint time, so easing needs no per-frame rebuild.
    bool fenceHotGlyphs = true;

    /// A fence's canonical bar key: both axes of one fence share one machine.
    /// A key of the machine store, not a hit id: fences take the odd keys,
    /// tables the even ones.
    static size_t fenceBarKey(size_t bodyStart) @safe pure nothrow @nogc
        => bodyStart * 2 + 1;

    /// Point the interaction at `key`'s bar machine (per-element state,
    /// created on first sight) and return it for stepping.
    ref ScrollView activateBar(size_t key) return @safe
    {
        barSvActive = key;
        return barSv.require(key);
    }

    /// The active bar's machine, or null when none is active.
    inout(ScrollView)* activeBar() inout return @safe pure nothrow @nogc
        => barSvActive != size_t.max ? barSv.find(barSvActive) : null;

    /// The active machine's fence owner (`codeBody.start`), or `size_t.max`
    /// when the active bar is not a fence's.
    size_t activeFenceOwner() const @safe pure nothrow @nogc
        => barSvActive != size_t.max && (barSvActive & 1)
            ? barSvActive / 2 : size_t.max;

    /// A table's canonical bar key (both axes share the one machine).
    static size_t tableBarKey(size_t spanStart) @safe pure nothrow @nogc
        => spanStart * 2;

    /// The active machine's table owner (`span.start`), or `size_t.max`
    /// when the active bar is not a table's.
    size_t activeTableOwner() const @safe pure nothrow @nogc
        => barSvActive != size_t.max && !(barSvActive & 1)
            ? barSvActive / 2 : size_t.max;

    /// Whether the active bar engages its horizontal / vertical axis.
    private bool activeBarH() const @safe pure nothrow @nogc
    {
        const sv = activeBar();
        return sv !is null && (sv.h.hovered || sv.h.dragging);
    }

    /// ditto
    private bool activeBarV() const @safe pure nothrow @nogc
    {
        const sv = activeBar();
        return sv !is null && (sv.v.hovered || sv.v.dragging);
    }

    /// The active bar's pointer shape (default when idle) — the workspace's
    /// pane-shape input.
    PointerShape barShape() const @safe pure nothrow @nogc
    {
        const sv = activeBar();
        return sv !is null ? sv.shape() : PointerShape.default_;
    }

    /**
    The link under document point `p`, or null.

    Resolved through the identity channel, not a hit target: a whole prose row
    is one `rich` widget and a `TextSpan` carries no `hitId`, so a link is not
    individually addressable in the tree. `sourceOffsetAt` maps the pointer
    cell to the source byte that produced the glyph, and the byte is looked up
    among the document's link ranges — the same source-anchored idiom folds,
    fences, table cells and twoslash hover already use, and the reason this
    works inside a table cell (whose spans keep their source identity) as well
    as in prose.
    */
    const(MdLinkRange)* linkAt(Point p, PointF within = PointF(0, 0)) const @trusted
    {
        if (mdLinks.length == 0)
            return null;
        const off = sourceAt(p.x + within.x, p.y + within.y);
        if (off < 0)
            return null;
        foreach (ref const r; mdLinks)
            if (r.contains(cast(size_t) off))
                return &r;
        return null;
    }

    /// The pointer shape the document content wants at `p` — the link hand
    /// over a link, the default elsewhere. The hosts compose this beneath
    /// every bar and divider shape (`DCK9`: chrome outranks content).
    PointerShape linkShape(Point p, PointF within = PointF(0, 0)) const @safe
        => linkAt(p, within) !is null ? PointerShape.pointer : PointerShape.default_;

    /// Whether any bar grab owns the pointer.
    bool barGrabbing() const @safe pure nothrow @nogc
    {
        const sv = activeBar();
        return sv !is null && sv.grabbing;
    }

    /// Rebuilds when the fence-bar hover/grab state changed since the last
    /// step — the thumbs' accent feedback is part of the widget tree, the
    /// same way the ✔ copy feedback is. True when a rebuild happened.
    bool syncFenceHot()
    {
        if (!fenceHotGlyphs)
            return false;
        const h = activeBarH();
        const v = activeBarV();
        if (h == fenceHotH && v == fenceHotV)
            return false;
        fenceHotH = h;
        fenceHotV = v;
        rebuild();
        return true;
    }

    /// Tab (`VIW`): the cycle runs plain → highlighted → preview — so a
    /// document with a preview goes preview → plain → highlighted →
    /// preview; one without toggles highlighted ↔ plain. The caller
    /// reflows/rebuilds.
    void cycleView() @safe pure nothrow @nogc
    {
        if (showPreview)
        {
            showPreview = false;
            plainSyntax = true;
        }
        else if (plainSyntax)
            plainSyntax = false;
        else
        {
            const canPreview = preview.present || tw.code.length != 0
                || diff.files.length != 0;
            showPreview = canPreview;
            plainSyntax = !canPreview;
        }
    }

    void markCopied(size_t bodyStart)
    {
        copiedFenceSrc = bodyStart;
        copiedTableSrc = size_t.max;
        rebuild();
    }

    /// The table at `spanStart` was just copied: its cutout shows the ✔.
    void markTableCopied(size_t spanStart)
    {
        copiedTableSrc = spanStart;
        copiedFenceSrc = size_t.max;
        rebuild();
    }

    /// ditto
    void clearCopied()
    {
        copiedFenceSrc = size_t.max;
        copiedTableSrc = size_t.max;
        rebuild();
    }

    /// The armed per-fence scrolls, as the view consumes them.
    // The block scrolls a rebuild lays the tree out at, remembered so a
    // painter shifts by what moved since (`paintShift`).
    private FenceScroll[] snapshotBuilt()
    {
        builtFenceAt = fenceScrollAt.dup;
        builtTableAt = tableScrollAt.dup;
        return fenceScrollList();
    }

    private FenceScroll[] fenceScrollList() const
    {
        FenceScroll[] list;
        foreach (v; fenceScrollAt)
            if (v.x != 0 || v.y != 0 || v.fx != 0 || v.fy != 0)
                list ~= v;
        return list;
    }

    /// The fence whose body contains visual row `row`'s source identity
    /// (the sideways-wheel target), else `size_t.max`.
    size_t fenceBodyAtRow(long row) const @safe pure nothrow @nogc
    {
        if (row < 0 || row >= cast(long) rows.length)
            return size_t.max;
        const s = rows[cast(size_t) row].srcStart;
        if (s == size_t.max)
            return size_t.max;
        foreach (ref const f; fences)
            if (s >= f.body.start && s < f.body.end)
                return f.body.start;
        return size_t.max;
    }

    /// Measures the fence whose body starts at `bodyStart` (zeros when
    /// absent). `innerW` comes from the fence's laid-out hit rect — a
    /// nested fence's box is narrower than a top-level one's, and the x
    /// clamp must know the REAL interior or scrolling stops short of the
    /// end. The top-level formula is only the fallback when hit targets
    /// were not derived.
    FenceExtent fenceExtent(size_t bodyStart) const @safe
    {
        import sparkles.base.text.grapheme : visibleWidth;

        FenceExtent e;
        foreach (ref const f; fences)
        {
            if (f.body.start != bodyStart)
                continue;
            // The shared line-count convention (a trailing newline closes
            // the last line): counted any other way, the vertical clamp
            // reaches one blank row past the content.
            e.lines = codeLineCount(f.text);
            size_t at = 0;
            void measure(size_t end)
            {
                const w = cast(int) visibleWidth(f.text[at .. end]);
                if (w > e.widest)
                    e.widest = w;
            }

            foreach (i, char c; f.text)
                if (c == '\n')
                {
                    measure(i);
                    at = i + 1;
                }
            measure(f.text.length);
            int numW;
            for (auto n = e.lines; n; n /= 10)
                ++numW;
            // The semantic h-bar's target is exactly its interior track;
            // adding the two corner cells recovers the fence box width. It
            // exists exactly when the fence h-overflows — the only case the
            // x clamp matters.
            int boxW;
            const barId = hits.fenceHBar[bodyStart];
            foreach (ref const t; targets)
                if (barId != 0 && t.hitId == barId
                    && t.rect.width > boxW)
                    boxW = t.rect.width + 2;
            e.innerW = (boxW ? boxW : widthCols) - 4
                - (codeLineNumbers ? numW + 1 : 0);
            const maxLines = resolvedCodeMaxLines();
            e.shownRows = maxLines > 0 && e.lines > maxLines
                ? maxLines : e.lines;
            return e;
        }
        return e;
    }

    /**
    Sets a keyed shift (`Widget.shiftBracket`) to the fraction its code
    block or table is scrolled now — so moving within a cell repaints
    without rebuilding (`LAY7`). A shift with another key is left as built.
    */
    void paintShift(ref PushShift s) const @safe
    {
        const tag = s.key & shiftKeyMask, id = s.key & ~shiftKeyMask;
        // How far the block is scrolled past the whole cells it was laid
        // out at: a fraction, or — when the host paints block scroll — any
        // distance (`paintsBlockScroll`).
        static float past(double now, int built) => cast(float)(now - built);
        float fx = 0, fy = 0;
        if (tag == fenceShiftKeyBase)
        {
            const cur = fenceScrollAt.get(id, FenceScroll(id, 0, 0));
            const was = builtFenceAt.get(id, FenceScroll(id, 0, 0));
            fx = past(cur.x + cur.fx, was.x);
            fy = past(cur.y + cur.fy, was.y);
        }
        else if (tag == tableShiftKeyBase)
        {
            const cur = tableScrollAt.get(id, TableScroll(id, 0, 0));
            const was = builtTableAt.get(id, TableScroll(id, 0, 0));
            fx = past(cur.x + cur.fx, was.x);
            fy = past(cur.y + cur.fy, was.y);
        }
        else
            return;
        s.dx = s.axes & 1 ? -fx : 0;
        s.dy = s.axes & 2 ? -fy : 0;
    }

    /**
    Sets a code block's or a table's bar to the fraction its scroll is past
    the whole cells it was built at, so the thumb slides with the content
    between rebuilds as every other bar does (`SCV13`). The bar is known by
    the hit rect it was built with; any other bar is left as built.
    */
    void paintBar(ref Scrollbar bar) const @safe
    {
        import sparkles.ui.components.chrome : fracByte;

        foreach (ref const t; targets)
        {
            size_t owner;
            bool horizontal, isFence;
            if (t.rect != bar.rect || !hits.barOf(t.hitId, owner, horizontal, isFence))
                continue;
            const pos = isFence ? fenceScrollPos(owner, horizontal)
                : tableScrollPos(owner, horizontal);
            // Where the block is now, not where it was built: the thumb
            // follows a block scrolled without a rebuild.
            bar.offset = cast(int) pos;
            bar.offsetFrac = fracByte(cast(float)(pos - cast(int) pos));
            return;
        }
    }

    /// A fence's scroll on one axis, fraction included (`LAY7`).
    double fenceScrollPos(size_t bodyStart, bool horizontal) const @safe
    {
        const cur = fenceScrollAt.get(bodyStart, FenceScroll(bodyStart, 0, 0));
        return horizontal ? cur.x + cur.fx : cur.y + cur.fy;
    }

    /// How far a fence scrolls on one axis; 0 when it does not.
    double fenceScrollMax(size_t bodyStart, bool horizontal) const @safe
    {
        if (isWrap(codeOverflow))
            return 0;
        const e = fenceExtent(bodyStart);
        if (e.lines == 0)
            return 0;
        if (horizontal)
            return e.widest > e.innerW && e.innerW > 0 ? e.widest - e.innerW : 0;
        return e.lines > e.shownRows ? e.lines - e.shownRows : 0;
    }

    /// A table's scroll on one axis, fraction included (`LAY7`).
    double tableScrollPos(size_t spanStart, bool horizontal) const @safe
    {
        const cur = tableScrollAt.get(spanStart, TableScroll(spanStart, 0, 0));
        return horizontal ? cur.x + cur.fx : cur.y + cur.fy;
    }

    /// How far a table scrolls on one axis; 0 when it does not.
    double tableScrollMax(size_t spanStart, bool horizontal) const @safe
    {
        if (isWrap(tableOverflow))
            return 0;
        const e = tableExtent(spanStart);
        if (horizontal)
            return e.content > e.viewport ? e.content - e.viewport : 0;
        return e.lines > e.shownLines ? e.lines - e.shownLines : 0;
    }

    /// Sets a fence's absolute scroll (either axis), clamped to its
    /// overflow; true when it moved (and the pipeline rebuilt).
    bool setFenceScroll(size_t bodyStart, double x, double y)
    {
        if (isWrap(codeOverflow))
            return false;
        const e = fenceExtent(bodyStart);
        if (e.lines == 0)
            return false;
        const maxX = e.widest > e.innerW && e.innerW > 0
            ? e.widest - e.innerW : 0;
        const maxY = e.lines - e.shownRows;
        const cx = x < 0 ? 0 : (x > maxX ? maxX : x);
        const cy = y < 0 ? 0 : (y > maxY ? maxY : y);
        // Whole cells for layout, the fraction past them painted (`LAY7`).
        auto next = FenceScroll(bodyStart, cast(int) cx, cast(int) cy,
            cast(float)(cx - cast(int) cx), cast(float)(cy - cast(int) cy));
        const cur = fenceScrollAt.get(bodyStart,
            FenceScroll(bodyStart, 0, 0));
        if (next == cur)
            return false;
        if (next.x == 0 && next.y == 0 && next.fx == 0 && next.fy == 0)
            fenceScrollAt.remove(bodyStart);
        else
            fenceScrollAt[bodyStart] = next;
        // Within a cell only the fraction moved: the painter sets it on the
        // fence's keyed shift (`paintShift`), and the layout stands.
        // Across a cell too, a host that paints block scroll (`paintsBlockScroll`)
        // shifts what is built.
        if ((next.x != cur.x || next.y != cur.y) && !paintsBlockScroll)
            rebuild();
        return true;
    }

    /// Scrolls a fence sideways by `delta` cells — a fraction too, painted
    /// between cells (`LAY7`); true when it moved.
    bool scrollFence(size_t bodyStart, double delta)
    {
        const cur = fenceScrollAt.get(bodyStart, FenceScroll(bodyStart, 0, 0));
        return delta != 0
            && setFenceScroll(bodyStart, cur.x + cur.fx + delta, cur.y + cur.fy);
    }

    /// Scrolls a fence vertically by `delta` lines; true when it moved.
    bool scrollFenceV(size_t bodyStart, double delta)
    {
        const cur = fenceScrollAt.get(bodyStart, FenceScroll(bodyStart, 0, 0));
        return delta != 0
            && setFenceScroll(bodyStart, cur.x + cur.fx, cur.y + cur.fy + delta);
    }

    /// The armed per-table scrolls, as the view consumes them.
    private TableScroll[] tableScrollList() const
    {
        TableScroll[] list;
        foreach (v; tableScrollAt)
            if (v.x != 0 || v.y != 0 || v.fx != 0 || v.fy != 0)
                list ~= v;
        return list;
    }

    /// The table containing visual row `row`'s source identity (the
    /// sideways-wheel target), else `size_t.max`.
    size_t tableAtRow(long row) const @safe pure nothrow @nogc
    {
        if (row < 0 || row >= cast(long) rows.length)
            return size_t.max;
        const s = rows[cast(size_t) row].srcStart;
        if (s == size_t.max)
            return size_t.max;
        foreach (ref const sp; tableSpanRanges)
            if (s >= sp.start && s < sp.end)
                return sp.start;
        return size_t.max;
    }

    /**
    The table, or the fence, whose $(I box) holds visual row `row`: its own
    rows, and the rows of its frame that carry no source — its top and
    bottom borders, the rules between its rows, a fence's title border.
    A scroll anywhere on a block is the block's (`SCV12`); by source
    identity alone a border was nobody's, and a finger on one scrolled the
    document. `size_t.max` for none.
    */
    size_t tableBoxAtRow(long row) const @safe pure nothrow @nogc
    {
        const own = tableAtRow(row);
        if (own != size_t.max || !bareRow(row))
            return own;
        const above = tableAtRow(row - 1);
        return above != size_t.max ? above : tableAtRow(row + 1);
    }

    /// ditto
    size_t fenceBoxAtRow(long row) const @safe pure nothrow @nogc
    {
        const own = fenceBodyAtRow(row);
        if (own != size_t.max || !bareRow(row))
            return own;
        const above = fenceBodyAtRow(row - 1);
        return above != size_t.max ? above : fenceBodyAtRow(row + 1);
    }

    // A visual row that carries no source: a frame's border or rule.
    private bool bareRow(long row) const @safe pure nothrow @nogc
        => row >= 0 && row < cast(long) rows.length
            && rows[cast(size_t) row].srcStart == size_t.max;

    /// Measures the framed table starting at `spanStart` off its retained
    /// scrollbar leaves (`TBL7`/`TBL8`) — a bar exists exactly when its axis
    /// overflows, the only case the clamp matters. Zeros where an axis has
    /// no bar.
    TableExtent tableExtent(size_t spanStart) const @safe pure nothrow @nogc
    {
        TableExtent e;
        const hId = hits.tableHBar[spanStart], vId = hits.tableVBar[spanStart];
        foreach (ref const n; tree.nodes)
        {
            if (n.kind != WidgetKind.scrollbar || n.hitId == 0)
                continue;
            if (n.hitId == hId)
            {
                e.content = cast(int) n.barContent;
                e.viewport = cast(int) n.barViewport;
            }
            else if (n.hitId == vId)
            {
                e.lines = cast(int) n.barContent;
                e.shownLines = cast(int) n.barViewport;
            }
        }
        return e;
    }

    /// Sets a table's absolute scroll (either axis), clamped to its
    /// overflow; true when it moved (and the pipeline rebuilt). A pure-wrap
    /// table never scrolls (its contract — no bars at all).
    bool setTableScroll(size_t spanStart, double x, double y)
    {
        if (isWrap(tableOverflow))
            return false;
        const e = tableExtent(spanStart);
        const maxX = e.content > e.viewport ? e.content - e.viewport : 0;
        const maxY = e.lines > e.shownLines ? e.lines - e.shownLines : 0;
        if (maxX == 0 && maxY == 0)
            return false;
        const cx = x < 0 ? 0 : (x > maxX ? maxX : x);
        const cy = y < 0 ? 0 : (y > maxY ? maxY : y);
        // Whole cells for layout, the fraction past them painted (`LAY7`).
        auto next = TableScroll(spanStart, cast(int) cx, cast(int) cy,
            cast(float)(cx - cast(int) cx), cast(float)(cy - cast(int) cy));
        const cur = tableScrollAt.get(spanStart,
            TableScroll(spanStart, 0, 0));
        if (next == cur)
            return false;
        if (next.x == 0 && next.y == 0 && next.fx == 0 && next.fy == 0)
            tableScrollAt.remove(spanStart);
        else
            tableScrollAt[spanStart] = next;
        // `DSN4`: when the document is a WINDOW onto a longer view, moving
        // the viewport means materializing different rows — a re-layout of
        // what is already built would just re-draw the same window. The host
        // that owns the projection re-adapts (and rebuilds) instead.
        // Within a cell only the fraction moved: the painter sets it on the
        // table's keyed shifts (`paintShift`), and the layout stands.
        if (next.x == cur.x && next.y == cur.y)
            return true;
        if (onWindowScroll !is null)
            onWindowScroll(spanStart, next.x, next.y);
        else if (!paintsBlockScroll)
            rebuild();
        return true;
    }

    /// `DSN4`: set by a host whose document materializes only a window of a
    /// longer view (hue's DSV grid). Null for every ordinary document, whose
    /// tables carry all their own rows and only need the re-layout.
    void delegate(size_t spanStart, int x, int y) @system onWindowScroll;

    /// Scrolls a table sideways by `delta` cells; true when it moved.
    bool scrollTable(size_t spanStart, double delta)
    {
        const cur = tableScrollAt.get(spanStart, TableScroll(spanStart, 0, 0));
        return delta != 0
            && setTableScroll(spanStart, cur.x + cur.fx + delta, cur.y + cur.fy);
    }

    /// Scrolls a table vertically by `delta` lines; true when it moved.
    bool scrollTableV(size_t spanStart, double delta)
    {
        const cur = tableScrollAt.get(spanStart, TableScroll(spanStart, 0, 0));
        return delta != 0
            && setTableScroll(spanStart, cur.x + cur.fx, cur.y + cur.fy + delta);
    }

    /// The table index of the table starting at `spanStart`, else -1.
    int tableIndexOfSpan(size_t spanStart) const @safe pure nothrow @nogc
    {
        foreach (i, s; tableSpans)
            if (s == spanStart)
                return cast(int) i;
        return -1;
    }

    // ── diff session navigation (`DVG1`/`DVG3`) ─────────────────────────────

    /// The laid-out top row of session file `i`, or `-1` when it has none
    /// (not a diff view, or the file is not laid out). Resolved through the
    /// keyed rects, so it survives any change to the view's tree shape.
    long diffFileRow(size_t i) const @safe pure nothrow @nogc
    {
        const want = diffFileKey(i);
        foreach (ref kr; cells)
            if (kr.key == want)
                return kr.rect.y;
        return -1;
    }

    /**
    `DVG1`: moves the selection by `delta` files and scrolls that file's
    header to the top. Returns `true` iff the selection moved.

    Scrolling to the top rather than centring is deliberate: a reviewer
    arriving at a file wants its header and first hunk, and every file then
    lands in the same place on screen.
    */
    bool diffMoveFile(int delta)
    {
        if (!diffSession.move(delta))
            return false;
        rebuild(); // the selection marker moved, so the headers changed
        const row = diffFileRow(diffSession.index);
        if (row >= 0)
            scrollTo(row);
        return true;
    }

    /// `DVG3`: folds or unfolds the selected file, keeping it under the
    /// cursor — a fold that scrolled the file out of view would be a strange
    /// way to hide it.
    bool diffToggleFile()
    {
        if (diffSession.empty)
            return false;
        diffSession.currentMut.collapsed = !diffSession.current.collapsed;
        rebuild();
        const row = diffFileRow(diffSession.index);
        if (row >= 0)
            scrollTo(row);
        return true;
    }

    /// `DVG1`/`TVU6`: selects session file `i` and scrolls to it — what the
    /// explorer's changed-files tree calls when a row is activated.
    bool diffSelectFile(size_t i)
    {
        if (i >= diffSession.entries.length || i == diffSession.index)
            return false;
        return diffMoveFile(cast(int)(cast(long) i - cast(long) diffSession.index));
    }

    /**
    `DVG1`: scrolls to the next (`delta > 0`) or previous hunk relative to the
    current scroll position, returning `true` iff it moved.

    Deliberately stateless: the target is derived from where the view actually
    is, not from a cursor this model would have to keep in sync with folding,
    resizing and rebuilds. A collapsed file contributes no hunk rows, so its
    hunks are skipped for free — a fold really hides them.
    */
    bool diffMoveHunk(int delta)
    {
        if (diffSession.empty || delta == 0)
            return false;
        long best = -1;
        foreach (ref kr; cells)
        {
            if (!isDiffHunkKey(kr.key))
                continue;
            const y = cast(long) kr.rect.y;
            if (delta > 0 ? y <= top : y >= top)
                continue;
            // The nearest one in the direction of travel.
            if (best < 0 || (delta > 0 ? y < best : y > best))
                best = y;
        }
        if (best < 0)
            return false;
        scrollTo(best);
        // Keep the session selection honest: the file the new position is in
        // is the file the reviewer is now on, so `[`/`]` continue from here.
        foreach_reverse (i; 0 .. diffSession.entries.length)
        {
            const row = diffFileRow(i);
            if (row >= 0 && row <= best)
            {
                diffSession.index = i;
                break;
            }
        }
        return true;
    }

    /**
    `DVG2`: expands or re-folds the one unchanged region nearest the top of
    the viewport, returning `false` when none is in view.

    "Nearest the top" rather than a selection the reviewer has to move: a band
    is a place in the document, and the place they are looking at is the one
    they mean. It is the same derive-from-where-the-view-is rule the hunk
    motion uses, for the same reason — no cursor to keep in sync with folding
    and resizing.
    */
    bool diffToggleGapNearCursor()
    {
        if (diffSession.empty)
            return false;
        size_t best = size_t.max;
        long bestRow = long.max;
        foreach (ref kr; cells)
        {
            if (!isDiffGapKey(kr.key))
                continue;
            const y = cast(long) kr.rect.y;
            // The first band at or below the viewport top; failing that, the
            // last one above it, so a reviewer at the end of a file can still
            // open the region they just scrolled past.
            const delta = y >= top ? y - top : (top - y) + long.max / 2;
            if (delta < bestRow)
            {
                bestRow = delta;
                best = kr.key - diffGapKeyBase;
            }
        }
        if (best == size_t.max)
            return false;
        if (expandedGaps.length <= best)
            expandedGaps.length = best + 1;
        expandedGaps[best] = !expandedGaps[best];
        rebuild();
        return true;
    }

    /// `DVG2`: expands or re-folds the unchanged regions between hunks.
    bool diffToggleContext()
    {
        if (diffSession.empty)
            return false;
        expandContext = !expandContext;
        rebuild();
        const row = diffFileRow(diffSession.index);
        if (row >= 0)
            scrollTo(row);
        return true;
    }

    /// `DVL3`: switches between the unified and split layouts, keeping the
    /// current file under the cursor.
    bool diffToggleLayout()
    {
        if (diffSession.empty)
            return false;
        diffLayout = diffLayout == DiffLayout.unified
            ? DiffLayout.split : DiffLayout.unified;
        rebuild();
        const row = diffFileRow(diffSession.index);
        if (row >= 0)
            scrollTo(row);
        return true;
    }

    /// `DVN2`: shows or hides the formatting-only hunks, keeping the current
    /// file under the cursor so the view does not jump when rows appear.
    bool diffToggleFormatting()
    {
        if (diffSession.empty)
            return false;
        showFormattingHunks = !showFormattingHunks;
        rebuild();
        const row = diffFileRow(diffSession.index);
        if (row >= 0)
            scrollTo(row);
        return true;
    }

    /// `DVN3`: switches between word-level and grammar-token-level intra-line
    /// emphasis. Both variants were computed at load, so this is a swap of
    /// each row's span range — no parse, no re-diff. Returns `false` when the
    /// document has no token variant (no grammar, or the pass declined).
    bool diffToggleStructural()
    {
        if (diffSession.empty || !diffEmphasis.available)
            return false;
        diffEmphasis.show(diff, token: !diffEmphasis.showing);
        rebuild();
        const row = diffFileRow(diffSession.index);
        if (row >= 0)
            scrollTo(row);
        return true;
    }

    /**
    `DST2`/`DST3`: the zero-context patch for the hunk under the cursor.

    Hunk granularity, which the spec makes the default selection mode: it is
    the unit a reviewer already navigates with `{`/`}`, so "stage this" needs
    no second cursor to exist first. Empty when this session cannot be staged
    (a PR, a revision range) or when no hunk is in view — the caller reports
    that once rather than applying nothing and claiming success.

    `DST6` holds by construction: the selection is built over MODEL rows, so
    a hunk folded as noise stages exactly the same bytes as an expanded one.
    */
    string diffCursorPatch()
    {
        import sparkles.diff : selectHunk;
        import sparkles.doc_view.diff_session : selectionPatch;

        if (!diffSession.stageable || diff.files.length == 0)
            return null;
        const hi = diffCursorHunk();
        if (hi >= diff.hunks.length)
            return null;

        auto selected = new bool[](diff.rows.length);
        selectHunk(diff, diff.hunks[hi].id, selected);
        return selectionPatch(diff, selected);
    }

    /// The document-global index of the hunk the cursor is in: the last one
    /// whose keyed row is at or above the viewport's top, which is exactly
    /// where `{`/`}` left it.
    size_t diffCursorHunk()
    {
        size_t best = size_t.max;
        long bestY = long.min;
        foreach (ref kr; cells)
        {
            if (!isDiffHunkKey(kr.key))
                continue;
            const y = cast(long) kr.rect.y;
            if (y > top || y <= bestY)
                continue;
            bestY = y;
            best = diffHunkIndexOf(kr.key);
        }
        // Nothing above the fold yet: the first hunk is the one in view.
        return best == size_t.max ? 0 : best;
    }

    /// `DVG3`: folds or unfolds every file at once.
    bool diffSetAllFiles(bool collapsed)
    {
        if (diffSession.empty)
            return false;
        foreach (ref e; diffSession.entries)
            e.collapsed = collapsed;
        rebuild();
        const row = diffFileRow(diffSession.index);
        if (row >= 0)
            scrollTo(row);
        return true;
    }

    // ── `DST5`: inline editing of the new side ──────────────────────────

    /// The file whose new side is being edited, while `diffEditOpen`.
    DiffEdit diffEdit;
    /// ditto
    bool diffEditOpen;
    /// The editor has the keyboard.
    bool diffEditing;
    /// A save happened since the session was last loaded: the host reloads
    /// it once the editor closes.
    bool diffEditSaved;

    /// The file the cursor's hunk is in, or `size_t.max` with no diff.
    size_t diffCursorFile()
    {
        if (diff.files.length == 0)
            return size_t.max;
        const hi = diffCursorHunk();
        foreach (fi, ref f; diff.files[])
            if (hi >= f.hunksStart && hi < f.hunksStart + f.hunksCount)
                return fi;
        return diffSession.index < diff.files.length ? diffSession.index : 0;
    }

    /**
    Opens the cursor's file for editing (`DST5`), the caret at the start of
    its hunk on the new side, or gives the keyboard back to an edit already
    open. Returns why the file cannot be edited, or `null`.
    */
    string diffEditStart(EditorTarget target = EditorTarget.terminal)
    {
        import std.path : buildPath;

        if (diffEditOpen)
        {
            diffEditing = true;
            rebuild();
            keepCaretInView();
            return null;
        }
        if (!diffSession.editable)
            return "only a working-tree file can be edited";
        const fi = diffCursorFile();
        if (fi >= diff.files.length)
            return "nothing to edit";
        const file = diff.files[fi];
        const newPath = diff.pathText(file.newPath).idup;
        if (file.binary)
            return "a binary file cannot be edited";
        if (newPath == "/dev/null")
            return "the file was deleted";
        if (fi >= diffSides.length || diffSides[fi].newText is null && diffSides[fi].oldText is null)
            return "this file's text is not available";
        // The caret goes to the hunk's first change on the new side: the row
        // after the context a hunk opens with.
        const hi = diffCursorHunk();
        size_t caret = 1;
        if (hi < diff.hunks.length)
        {
            import sparkles.diff.model : RowKind;

            uint line = diff.hunks[hi].newStart;
            foreach (ref row; diff.hunkRows(diff.hunks[hi]))
            {
                if (row.kind != RowKind.context)
                    break;
                line = row.newLine + 1;
            }
            caret = line;
        }
        const root = diffSession.editRoot;
        diffEdit = DiffEdit.open(fi, root.length ? buildPath(root, newPath) : newPath,
            diff.pathText(file.oldPath).idup, newPath, diffSides[fi].oldText,
            diffSides[fi].newText, target, caret);
        diffEditOpen = diffEditing = true;
        rebuild();
        keepCaretInView();
        return null;
    }

    /**
    One key while the editor has the keyboard; `false` for a key it declines,
    which the host may bind. Escape takes the keyboard back: clean, the edit
    closes; with unsaved edits it stays open, drawn, until saved or dropped.
    */
    bool diffEditKey(in KeyEvent k)
    {
        if (!diffEditing)
            return false;
        const r = diffEdit.key(k);
        if (r.cancelled)
        {
            diffEditing = false;
            diffEditOpen = diffEdit.dirty;
            rebuild();
            return true;
        }
        if (!r.handled)
            return false;
        rebuild();
        keepCaretInView();
        return true;
    }

    /// A paste, or a clipboard read's answer, while the editor has the
    /// keyboard (`EDI4`, `EDY5`).
    bool diffEditPaste(scope const(char)[] text, uint request = 0)
    {
        if (!diffEditing)
            return false;
        cast(void) diffEdit.paste(text, request);
        rebuild();
        keepCaretInView();
        return true;
    }

    /// Does the editor's clipboard work through `clipboard` (`EDY5`).
    void diffEditServe(Clipboard)(in Clipboard clipboard)
    {
        if (!diffEditOpen)
            return;
        if (diffEdit.serve(clipboard).changed)
        {
            rebuild();
            keepCaretInView();
        }
    }

    /// Catches the diff and its highlighting up once typing pauses (`EDR3`);
    /// `true` when the view rebuilt.
    bool diffEditTick(MonoTime now = MonoTime.currTime)
    {
        if (!diffEditOpen || !diffEdit.tick(now))
            return false;
        rebuild();
        return true;
    }

    /// Writes the edited file. Returns why it could not, or `null`.
    string diffEditSave()
    {
        if (!diffEditOpen)
            return "nothing is being edited";
        if (const failure = diffEdit.save((string path, string text) => writeFileAtomically(path, text)))
            return failure;
        diffEditSaved = true;
        rebuild();
        return null;
    }

    /// Drops the edit, saved or not.
    void diffEditClose()
    {
        diffEditOpen = diffEditing = false;
        rebuild();
    }

    /// Scrolls just enough to keep the edited side's primary caret in view.
    private void keepCaretInView()
    {
        import sparkles.doc_view.diff_view : diffCaretKey;

        foreach (ref kr; cells)
            if (kr.key == diffCaretKey)
            {
                const y = cast(long) kr.rect.y;
                if (y < top)
                    scrollTo(y);
                else if (viewRows > 0 && y >= top + viewRows)
                    scrollTo(y - viewRows + 1);
                return;
            }
    }

    // ── `DCM1`/`DCM2`: the row cursor and the comment composer ───────────

    /// The row a comment anchors to, as a document-global row index, once
    /// the reviewer has moved it; `size_t.max` follows the hunk in view.
    size_t diffRowCursor = size_t.max;
    /// A comment is being written, under row `composerRow`.
    bool composing;
    /// ditto
    EditorField composer;
    /// ditto
    size_t composerRow;
    /// `DCM3`: the composer holds a suggestion, the row's line edited in
    /// place, rather than a comment.
    bool composingSuggestion;
    /// The composer's keys, said under it; the host knows them.
    string composerHint;

    /// The row the cursor is on: its own, or the first change of the hunk
    /// in view.
    size_t diffCursorRow()
    {
        import sparkles.diff.model : RowKind;

        if (diffRowCursor < diff.rows.length)
            return diffRowCursor;
        const hi = diffCursorHunk();
        if (hi >= diff.hunks.length)
            return size_t.max;
        const h = diff.hunks[hi];
        foreach (i, ref row; diff.hunkRows(h))
            if (row.kind != RowKind.context)
                return h.rowsStart + i;
        return h.rowsStart;
    }

    /// The rows in the order they are shown: every hunk of every file the
    /// reviewer has not collapsed.
    private size_t[] shownRows()
    {
        size_t[] rows;
        foreach (fi, ref f; diff.files[])
        {
            if (fi < diffSession.entries.length && diffSession.entries[fi].collapsed)
                continue;
            foreach (hi; f.hunksStart .. f.hunksStart + f.hunksCount)
                foreach (i; 0 .. diff.hunks[hi].rowsCount)
                    rows ~= diff.hunks[hi].rowsStart + i;
        }
        return rows;
    }

    /// Moves the row cursor `delta` rows through the shown ones, keeping it
    /// in view; `false` at either end.
    bool diffMoveRow(int delta)
    {
        const rows = shownRows();
        if (rows.length == 0)
            return false;
        const at = diffCursorRow();
        size_t index;
        foreach (i, r; rows)
            if (r == at)
                index = i;
        const target = cast(long) index + delta;
        if (target < 0 || target >= cast(long) rows.length)
            return false;
        diffRowCursor = rows[cast(size_t) target];
        rebuild();
        keepKeyInView(diffRowCursorKey);
        return true;
    }

    /// The file a document-global row belongs to.
    size_t fileOfRow(size_t row)
    {
        foreach (fi, ref f; diff.files[])
            foreach (hi; f.hunksStart .. f.hunksStart + f.hunksCount)
            {
                const h = diff.hunks[hi];
                if (row >= h.rowsStart && row < h.rowsStart + h.rowsCount)
                    return fi;
            }
        return size_t.max;
    }

    /**
    Opens a comment under the cursor's row (`DCM2`). Returns why it cannot
    be written there, or `null`.
    */
    string commentStart(EditorTarget target = EditorTarget.terminal, bool suggest = false)
    {
        if (diffEditOpen)
            return "save or close the edit first";
        const row = diffCursorRow();
        if (row >= diff.rows.length || fileOfRow(row) >= diff.files.length)
            return "no line to comment on here";
        string prefill;
        if (suggest)
        {
            // `DCM3`: a suggestion edits the row's own line, on the side the
            // change would land on.
            if (diff.rows[row].kind == RowKind.removed)
                return "suggest on the new side: a removed line cannot change";
            prefill = diff.rowText(diff.rows[row]).idup;
        }
        composingSuggestion = suggest;
        diffRowCursor = row;
        composer = EditorField.make(prefill, EditorOptions.init, target);
        composerRow = row;
        composing = true;
        rebuild();
        keepKeyInView(diffRowCursorKey);
        return null;
    }

    /**
    One key for the composer; `false` for a key it declines, such as the one
    the host posts with. Escape drops the comment.
    */
    bool commentKey(in KeyEvent k)
    {
        if (!composing)
            return false;
        const r = composer.key(k);
        if (r.cancelled)
        {
            composing = false;
            rebuild();
            return true;
        }
        if (!r.handled)
            return false;
        rebuild();
        return true;
    }

    /// A paste into the composer (`EDI4`).
    bool commentPaste(scope const(char)[] text, uint request = 0)
    {
        if (!composing)
            return false;
        cast(void) composer.paste(text, request);
        rebuild();
        return true;
    }

    /**
    Takes the comment written so far, anchored by content to its row
    (`DCM1`), and closes the composer. `false`, leaving it open, when
    nothing has been written.
    */
    bool commentTake(out LocalComment taken, string author = null, long created = 0)
    {
        import sparkles.diff.model : RowKind;
        import sparkles.doc_view.diff_comments : captureAnchor;

        if (!composing || composer.empty && !composingSuggestion)
            return false;
        const fi = fileOfRow(composerRow);
        const row = diff.rows[composerRow];
        const file = diff.files[fi];
        const newPath = diff.pathText(file.newPath).idup;
        taken.path = newPath == "/dev/null" ? diff.pathText(file.oldPath).idup : newPath;
        taken.oldSide = row.kind == RowKind.removed;
        taken.body_ = composer.text;
        if (composingSuggestion)
        {
            import sparkles.doc_view.diff_comments : Suggestion;

            taken.hasSuggestion = true;
            taken.suggestion = Suggestion(1, composer.text);
            taken.body_ = null;
        }
        taken.author = author;
        taken.created = created;
        const sideText = fi >= diffSides.length ? null
            : taken.oldSide ? diffSides[fi].oldText : diffSides[fi].newText;
        const line = taken.oldSide ? row.oldLine : row.newLine;
        if (sideText.length)
        {
            if (!captureAnchor(taken, sideText, line))
                return false;
        }
        else
            captureFromRows(taken, composerRow, line);
        composing = false;
        rebuild();
        return true;
    }

    /**
    `DCM1` without side text, as for a forge's patch: the anchor's content
    from the hunk's own rows on the comment's side, the lines around it as
    far as the hunk shows them.
    */
    private void captureFromRows(ref LocalComment c, size_t at, uint line)
    {
        import sparkles.doc_view.diff_comments : anchorRadius;

        c.line = line;
        c.context = null;
        foreach (ref h; diff.hunks[])
        {
            if (at < h.rowsStart || at >= h.rowsStart + h.rowsCount)
                continue;
            string[] side;
            size_t anchor;
            foreach (i, ref r; diff.hunkRows(h))
            {
                const ours = c.oldSide ? r.kind != RowKind.added : r.kind != RowKind.removed;
                if (!ours)
                    continue;
                if (h.rowsStart + i == at)
                    anchor = side.length;
                side ~= diff.rowText(r).idup;
            }
            const from = anchor >= anchorRadius ? anchor - anchorRadius : 0;
            const to = anchor + anchorRadius + 1 < side.length ? anchor + anchorRadius + 1 : side.length;
            c.context = side[from .. to];
            c.anchorAt = cast(uint)(anchor - from);
            return;
        }
    }

    // ── `CFV2`–`CFV4`: the conflict view ────────────────────────────────

    // Plain data, readable from `@safe` code: outside the `@system:` label
    // the methods around them sit under, which makes a field `@system` too.
@safe:
    /// The conflicted file being resolved, while `conflictOpen`.
    ConflictSession conflict;
    /// ditto
    bool conflictOpen;
    /// The conflict view's keys, said under its header; the host knows them.
    string conflictHint;
@system:

    /**
    Opens the conflict view on this document's text (`CFV1`): `null`, or why
    not, when it holds no conflict markers.
    */
    string conflictStart(EditorTarget target = EditorTarget.terminal)
    {
        import sparkles.diff.conflict : ConflictError, parseConflicts;

        const parsed = parseConflicts(source);
        if (parsed.error != ConflictError.none)
            return "the conflict markers here are unterminated";
        if (parsed.conflicts == 0)
            return "no conflict markers here";
        conflict = ConflictSession.open(docPath.length ? docPath : title, source.idup, target);
        conflictOpen = true;
        rebuild();
        return null;
    }

    /// `CFV3`: the next or previous conflict.
    bool conflictMove(int delta)
    {
        if (!conflictOpen || !conflict.move(delta))
            return false;
        rebuild();
        return true;
    }

    /// `CFV4`: resolves the conflict in view.
    bool conflictPick(Pick p)
    {
        if (!conflictOpen || !conflict.pick(p))
            return false;
        rebuild();
        return true;
    }

    /// `CFV4`: takes back the last pick or edit.
    bool conflictUndo()
    {
        if (!conflictOpen || !conflict.undo())
            return false;
        rebuild();
        return true;
    }

    /// `EDU3`: edits the file freely, the markers read-only.
    void conflictEdit()
    {
        if (!conflictOpen)
            return;
        conflict.edit();
        rebuild();
    }

    /// One key while the conflict's editor has the keyboard.
    bool conflictKey(in KeyEvent k)
    {
        if (!conflictOpen || !conflict.editing)
            return false;
        const r = conflict.key(k);
        rebuild();
        return r.handled;
    }

    /// Writes the resolved file; why not, or `null`.
    string conflictSave()
    {
        if (!conflictOpen)
            return "no conflict view is open";
        return conflict.save((string path, string text) => writeFileAtomically(path, text));
    }

    /// Leaves the conflict view.
    void conflictClose()
    {
        conflictOpen = false;
        rebuild();
    }

    /// Scrolls just enough to keep the row keyed `key` in view.
    private void keepKeyInView(size_t key)
    {
        foreach (ref kr; cells)
            if (kr.key == key)
            {
                const y = cast(long) kr.rect.y;
                if (y < top)
                    scrollTo(y);
                else if (viewRows > 0 && y >= top + viewRows)
                    scrollTo(y - viewRows + 1);
                return;
            }
    }
}


@("viewer_model.cycleView.threeModesWithPreviewTwoWithout")
@safe unittest
{
    // A document without a preview: highlighted ↔ plain, never preview.
    ViewerModel vm;
    assert(!vm.showPreview && !vm.plainSyntax);
    vm.cycleView();
    assert(!vm.showPreview && vm.plainSyntax);
    vm.cycleView();
    assert(!vm.showPreview && !vm.plainSyntax);

    // A markdown document: preview → plain → highlighted → preview
    // (the plain → syntax → preview cycle, entered at the preview).
    vm.preview.present = true;
    vm.showPreview = true;
    vm.cycleView();
    assert(!vm.showPreview && vm.plainSyntax);
    vm.cycleView();
    assert(!vm.showPreview && !vm.plainSyntax);
    vm.cycleView();
    assert(vm.showPreview && !vm.plainSyntax);
}

@("viewer_model.plainViewRendersTheSource")
@system unittest
{
    import sparkles.ui.widget : WidgetKind;

    // VIW4: the plain view is the raw view with highlighting OFF — the
    // text must still paint. (An EMPTY event stream yields no styled runs
    // at all, which rendered every line blank; plain is one unstyled span
    // over the whole source.)
    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 60;
    vm.applyTheme(0);

    enum src = "int answer = 42;\nreturn answer;\n";
    vm.setDocument("t.d", "", src,
        [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
        TwoslashReturn.init, "d");
    vm.cycleView(); // highlighted → plain (no preview to cycle through)
    assert(vm.plainSyntax);
    vm.rebuild();

    bool sawText;
    foreach (ref node; vm.tree.nodes)
        if (node.kind == WidgetKind.rich)
            foreach (sp; node.spans)
                if (sp.text == "int answer = 42;")
                    sawText = true;
    assert(sawText, "the plain view must render the source text");
}

@("viewer_model.diffDocumentRendersTheDiffPane")
@system unittest
{
    import std.conv : text;

    import sparkles.diff : diffText;
    import sparkles.ui.style : Slot;
    import sparkles.ui.widget : WidgetKind;

    // A diff document renders the unified diff widget view in the
    // interactive pipeline (DVL4: the TUI/GUI panes paint this model), and
    // Tab (showPreview = false) falls back to the raw patch text.
    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 60;
    vm.applyTheme(0);

    enum oldText = "alpha\nbeta\ngamma\n";
    enum newText = "alpha\nBETA\ngamma\n";
    auto dd = diffText(oldText, newText, "t.txt", "t.txt");
    const patch = "diff --git a/t.txt b/t.txt\n"; // stand-in raw source

    vm.setDocument("t.txt", "", patch,
        [HighlightEvent.sourceSpan(0, patch.length)], PreviewModel.init,
        TwoslashReturn.init, "diff", dd);

    assert(vm.showPreview, "a diff document opens in the diff view");
    bool sawHunkBand = false;
    foreach (ref node; vm.tree.nodes)
        if (node.kind == WidgetKind.rich)
            foreach (sp; node.spans)
                if (sp.slot == Slot.diffHunk)
                    sawHunkBand = true;
    assert(sawHunkBand, "the diff view painted its hunk header band");
    assert(vm.rows.length, "the pane derived visual rows to scroll");

    // Tab: the raw view of the backing patch text, same pipeline.
    vm.showPreview = false;
    vm.rebuild();
    bool sawHunkBandRaw = false;
    foreach (ref node; vm.tree.nodes)
        if (node.kind == WidgetKind.rich)
            foreach (sp; node.spans)
                if (sp.slot == Slot.diffHunk)
                    sawHunkBandRaw = true;
    assert(!sawHunkBandRaw, "raw view shows the patch text, not the diff view");
    assert(vm.rows.length);
}

@("viewer_model.aDiffWiderThanThePaneScrollsSideways")
@system unittest
{
    import std.array : replicate;
    import sparkles.diff : diffText;

    // The diff view is a document the model scrolls sideways, so a changed
    // line longer than the pane must reach the display list whole: the bar
    // is sized from how far it runs past (`LAY16`). Cut to the pane, the
    // line would lose its tail and the view its horizontal bar.
    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 40;
    vm.applyTheme(0);

    const wide = "x".replicate(120);
    auto dd = diffText("a\n" ~ wide ~ "\n", "a\n" ~ wide ~ "y\n", "t.txt",
        "t.txt");
    const patch = "diff --git a/t.txt b/t.txt\n";
    vm.setDocument("t.txt", "", patch,
        [HighlightEvent.sourceSpan(0, patch.length)], PreviewModel.init,
        TwoslashReturn.init, "diff", dd);

    assert(vm.showPreview, "precondition: the diff view");
    assert(vm.hOverflows, "the long line overflows the pane");
    assert(vm.contentCols > 120, "and reaches the model whole");
}

@("viewer_model.diffSessionNavigatesAndFolds")
@system unittest
{
    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.diff : parsePatch;

    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 60;
    vm.applyTheme(0);

    // Two files, so "next file" has somewhere to go.
    enum patch =
        "--- a/one.d\n+++ b/one.d\n@@ -1,2 +1,2 @@\n a\n-b\n+B\n" ~
        "--- a/two.d\n+++ b/two.d\n@@ -1,2 +1,2 @@\n c\n-d\n+D\n";
    const dd = parsePatch(patch).value;
    auto session = buildDiffSession(dd);
    assert(session.length == 2);

    vm.setDocument("patch", "", patch,
        [HighlightEvent.sourceSpan(0, patch.length)], PreviewModel.init,
        TwoslashReturn.init, "diff", dd, null, session);

    // `DVG1`: the second file's header is below the first, and moving to it
    // scrolls there — the row comes from the keyed rect, not a guess.
    const firstRow = vm.diffFileRow(0);
    const secondRow = vm.diffFileRow(1);
    assert(firstRow >= 0 && secondRow > firstRow, "files lay out in order");

    assert(vm.diffMoveFile(1));
    assert(vm.diffSession.index == 1);
    assert(vm.top == vm.diffFileRow(1), "the selected file scrolled to the top");
    assert(!vm.diffMoveFile(1), "no wraparound past the last file");

    // `DVG3`: folding the selected file removes its rows; the file above it
    // is untouched, so the fold is per file and not a global mode.
    const rowsExpanded = vm.rows.length;
    assert(vm.diffToggleFile());
    assert(vm.diffSession.entries[1].collapsed);
    assert(vm.rows.length < rowsExpanded, "a folded file drops its hunk rows");
    assert(vm.diffFileRow(0) == firstRow, "the file above did not move");

    // Fold-all then expand-all returns to the original height.
    assert(vm.diffSetAllFiles(true));
    const rowsAllFolded = vm.rows.length;
    assert(vm.diffSetAllFiles(false));
    assert(vm.rows.length == rowsExpanded && rowsAllFolded < rowsExpanded);
}

@("viewer_model.diffHunkMotionCrossesFilesAndSkipsFolds")
@system unittest
{
    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.diff : parsePatch;

    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 60;
    vm.applyTheme(0);

    // Two files, two hunks in the first — so hunk motion has to step within a
    // file and then across the file boundary.
    enum patch =
        "--- a/one.d\n+++ b/one.d\n" ~
        "@@ -1,2 +1,2 @@\n a\n-b\n+B\n" ~
        "@@ -10,2 +10,2 @@\n c\n-d\n+D\n" ~
        "--- a/two.d\n+++ b/two.d\n@@ -1,2 +1,2 @@\n e\n-f\n+F\n";
    const dd = parsePatch(patch).value;
    auto session = buildDiffSession(dd);
    assert(session.length == 2 && session.entries[0].hunks == 2);

    vm.setDocument("patch", "", patch,
        [HighlightEvent.sourceSpan(0, patch.length)], PreviewModel.init,
        TwoslashReturn.init, "diff", dd, null, session);

    // Three forward steps reach all three hunks, then stop at the last.
    long[] visited;
    while (vm.diffMoveHunk(1))
        visited ~= vm.top;
    assert(visited.length == 3, "one stop per hunk in the session");
    assert(visited[0] < visited[1] && visited[1] < visited[2]);

    // Crossing into the second file's hunk moved the file selection with it,
    // so `[`/`]` continue from where the reader actually is.
    assert(vm.diffSession.index == 1);

    // Backwards retraces the same stops and stops at the first.
    assert(vm.diffMoveHunk(-1) && vm.top == visited[1]);
    assert(vm.diffMoveHunk(-1) && vm.top == visited[0]);
    assert(!vm.diffMoveHunk(-1), "nothing above the first hunk");
    assert(vm.diffSession.index == 0, "the selection followed back");

    // A folded file contributes no hunk rows, so its hunks are skipped: with
    // the first file folded, only the second file's hunk remains.
    vm.top = 0;
    vm.diffSession.entries[0].collapsed = true;
    vm.rebuild();
    long[] afterFold;
    while (vm.diffMoveHunk(1))
        afterFold ~= vm.top;
    assert(afterFold.length == 1, "a folded file really hides its hunks");
}

@("viewer_model.rawAndPreviewShareOnePipeline")
@system unittest
{
    import std.process : environment;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    // A tiny markdown document; no grammar cache (plain fences).
    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 40;
    vm.applyTheme(0);

    const src = "# Title\n\nbody text\n";
    PreviewModel pm;
    import sparkles.syntax : extractMarkdown, GrammarRegistry;

    auto reg = GrammarRegistry.fromEnvironment();
    pm.doc = extractMarkdown(reg, src);
    pm.present = true;
    vm.setDocument("t.md", "", src,
        [HighlightEvent.sourceSpan(0, src.length)], pm, TwoslashReturn.init);

    // The preview view: decorated rows, foldable sections.
    assert(vm.showPreview && vm.rows.length);
    assert(vm.foldable.length); // the heading section folds

    // Tab to raw: the same pipeline, code rows with identity.
    vm.showPreview = false;
    vm.rebuild();
    assert(vm.rows.length == 3);
    assert(vm.rows[0].srcStart == 0);
    assert(vm.foldable.length == 0);

    // Search runs on the source and lands on the raw rows.
    vm.search("body");
    assert(vm.matches.length == 1);
    assert(vm.visualOfMatch(vm.matches[0]) == 2);
    assert(vm.matchRects.length == 1 && vm.matchRects[0].length == 1);
}

@("viewer_model.anAnsiFenceIsSelectableBySourceByte")
@system unittest
{
    import sparkles.syntax : extractMarkdown, GrammarRegistry;
    import std.algorithm.iteration : splitter;
    import sparkles.ui.widget : WidgetKind;
    import sparkles.doc_view.ansi_model : AnsiSpan;
    import sparkles.doc_view.preview_model : stripSgr;

    // `SEL6`: a decoded ` ```ansi ` fence carries its source bytes, so a
    // selection inside it maps to the escapes-included source, on both the
    // GUI's decoded path and the terminal's stripped one.
    const src = "```ansi\n\x1b[31mred\x1b[0m plain\n```\n";
    const bodyStart = "```ansi\n".length;
    auto reg = GrammarRegistry.fromEnvironment();
    const labels = LabelSet.standard();
    auto cache = TsConfigCache.create(&reg, labels);

    foreach (gui; [true, false])
    {
        ViewerModel vm;
        vm.names = ["dark"];
        vm.themes = [builtinDark];
        vm.labels = labels;
        vm.widthCols = 40;
        vm.cache = &cache;
        vm.applyTheme(0);
        if (gui) // a stand-in for the off-screen VT: one span per line
            vm.decodeAnsi = (const(char)[] b) {
                AnsiLine[] ls;
                foreach (l; stripSgr(b).idup.splitter('\n'))
                    if (l.length)
                        ls ~= AnsiLine([AnsiSpan(l, fgDefault: true,
                            bgDefault: true)]);
                return ls;
            };

        PreviewModel pm;
        pm.doc = extractMarkdown(reg, src);
        pm.present = true;
        vm.setDocument("t.md", "", src,
            [HighlightEvent.sourceSpan(0, src.length)], pm, TwoslashReturn.init);
        assert(vm.showPreview);

        bool sawRed, sawPlain;
        foreach (ref node; vm.tree.nodes)
            if (node.kind == WidgetKind.rich)
                foreach (sp; node.spans)
                {
                    // Inside the body only: the header carries the opening
                    // fence line as the block's identity, not as text.
                    if (sp.srcStart == size_t.max || sp.srcStart < bodyStart)
                        continue;
                    const bytes = src[sp.srcStart .. sp.srcEnd];
                    assert(bytes == sp.text, "a span's text is its source");
                    sawRed |= sp.text == "red";
                    sawPlain |= sp.text == " plain";
                }
        assert(sawRed && sawPlain, gui ? "the decoded fence has identity"
            : "the stripped fence has identity");
    }
}

/**
`MDP25`/`MDP26`: the pointer over a link in the rendered preview asks for the
hand, and one cell off it goes back to the default. Every link form counts —
inline, autolink and reference-style — and a link inside a TABLE CELL counts
too, which is the case `trimCellEdges` could have broken by rewriting the edge
spans' source identity.

The frame's OSC 8 table is built alongside, so the same run proves the
terminal gets the destinations it needs to make the text clickable.
*/
@("viewer_model.linkHover.everyFormAndInsideATable")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.process : environment;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 60;
    vm.applyTheme(0);

    const src = "an [inline](http://inline) link\n"
        ~ "\n"
        ~ "a [reference][ref] link\n"
        ~ "\n"
        ~ "| a | b |\n"
        ~ "| - | - |\n"
        ~ "| [cell](http://cell) | x |\n"
        ~ "\n"
        ~ "[ref]: http://reference\n";

    PreviewModel pm;
    import sparkles.syntax : extractMarkdown, GrammarRegistry;

    auto reg = GrammarRegistry.fromEnvironment();
    pm.doc = extractMarkdown(reg, src);
    pm.present = true;
    vm.setDocument("t.md", "", src,
        [HighlightEvent.sourceSpan(0, src.length)], pm, TwoslashReturn.init);
    assert(vm.showPreview);

    // Every destination reached the hyperlink table, the reference form
    // included — proof the resolution survives all the way to the terminal.
    assert(vm.mdLinkTable.uris.canFind("http://inline"), "inline");
    assert(vm.mdLinkTable.uris.canFind("http://reference"), "reference");
    assert(vm.mdLinkTable.uris.canFind("http://cell"), "in a table cell");

    // Walk the laid-out frame: every cell whose byte lies in a link range must
    // report the hand, and there must be at least one per destination.
    bool[string] sawHand;
    bool sawDefault;
    foreach (y; 0 .. cast(int) vm.rows.length)
        foreach (x; 0 .. vm.widthCols)
        {
            const p = Point(x, y);
            if (auto lr = vm.linkAt(p))
            {
                assert(vm.linkShape(p) == PointerShape.pointer,
                    "over a link the pointer is the hand");
                sawHand[lr.dest.idup] = true;
            }
            else if (vm.linkShape(p) == PointerShape.default_)
                sawDefault = true;
        }

    assert("http://inline" in sawHand, "an inline link is hoverable");
    assert("http://reference" in sawHand, "a REFERENCE link is hoverable");
    assert("http://cell" in sawHand, "a link inside a table cell is hoverable");
    assert(sawDefault, "off a link the shape returns to the default");
}

@("viewer_model.relayout.aKeptRawTreeLaysOutAsAFreshBuild")
@system unittest
{
    import std.array : replicate;
    import std.conv : text;
    import std.process : environment;
    import sparkles.syntax : GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    auto reg = GrammarRegistry.fromEnvironment();
    const labels = LabelSet.standard();
    auto cache = TsConfigCache.create(&reg, labels);

    // Twelve lines (two-digit numbers), foldable regions, lines wider than
    // most of the widths below.
    string src = "void f()\n{\n";
    foreach (i; 0 .. 8)
        src ~= text("    int a", i, " = ", "1 + ".replicate(i * 3), "1;\n");
    src ~= "}\nint tail;\n";

    ViewerModel model(int width)
    {
        ViewerModel vm;
        vm.names = ["dark"];
        vm.themes = [builtinDark];
        vm.labels = labels;
        vm.cache = &cache;
        vm.widthCols = width;
        vm.applyTheme(0);
        vm.setDocument("f.d", "", src,
            [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
            TwoslashReturn.init, "d");
        return vm;
    }

    void same(ref ViewerModel kept, ref ViewerModel fresh, int w)
    {
        assert(kept.rows == fresh.rows, text("rows at ", w));
        assert(kept.ops == fresh.ops, text("ops at ", w));
        assert(kept.frames == fresh.frames, text("frames at ", w));
        assert(kept.targets == fresh.targets, text("targets at ", w));
        assert(kept.foldMarkers == fresh.foldMarkers, text("fold markers at ", w));
        assert(kept.channels == fresh.channels, text("gutter at ", w));
        assert(kept.contentCols == fresh.contentCols, text("content width at ", w));
    }

    auto vm = model(100);
    assert(vm.foldable.length && vm.channels.length == 2, "an icon strip and the numbers");
    // The reader is on line 6; every relayout keeps that line at the top.
    vm.top = 5;
    const topSrc = vm.rows[5].srcStart;
    // 9 cells leave a gutter budget of 3: the two-cell numbers no longer fit
    // beside the icon strip, so the tree changes, and is rebuilt.
    foreach (w; [60, 31, 9, 100, 45])
    {
        const builds = vm.treeBuilds;
        vm.relayout(w);
        auto fresh = model(w);
        same(vm, fresh, w);
        assert(vm.rows[cast(size_t) vm.top].srcStart == topSrc, text("the top line at ", w));
        const gutterChanged = w == 9 || w == 100;
        assert((vm.treeBuilds != builds) == gutterChanged,
            text(gutterChanged ? "rebuilt" : "kept", " at ", w));
    }

    // A change the width did not make is seen by the next relayout: the
    // fold set is part of the key.
    vm.folds = vm.folds.toggled(vm.foldable[0].start);
    vm.relayout(70);
    auto folded = model(70);
    folded.folds = folded.folds.toggled(folded.foldable[0].start);
    folded.rebuild();
    same(vm, folded, 70);
    assert(vm.rows.length < 12, "folded");
}

@("viewer_model.cstFoldsInTheRawView")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.process : environment;
    import sparkles.syntax : GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    auto reg = GrammarRegistry.fromEnvironment();
    const labels = LabelSet.standard();
    auto cache = TsConfigCache.create(&reg, labels);

    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = labels;
    vm.cache = &cache;
    vm.widthCols = 60;
    vm.applyTheme(0);
    HitRegistry registry;
    registry.beginFrame();
    vm.claimHits(registry);

    const src = "void f()\n{\n    int a;\n    int b;\n}\nint tail;\n";
    vm.setDocument("f.d", "", src,
        [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
        TwoslashReturn.init, "d");

    // The raw code view has CST fold ranges (FSR1) and full rows, and the
    // gutter markers land on the regions' first rows, open (FLD5).
    assert(!vm.showPreview && vm.foldable.length, "CST regions found");
    const openRows = vm.rows.length;
    assert(openRows == 6);
    assert(vm.foldMarkers.length, "gutter markers derived");
    assert(vm.foldMarkers[0].row == 0 && vm.foldMarkers[0].open);

    // zc at the function body folds it to a placeholder row.
    assert(vm.foldAt(2, ViewerModel.FoldOp.close));
    assert(vm.rows.length < openRows);
    bool sawPlaceholder;
    foreach (ref const r; vm.rows)
        if (r.text.canFind("lines"))
            sawPlaceholder = true;
    assert(sawPlaceholder, "fold placeholder rendered");

    // The ▸ is the icon channel's cell, so it is a one-cell hit target of its
    // own carrying `hits.fold[key]`. That target is what replaced the host's
    // pixel-column fold hit test: the gutter arrow and the placeholder's own
    // inline marker now resolve through one path instead of two.
    bool sawGutterArrow;
    foreach (ref const t; vm.targets)
        if (vm.hits.fold.contains(t.hitId) && t.rect.width == 1)
            sawGutterArrow = true;
    assert(sawGutterArrow, "the gutter arrow is clickable");

    // The folded region's marker flips to ▸ on the placeholder row.
    bool sawFolded;
    foreach (ref const fm; vm.foldMarkers)
        if (!fm.open)
            sawFolded = true;
    assert(sawFolded, "a folded marker");

    // zR restores everything.
    vm.setAllFolds(false);
    assert(vm.rows.length == openRows);

    // z1 (foldlevel 1): the top-level function stays open, its nested
    // regions (the body block and deeper) fold; z9 opens everything.
    vm.foldToLevel(1);
    assert(vm.rows.length < openRows && vm.rows.length > 2,
        "nested regions folded, the top level open");
    vm.foldToLevel(9);
    assert(vm.rows.length == openRows);
    // z0-equivalent: level 0 folds every region (zM).
    vm.foldToLevel(0);
    bool topFolded;
    foreach (ref const fm; vm.foldMarkers)
        if (fm.row == 0 && !fm.open)
            topFolded = true;
    assert(topFolded, "level 0 folds the top-level region");
}

@("viewer_model.diffGap.expandsOnlyTheOneInView")
@system unittest
{
    import std.conv : text;

    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.diff : diffText;

    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 60;
    vm.applyTheme(0);

    // A file with two far-apart changes, so there are two unchanged regions:
    // one between the hunks and one after the last.
    string oldText, newText;
    foreach (i; 1 .. 61)
    {
        const line = text("line ", i, "\n");
        oldText ~= line;
        newText ~= (i == 2 || i == 30) ? text("CHANGED ", i, "\n") : line;
    }
    auto dd = diffText(oldText, newText, "f.txt", "f.txt");
    auto session = buildDiffSession(dd);
    vm.setDocument("f.txt", "", oldText,
        [HighlightEvent.sourceSpan(0, oldText.length)], PreviewModel.init,
        TwoslashReturn.init, "diff", dd, [DiffSides("txt", oldText, newText)],
        session);

    const folded = vm.rows.length;

    // The band nearest the top opens; the other stays folded — that is the
    // difference between this and the expand-everything toggle.
    assert(vm.diffToggleGapNearCursor());
    const oneOpen = vm.rows.length;
    assert(oneOpen > folded, "the region in view opened");

    size_t expandedCount;
    foreach (e; vm.expandedGaps)
        if (e)
            ++expandedCount;
    assert(expandedCount == 1, "exactly one region, not all of them");

    // Toggling again re-folds it.
    assert(vm.diffToggleGapNearCursor());
    assert(vm.rows.length == folded);

    // And the per-gap state is independent of the global toggle: expanding
    // one, then expanding everything, then folding everything, leaves the one
    // the reviewer opened still open.
    assert(vm.diffToggleGapNearCursor());
    vm.expandContext = true;
    vm.rebuild();
    const allOpen = vm.rows.length;
    assert(allOpen > oneOpen, "everything is more than one");
    vm.expandContext = false;
    vm.rebuild();
    assert(vm.rows.length == oneOpen, "the hand-opened region survived");
}

@("viewer_model.codeGroupTabActivation")
@system unittest
{
    import std.process : environment;
    import sparkles.syntax : extractMarkdown, GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 40;
    vm.applyTheme(0);

    const src = "::: code-group\n\n```d [a.d]\nAAA\n```\n\n```c [b.c]\nBBB\n```\n\n:::\n";
    PreviewModel pm;
    auto reg = GrammarRegistry.fromEnvironment();
    pm.doc = extractMarkdown(reg, src);
    pm.present = true;
    vm.setDocument("t.md", "", src,
        [HighlightEvent.sourceSpan(0, src.length)], pm, TwoslashReturn.init);

    // The group's fences, in document order.
    const grp = pm.doc.root.children[0];
    assert(grp.kind == MdBlockKind.codeGroup && grp.children.length == 2);
    const firstBody = grp.children[0].codeBody.start;
    const secondBody = grp.children[1].codeBody.start;

    static bool shows(in ViewerModel m, string text)
    {
        foreach (ref const op; m.ops)
            if (op.text.length && op.text == text)
                return true;
        return false;
    }

    // No selection: the first fence shows.
    assert(shows(vm, "AAA") && !shows(vm, "BBB"));

    // Activating the second tab swaps the body…
    vm.activateCodeTab(secondBody);
    assert(shows(vm, "BBB") && !shows(vm, "AAA"));

    // …and activating back does not accumulate: one selection per group,
    // so the set never grows into a contradiction.
    vm.activateCodeTab(firstBody);
    assert(shows(vm, "AAA") && !shows(vm, "BBB"));
    assert(vm.activeCodeTabs.length == 1);

    // An offset belonging to no group is ignored rather than rebuilding.
    vm.activateCodeTab(size_t.max - 1);
    assert(vm.activeCodeTabs.length == 1 && shows(vm, "AAA"));
}

@("viewer_model.scrollHorizontal.movesAndClamps")
@system unittest
{
    import sparkles.syntax : MdDoc, MdInline, MdInlineKind;

    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["dark"];
    vm.widthCols = 40;
    vm.applyTheme(0);

    // A raw document whose 120-cell line exceeds the 40-cell pane: the raw view
    // widens the document and horizontal scroll reaches the content.
    string src;
    foreach (_; 0 .. 60)
        src ~= "a";
    foreach (_; 0 .. 60)
        src ~= "b";
    vm.setDocument("wide.txt", "", src, [HighlightEvent.sourceSpan(0, src.length)],
        PreviewModel.init, TwoslashReturn.init, "text");
    assert(vm.hOverflows, "precondition: the content overflows the pane in raw view");

    assert(vm.scrollHorizontal(8));
    assert(vm.hsb.offset == 8);

    // Clamped at both ends rather than running off: the limit is the content
    // minus the pane, and going further is a no-op the caller can see.
    assert(vm.scrollHorizontal(-99));
    assert(vm.hsb.offset == 0);
    assert(!vm.scrollHorizontal(-1), "already at the left edge");

    assert(vm.scrollHorizontal(10_000));
    assert(vm.hsb.offset == vm.contentCols - vm.widthCols);
    assert(!vm.scrollHorizontal(1), "already at the right edge");

    assert(vm.scrollHomeHorizontal() && vm.hsb.offset == 0);
    assert(!vm.scrollHomeHorizontal(), "nothing to do twice");

    // And out to the far edge in one keystroke, which is usually where the
    // point of a wide table is.
    assert(vm.scrollEndHorizontal());
    assert(vm.hsb.offset == vm.contentCols - vm.widthCols);
    assert(!vm.scrollEndHorizontal(), "nothing to do twice");

    // In contrast, markdown documents in preview mode never have document-level
    // horizontal scrollbars (tables and code blocks scroll internally):
    auto md = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, span: Span(0, 120), inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 120))]),
    ]), src);
    vm.setDocument("wide.md", "", src, null,
        PreviewModel(present: true, doc: md), TwoslashReturn.init, "markdown");
    assert(!vm.hOverflows, "markdown preview suppresses document-wide horizontal scroll");
    assert(vm.contentCols == vm.widthCols);
    assert(!vm.scrollHorizontal(8));

    // Content that fits scrolls nowhere, so the key stays unhandled instead
    // of redrawing for nothing.
    vm.setDocument("narrow.txt", "", "short", null, PreviewModel.init,
        TwoslashReturn.init, "text");
    assert(!vm.hOverflows && !vm.scrollHorizontal(8));
    assert(!vm.scrollEndHorizontal(), "nowhere to go in content that fits");
    assert(!vm.scrollHomeHorizontal(), "and the same at the other edge");
}

@("viewer_model.setTableScroll.clampsRemovesAndRefusesInWrap")
@system unittest
{
    import sparkles.syntax : MdDoc, MdInline, MdInlineKind;
    import sparkles.source_view.markdown : WrapOverflow;

    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["dark"];
    vm.widthCols = 30;
    vm.applyTheme(0);
    HitRegistry registry;
    registry.beginFrame();
    vm.claimHits(registry);

    // A two-column table ~55 cells wide in a 30-cell pane: the default
    // scroll mode frames it, so its retained h bar carries the extents.
    string src;
    foreach (_; 0 .. 25)
        src ~= "a";
    foreach (_; 0 .. 25)
        src ~= "b";
    static MdBlock tcell(size_t s, size_t e)
        => MdBlock(kind: MdBlockKind.tableCell, span: Span(s, e),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(s, e))]);
    auto trow = MdBlock(kind: MdBlockKind.tableRow, span: Span(0, 50),
        children: [tcell(0, 25), tcell(25, 50)]);
    auto md = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.table, span: Span(0, 50),
            children: [trow, trow]),
    ]), src);
    vm.setDocument("wide.md", "", src, null,
        PreviewModel(present: true, doc: md), TwoslashReturn.init, "markdown");

    const e = vm.tableExtent(0);
    assert(e.content > e.viewport && e.viewport > 0,
        "precondition: the framed table's h bar carries its extents");
    assert(!vm.hOverflows, "the framed table never engages the document bar");

    // Wheel targeting resolves a visible row inside the table to its span.
    bool sawTable;
    foreach (row; 0 .. cast(long) vm.rows.length)
        sawTable = sawTable || vm.tableAtRow(row) == 0;
    assert(sawTable);

    // Moves, clamps at the far edge, and 0/0 drops the entry.
    assert(vm.setTableScroll(0, 5, 0));
    assert(vm.tableScrollAt[0].x == 5);
    assert(vm.setTableScroll(0, 10_000, 0));
    assert(vm.tableScrollAt[0].x == e.content - e.viewport);
    assert(vm.setTableScroll(0, 0, 0));
    assert((0 in vm.tableScrollAt) is null);
    assert(vm.scrollTable(0, 7) && vm.tableScrollAt[0].x == 7);

    // Pure wrap mode has no bars and refuses to scroll.
    vm.tableScrollAt.clear();
    vm.tableOverflow = OverflowPolicy(WrapOverflow());
    vm.rebuild();
    assert(!vm.setTableScroll(0, 5, 0));
}

version (unittest)
{
    // A code block wider than its 30-cell pane: a copy band and a sideways
    // bar, both anchored at the fence body's start.
    private void wideFence(ref ViewerModel vm, out size_t bodyStart) @system
    {
        string src = "```\n";
        bodyStart = src.length;
        foreach (_; 0 .. 80)
            src ~= "x";
        src ~= "\n```\n";
        vm.themes = [builtinDark];
        vm.names = ["dark"];
        vm.widthCols = 30;
        vm.applyTheme(0);
        vm.setDocument("code.md", "", src, null, PreviewModel(present: true,
            doc: MdDoc(MdBlock(kind: MdBlockKind.document, children: [
                MdBlock(kind: MdBlockKind.codeFence, span: Span(0, src.length),
                    codeBody: Span(bodyStart, src.length - 4))]), src)),
            TwoslashReturn.init, "markdown");
    }

    // The ids of the targets `block` holds, with the offset each decodes to.
    private size_t[2][] targetsIn(in ViewerModel vm, in HitBlock block) @safe
    {
        size_t[2][] found;
        size_t at;
        foreach (ref const t; vm.targets)
            if (block.indexOf(t.hitId, at))
                found ~= [t.hitId, at];
        return found;
    }
}

/// `INP27`: the viewer's blocks come from the host's registry, never overlap,
/// and a target's id decodes back to the source offset it was stamped with.
@("viewer_model.claimHits.blocksAreDisjointAndDecode")
@system unittest
{
    HitRegistry registry;
    registry.beginFrame();
    registry.block(HitKey("toolbar"), 4);      // the host's own controls
    ViewerModel vm;
    assert(!vm.hits.fence && !vm.hits.fold, "nothing is issued before a claim");
    size_t bodyStart;
    wideFence(vm, bodyStart);
    assert(vm.claimHits(registry, instance: 3), "the first claim rebuilds the tree");

    // All eight blocks are issued, pairwise disjoint, and none meets the
    // host's toolbar.
    const HitBlock[8] all = [vm.hits.fold, vm.hits.fence, vm.hits.codeTab,
        vm.hits.tableCopy, vm.hits.fenceHBar, vm.hits.fenceVBar,
        vm.hits.tableHBar, vm.hits.tableVBar];
    const toolbar = registry.find(HitKey("toolbar"));
    foreach (i, a; all)
    {
        assert(a && !a.contains(toolbar[0]) && !toolbar.contains(a[0]));
        foreach (j, b; all)
            if (i != j)
                assert(!b.contains(a[0]) && !b.contains(a[bodyStart]) && !a.contains(b[0]));
    }

    // The fence's copy band and its bar: two blocks, one offset.
    const copy = targetsIn(vm, vm.hits.fence);
    const bars = targetsIn(vm, vm.hits.fenceHBar);
    assert(copy.length && bars.length, "the band and the bar are hit targets");
    assert(copy[0][1] == bodyStart && bars[0][1] == bodyStart);
    assert(copy[0][0] != bars[0][0]);

    // The registry names the owner of each, under the viewer's instance.
    HitKey owner;
    size_t index;
    assert(registry.ownerOf(copy[0][0], owner, index));
    assert(owner == HitKey("doc-view.fence", 3) && index == bodyStart);
    assert(registry.ownerOf(bars[0][0], owner, index));
    assert(owner == HitKey("doc-view.fenceHBar", 3) && index == bodyStart);
    size_t barOwner;
    bool horizontal, isFence;
    assert(vm.hits.barOf(bars[0][0], barOwner, horizontal, isFence));
    assert(barOwner == bodyStart && horizontal && isFence);
}

/// `INP28`: a press armed on one frame names the same fence on the release
/// frame, though a control the host shows conditionally was asked for first.
@("viewer_model.claimHits.pressSurvivesAConditionalControl")
@system unittest
{
    HitRegistry registry;
    ViewerModel vm;
    size_t bodyStart;
    wideFence(vm, bodyStart);
    registry.beginFrame();
    vm.claimHits(registry);
    const armed = targetsIn(vm, vm.hits.fence)[0][0];   // the press

    registry.beginFrame();                              // the release frame
    registry.block(HitKey("restore-banner"));           // appears first
    const builds = vm.treeBuilds;
    assert(!vm.claimHits(registry), "the same blocks: nothing rebuilds");
    assert(vm.treeBuilds == builds);
    size_t at;
    assert(registry.find(HitKey("doc-view.fence")).indexOf(armed, at) && at == bodyStart,
        "the release decodes the armed id to the same fence");

    // Hidden for a frame, the viewer's slots go back to the registry; shown
    // again, it rebuilds with its new blocks, so no stale id survives.
    registry.beginFrame();
    registry.beginFrame();
    assert(vm.claimHits(registry), "new blocks rebuild the tree");
    assert(!vm.hits.fence.contains(armed));
    assert(targetsIn(vm, vm.hits.fence)[0][1] == bodyStart);
}

@("viewer_model.remateralizeWindow.keepsTheDragThatAskedForIt")
@system unittest
{
    import sparkles.syntax : MdDoc, MdInline, MdInlineKind;

    // `DSN4`: the scrollbar drag is what asks a windowed grid for new rows,
    // so re-materializing must not clear the machine tracking the pointer.
    // Through `setDocument` it did: the first delta wiped `barSv`, and the
    // bar lost capture after one step.
    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["dark"];
    vm.widthCols = 30;
    vm.applyTheme(0);
    HitRegistry registry;
    registry.beginFrame();
    vm.claimHits(registry);

    string src;
    foreach (_; 0 .. 25)
        src ~= "a";
    foreach (_; 0 .. 25)
        src ~= "b";
    static MdBlock tcell(size_t s, size_t e)
        => MdBlock(kind: MdBlockKind.tableCell, span: Span(s, e),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(s, e))]);
    auto trow = MdBlock(kind: MdBlockKind.tableRow, span: Span(0, 50),
        children: [tcell(0, 25), tcell(25, 50)]);
    auto md = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.table, span: Span(0, 50),
            children: [trow, trow]),
    ]), src);
    auto preview = PreviewModel(present: true, doc: md);
    vm.setDocument("grid.csv", "", src, null, preview,
        TwoslashReturn.init, "markdown");

    // A drag in progress: the bar's machine is live and names its owner.
    cast(void) vm.activateBar(7);
    assert(vm.barSvActive == 7, "precondition: a bar drag is being tracked");
    // And a viewport the grid is scrolled to.
    assert(vm.setTableScroll(0, 3, 0));

    // Re-materializing the window keeps both: the view did not change, only
    // the slice of it that is built.
    vm.remateralizeWindow(src, null, preview);
    assert(vm.barSvActive == 7, "the drag survives a re-materialization");
    assert(vm.tableScrollAt[0].x == 3, "and so does the viewport");

    // A real document swap still resets them — that IS a new view.
    vm.setDocument("other.csv", "", src, null, preview,
        TwoslashReturn.init, "markdown");
    assert(vm.barSvActive == size_t.max);
}

@("viewer_model.diffCursorPatch.stagesTheHunkInViewOrNothing")
@system unittest
{
    import sparkles.diff : diffText, parsePatch;
    import sparkles.doc_view.diff_session : buildDiffSession;
    import std.algorithm.searching : canFind;

    enum before = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n";
    enum after = "a\nB\nc\nd\ne\nf\ng\nh\ni\nj\nk\nL\n";
    auto dd = diffText(before, after, "f.txt", "f.txt");
    assert(dd.hunks.length == 2, "precondition: two hunks");

    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["dark"];
    vm.widthCols = 80;
    vm.applyTheme(0);
    auto session = buildDiffSession(dd);
    session.stageable = true;
    vm.setDocument("diff", "", "", null, PreviewModel.init,
        TwoslashReturn.init, "diff", dd, null, session);

    // At the top, the hunk in view is the first one — and the patch carries
    // that change and not the other.
    const first = vm.diffCursorPatch();
    assert(first.length != 0);
    assert(!parsePatch(first).hasError, "must be a patch git could take");
    assert(first.canFind("+B") && !first.canFind("+L"));

    // Move to the second hunk: the cursor decides, so the patch follows it.
    // `}` from the top lands ON the first hunk, so reaching the second takes
    // two moves — the navigation the reviewer already has, unchanged.
    assert(vm.diffMoveHunk(1));
    assert(vm.diffCursorHunk() == 0);
    assert(vm.diffMoveHunk(1));
    assert(vm.diffCursorHunk() == 1);
    const second = vm.diffCursorPatch();
    assert(second.canFind("+L") && !second.canFind("+B"));

    // A session with no index behind it yields nothing at all, rather than a
    // patch that would be applied somewhere meaningless.
    auto readOnly = buildDiffSession(dd); // `stageable` defaults false
    vm.setDocument("diff", "", "", null, PreviewModel.init,
        TwoslashReturn.init, "diff", dd, null, readOnly);
    assert(vm.diffCursorPatch().length == 0);
}

// ── the scroll anchor (`NAV5`/`NAV6`, issue #299) ────────────────────────────

version (unittest)
{
    /// Raw code stays horizontally scrollable; preview paragraphs exercise
    /// anchoring across actual wrapping without depending on code-view defaults.
    private ViewerModel anchorFixture(string src, int width, bool preview = false) @system
    {

        ViewerModel vm;
        vm.names = ["dark"];
        vm.themes = [builtinDark];
        vm.labels = LabelSet.standard();
        vm.widthCols = width;
        vm.applyTheme(0);
        if (preview)
        {
            import sparkles.syntax : extractMarkdown, GrammarRegistry;
            import std.string : replace;
            import std.process : environment;
            import sparkles.test_runner.skip : skipTest;

            if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
                skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

            // Separate real Markdown paragraphs rather than joining source lines
            // into one paragraph, so each numbered line keeps its own identity.
            src = src.replace("\n", "\n\n");
            auto registry = GrammarRegistry.fromEnvironment();
            vm.setDocument("t.md", "", src,
                [HighlightEvent.sourceSpan(0, src.length)],
                PreviewModel(present: true, doc: extractMarkdown(registry, src)),
                TwoslashReturn.init, "markdown");
        }
        else
            vm.setDocument("t.d", "", src,
                [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
                TwoslashReturn.init, "d");
        return vm;
    }

    /// Twelve numbered lines, every third one long enough to wrap well
    /// before 40 columns.
    private string anchorSource()
    {
        import std.array : appender;
        import std.conv : text;

        auto a = appender!string;
        foreach (i; 0 .. 12)
        {
            a ~= text("line", i);
            if (i % 3 == 0)
                foreach (w; 0 .. 12)
                    a ~= text(" word", w);
            a ~= "\n";
        }
        return a[];
    }
}

version (unittest)
{
    // A markdown document long enough to window: sections of prose that
    // wraps, fences, lists and a table, numbered so every row is distinct.
    private string windowSource(size_t sections)
    {
        import std.array : appender;
        import std.conv : text;

        auto a = appender!string;
        foreach (i; 0 .. sections)
        {
            a ~= text("## Section ", i, "\n\n");
            foreach (p; 0 .. 1 + i % 3)
            {
                a ~= text("Paragraph ", i, ".", p, " —");
                foreach (w; 0 .. 6 + (i * 7 + p) % 23)
                    a ~= text(" word", w);
                a ~= "\n\n";
            }
            if (i % 4 == 1)
                a ~= text("```d\nvoid f", i, "() {}\nint x", i, ";\n```\n\n");
            if (i % 5 == 2)
                a ~= text("- item ", i, " one\n- item ", i, " two with more words than fit\n\n");
            if (i % 7 == 3)
                a ~= text("| a | b |\n|---|---|\n| ", i, " | cell |\n\n");
        }
        return a[];
    }

    private ViewerModel windowFixture(string src, int width, bool windowed) @system
    {
        import sparkles.syntax : extractMarkdown, GrammarRegistry;
        import std.process : environment;
        import sparkles.test_runner.skip : skipTest;

        if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
            skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");
        ViewerModel vm;
        vm.names = ["dark"];
        vm.themes = [builtinDark];
        vm.labels = LabelSet.standard();
        vm.windowed = windowed;
        vm.viewRows = 20;
        vm.applyTheme(0);
        auto registry = GrammarRegistry.fromEnvironment();
        vm.setDocument("t.md", "", src, [HighlightEvent.sourceSpan(0, src.length)],
            PreviewModel(present: true, doc: extractMarkdown(registry, src)),
            TwoslashReturn.init, "markdown");
        vm.relayout(width);
        return vm;
    }

    // Runs the windowed model's frames until nothing is left to settle.
    private void settleAll(ref ViewerModel vm) @system
    {
        foreach (_; 0 .. 1000)
            if (!vm.settleLayout(Duration.max))
                return;
        assert(false, "the window never settled");
    }

    // The pane's rows of `w` are `whole`'s rows from `wholeTop` on.
    private void checkPane(ref ViewerModel w, ref ViewerModel whole, long wholeTop,
        string what) @system
    {
        import std.conv : text;

        foreach (k; 0 .. w.viewRows)
        {
            const a = cast(size_t)(w.top + k), b = cast(size_t)(wholeTop + k);
            if (b >= whole.rows.length)
                break;
            assert(a < w.rows.length, what);
            assert(w.rows[a].text == whole.rows[b].text
                && w.rows[a].srcStart == whole.rows[b].srcStart,
                text(what, ": row ", k, " of the pane: `", w.rows[a].text, "` vs `",
                    whole.rows[b].text, "`"));
        }
    }
}

@("viewer_model.windowed.showsTheWholeLayoutsRows")
@system unittest
{
    const src = windowSource(120);
    auto whole = windowFixture(src, 60, windowed: false);
    auto w = windowFixture(src, 60, windowed: true);
    assert(w.windowLive && !whole.windowLive);
    assert(w.window.end < w.segments.length, "only a window is built");
    checkPane(w, whole, 0, "the first screen");

    // Settled, every height is exact: the document has the whole one's length.
    settleAll(w);
    assert(w.rows.length == whole.rows.length);

    // Scrolling past the window moves it; the pane shows the whole rows.
    foreach (t; [150L, 900, 400, cast(long) whole.rows.length - 20])
    {
        w.scrollTo(t);
        whole.scrollTo(t);
        settleAll(w);
        assert(w.top == whole.top);
        assert(w.window.top <= w.top && w.top < w.window.bottom);
        checkPane(w, whole, whole.top, "scrolled");
    }

    // A width change keeps the reader's line in both, though the windowed
    // one places it by estimates until it settles.
    w.scrollTo(700);
    whole.scrollTo(700);
    foreach (width; [45, 83, 60])
    {
        w.relayout(width);
        whole.relayout(width);
        checkPane(w, whole, whole.top, "reflowed");
        settleAll(w);
        assert(w.rows.length == whole.rows.length, "settled to the whole length");
        assert(w.top == whole.top, "and to the whole top");
        checkPane(w, whole, whole.top, "settled");
    }

    // A jump far outside the window lands on the row the whole layout has.
    foreach (line; [5UL, 600, 250])
    {
        w.gotoSrcLine(line);
        whole.gotoSrcLine(line);
        assert(w.top == whole.top);
        checkPane(w, whole, whole.top, "jumped");
    }
}

@("viewer_model.windowed.aSourceShowsTheWholeLayoutsRows")
@system unittest
{
    import std.array : appender, replicate;
    import std.conv : text;
    import std.process : environment;
    import std.string : indexOf;
    import sparkles.syntax : GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");
    // A D source long enough to window, with functions to fold and a line
    // wider than the pane far from the top.
    auto a = appender!string;
    foreach (i; 0 .. 150)
    {
        a ~= text("int f", i, "(int x)\n{\n    return x + ", i, ";\n}\n\n");
        if (i == 120)
            a ~= text("// ", "wide ", "line ".replicate(30), "\n");
    }
    const src = a[];
    auto registry = GrammarRegistry.fromEnvironment();
    auto cache = TsConfigCache.create(&registry, LabelSet.standard());
    ViewerModel make(bool windowed)
    {
        auto vm = anchorFixture(src, 60);
        vm.cache = &cache;
        vm.windowed = windowed;
        vm.viewRows = 20;
        vm.rebuild();
        // Every seventh function folded: rows are no longer lines.
        foreach (i; 0 .. 150)
            if (i % 7 == 3)
                vm.foldAt(src.indexOf(text("int f", i, "(")) + 9, ViewerModel.FoldOp.close);
        return vm;
    }

    auto whole = make(false);
    auto w = make(true);
    assert(w.windowLive && w.rawWindow && !whole.windowLive);
    assert(w.rows.length == whole.rows.length, "the window stands for every row");
    assert(w.window.bottom < whole.rows.length, "only a window is built");
    assert(w.contentCols == whole.contentCols, "the bar reaches the widest line");
    assert(whole.foldable.length > 100, "functions fold");
    assert(whole.rows.length < whole.lineStarts.length - 50, "and some are folded");
    checkPane(w, whole, 0, "the first screen");

    foreach (t; [200L, 640, 30, cast(long) whole.rows.length - 20])
    {
        w.scrollTo(t);
        whole.scrollTo(t);
        settleAll(w);
        assert(w.top == whole.top);
        checkPane(w, whole, whole.top, "scrolled");
    }
    foreach (width; [45, 83])
    {
        w.relayout(width);
        whole.relayout(width);
        assert(w.top == whole.top && w.rows.length == whole.rows.length);
        checkPane(w, whole, whole.top, "reflowed");
    }
    foreach (line; [700UL, 3, 400])
    {
        w.gotoSrcLine(line);
        whole.gotoSrcLine(line);
        assert(w.top == whole.top);
        checkPane(w, whole, whole.top, "jumped");
    }
}

@("viewer_model.buildsPreview.onlyTheMarkdownPreviewReadsThePaneHeight")
@system unittest
{
    // A host re-fits fences on a height change only where there are fences:
    // the raw view, and the preview's own raw stop, lay out the same at any
    // pane height.
    auto raw = anchorFixture(anchorSource(), 100);
    assert(!raw.buildsPreview, "source");
    auto md = anchorFixture(anchorSource(), 100, preview: true);
    assert(md.buildsPreview, "the preview");
    md.cycleView();
    assert(!md.showPreview && !md.buildsPreview, "Tab: the markdown's source");
}

@("viewer_model.fenceRenderer.aWidthChangeKeepsTheRenderedFences")
@system unittest
{
    import sparkles.doc_view.ansi_model : AnsiSpan;
    import sparkles.doc_view.preview_model : stripSgr;
    import sparkles.syntax : extractMarkdown, GrammarRegistry;
    import sparkles.ui.themes : builtinLight;
    import sparkles.ui.widget : WidgetKind;
    import std.algorithm.iteration : splitter;

    // A fence is rendered once per document and theme: a reflow lays the
    // same lines out again. The decoder stands in for the renderer, so its
    // calls count the fences rendered.
    const src = "intro\n\n```ansi\n\x1b[31mred\x1b[0m plain\n```\n";
    auto reg = GrammarRegistry.fromEnvironment();
    const labels = LabelSet.standard();
    auto cache = TsConfigCache.create(&reg, labels);
    size_t decoded;

    ViewerModel vm;
    vm.names = ["dark", "light"];
    vm.themes = [builtinDark, builtinLight];
    vm.labels = labels;
    vm.cache = &cache;
    vm.applyTheme(0);
    vm.decodeAnsi = (const(char)[] b) {
        ++decoded;
        AnsiLine[] ls;
        foreach (l; stripSgr(b).idup.splitter('\n'))
            if (l.length)
                ls ~= AnsiLine([AnsiSpan(l, fgDefault: true, bgDefault: true)]);
        return ls;
    };
    PreviewModel pm;
    pm.doc = extractMarkdown(reg, src);
    pm.present = true;
    vm.setDocument("t.md", "", src,
        [HighlightEvent.sourceSpan(0, src.length)], pm, TwoslashReturn.init);

    // Each build anchors its own copy: a span's text is still its source
    // after the memoized lines were laid out again.
    void checkAnchored()
    {
        size_t seen;
        foreach (ref node; vm.tree.nodes)
            if (node.kind == WidgetKind.rich)
                foreach (sp; node.spans)
                    if (sp.text == "red")
                    {
                        assert(src[sp.srcStart .. sp.srcEnd] == "red");
                        ++seen;
                    }
        assert(seen == 1);
    }

    vm.relayout(40);
    assert(vm.showPreview && decoded == 1);
    checkAnchored();
    foreach (w; [50, 33, 40])
        vm.relayout(w);
    assert(decoded == 1, "a reflow renders no fence again");
    checkAnchored();

    vm.applyTheme(1);
    assert(decoded == 2, "a new theme renders the fence again");
    checkAnchored();
}

@("viewer_model.scrollAnchor.reflowKeepsTheFirstLine")
@system unittest
{
    // Issue #299: a width change re-wraps the document, so the visual row
    // index the scroll offset used to be stops meaning the same place. The
    // anchor is the SOURCE byte at the top of the pane.
    auto vm = anchorFixture(anchorSource(), 100, preview: true);
    vm.anchorMode = ScrollAnchorMode.segment;
    vm.top = vm.visualOfSrc(14); // numbered paragraph 7, after its blank separators
    const topWide = vm.top;
    const anchor = vm.rows[cast(size_t) vm.top].srcStart;
    assert(anchor != size_t.max);

    vm.relayout(30); // narrower: every long line now wraps
    assert(vm.top != topWide, "reflow must move the anchor's visual row");
    assert(vm.rows[cast(size_t) vm.top].srcStart == anchor,
        "the first visible source byte survived the reflow");

    vm.relayout(100); // and back
    assert(vm.rows[cast(size_t) vm.top].srcStart == anchor);
}

@("viewer_model.scrollAnchor.segmentModeKeepsThePlaceInsideAWrappedLine")
@system unittest
{
    // Segment mode pins the wrap segment, not the line: a reader parked
    // in the middle of a long paragraph stays in the middle of it.
    auto vm = anchorFixture(anchorSource(), 40, preview: true);
    vm.anchorMode = ScrollAnchorMode.segment;

    // Find a CONTINUATION row — one whose source start is past its line's.
    long cont = -1;
    foreach (idx, ref const r; vm.rows)
        if (r.srcStart != size_t.max && r.srcStart > 0 && idx > 0
            && vm.rows[idx - 1].srcStart != size_t.max
            && vm.source[r.srcStart - 1] != '\n')
        {
            cont = cast(long) idx;
            break;
        }
    assert(cont > 0, "the fixture must produce a wrapped continuation row");
    vm.top = cont;
    const anchor = vm.rows[cast(size_t) cont].srcStart;

    vm.relayout(28);
    const ref top = vm.rows[cast(size_t) vm.top];
    assert(top.srcStart <= anchor && anchor < top.srcEnd,
        "the byte that was at the top is still on the top row");
}

@("viewer_model.scrollAnchor.lineModeSnapsToTheLineStart")
@system unittest
{
    auto vm = anchorFixture(anchorSource(), 40, preview: true);
    vm.anchorMode = ScrollAnchorMode.line;

    long cont = -1;
    foreach (idx, ref const r; vm.rows)
        if (r.srcStart != size_t.max && r.srcStart > 0 && idx > 0
            && vm.rows[idx - 1].srcStart != size_t.max
            && vm.source[r.srcStart - 1] != '\n')
        {
            cont = cast(long) idx;
            break;
        }
    assert(cont > 0);
    vm.top = cont;
    const anchor = vm.rows[cast(size_t) cont].srcStart;

    // The line the continuation belongs to.
    size_t lineStart;
    foreach_reverse (s; vm.lineStarts)
        if (s <= anchor)
        {
            lineStart = s;
            break;
        }
    assert(lineStart < anchor, "the fixture row must be mid-line");

    vm.relayout(28);
    assert(vm.rows[cast(size_t) vm.top].srcStart == lineStart,
        "line mode lands on the wrapped line's FIRST segment");
}

@("viewer_model.scrollAnchor.anUnwrappedDocumentDoesNotMoveAtAll")
@system unittest
{
    // The degenerate case the anchor must not disturb: nothing re-wraps, so
    // the restored row is the row it started on, blank lines included.
    auto vm = anchorFixture("a\n\n\n\nbbbb\n", 40);
    foreach (start; 0 .. cast(long) vm.rows.length)
    {
        vm.top = start;
        vm.relayout(20);
        assert(vm.top == start, "a narrower pane moved an unwrapped document");
    }
}

@("viewer_model.scrollAnchor.aTallerPaneNeverPullsTheFirstLineUp")
@system unittest
{
    // The #299 case for the OTHER axis: growing the window must only reveal
    // more of the file after the first line — never scroll back to keep the
    // tail flush with the bottom.
    auto vm = anchorFixture(anchorSource(), 100);
    vm.viewRows = 4;
    const total = cast(long) vm.rows.length;
    vm.scrollVertical(total, 4); // to the bottom
    assert(vm.top == vm.maxTopFor(4));
    const parked = vm.top;

    vm.viewRows = 40; // the window grew past the whole document
    vm.relayout(100);
    assert(vm.top == parked, "the first line stayed put; the tail runs short");
    assert(vm.maxTopFor(40) < parked, "…and it is genuinely past the clamp");
}

@("viewer_model.scrollAnchor.overshootRefusesDownAndClearsGoingUp")
@system unittest
{
    // `NAV6`: while parked past the last full screen, down is refused rather
    // than snapping; up works and returns the view to ordinary clamping.
    auto vm = anchorFixture(anchorSource(), 100);
    vm.viewRows = 4;
    vm.scrollVertical(cast(long) vm.rows.length, 4);
    const parked = vm.top;
    vm.viewRows = 40;
    vm.relayout(100);
    assert(vm.top == parked);

    assert(!vm.scrollVertical(1, 40), "down is refused inside the overshoot");
    assert(vm.top == parked);
    assert(vm.scrollVertical(-1, 40), "up always works");
    assert(vm.top == parked - 1);
    // Still overshooting, so still no travel down — the pane already shows
    // everything below, and snapping would move the first line for nothing.
    assert(!vm.scrollVertical(100, 40));
    assert(vm.top == parked - 1);
    // Back inside the clamp, ordinary behaviour resumes.
    assert(vm.scrollVertical(-100, 40) && vm.top == 0);
    assert(!vm.scrollVertical(5, 40), "the whole document fits: nowhere to go");
    assert(vm.top == vm.maxTopFor(40));
}

@("viewer_model.scrollAnchor.aNewDocumentStartsAtTheTop")
@system unittest
{
    // The anchor must not survive `setDocument`: the outgoing rows describe
    // the outgoing buffer.
    auto vm = anchorFixture(anchorSource(), 100);
    vm.top = vm.visualOfSrc(9);
    assert(vm.top > 0);
    enum other = "one\ntwo\nthree\n";
    vm.setDocument("o.d", "", other,
        [HighlightEvent.sourceSpan(0, other.length)], PreviewModel.init,
        TwoslashReturn.init, "d");
    assert(vm.top == 0, "a new document opens at its first line");
}

/// The file line-number channel's stable name.
enum lineNumberChannelId = "chrome.line-numbers";

/// What survives when the gutter will not fit its share of the pane, highest
/// last to go. Ranked by what the reader loses: line numbers are the document's
/// coordinate system and everything else is spoken about in terms of them; the
/// icon strip is one cell and carries the actionable things; coverage is a
/// whole extra column of a single overlay's data. A blame lane, when it lands,
/// goes below coverage — it is the widest and the most optional.
enum int lineNumberChannelPriority = 30;
/// ditto
enum int iconChannelPriority = 20;
/// ditto
enum int coverageChannelPriority = 10;

/**
Which gutter channels a `--gutter` selection asked for.

A value rather than three flags on the viewer, because the static ANSI and HTML
writers need the same answer and have no viewer to ask. One parser, one set of
names, wherever the gutter is built.
*/
struct GutterSelection
{
    bool numbers = true;
    bool icons = true;
    bool coverage = true;

    /// Whether the reader named channels rather than taking the default. The
    /// stream backends read it: their output *is* text someone pipes and
    /// copies, so they leave the line numbers out until asked for by name,
    /// where an interactive pane shows them from the start.
    bool explicit;

    /**
    Params:
        spec = `all`, `none`, or a comma-separated list of channel names —
            the short name (`numbers`, `icons`, `coverage`) or the full
            channel id

    Returns: `false` when a name matched nothing, having applied the rest — an
        unknown channel is a typo worth reporting, not a reason to render no
        gutter at all.
    */
    bool parse(const(char)[] spec) @safe
    {
        // Not `scope`/`in`: `splitter` over a scope slice is rejected under
        // dip1000 (the range's own methods are not `scope`), a clash the
        // guidelines call out and answer with a plain `const(char)[]`.
        import std.algorithm.iteration : splitter;
        import std.string : strip;

        const trimmed = spec.strip;
        if (trimmed == "all" || trimmed.length == 0)
            return true;

        numbers = icons = coverage = false;
        explicit = trimmed != "none";
        if (!explicit)
            return true;

        bool ok = true;
        foreach (name; trimmed.splitter(','))
        {
            switch (name.strip)
            {
                case "numbers", "line-numbers", lineNumberChannelId:
                    numbers = true;
                    break;
                case "icons", "folds", iconChannelId:
                    icons = true;
                    break;
                case "coverage", coverageChannelId:
                    coverage = true;
                    break;
                default:
                    ok = false;
                    break;
            }
        }
        return ok;
    }
}

/// The merged icon channel's stable name. Not `chrome.folds`: the strip is the
/// shared icon slot (`sparkles.ui.components.gutter`), and folds are merely its
/// only occupant here — a breakpoint or a diagnostic badge joins it rather than
/// claiming a column of its own.
enum iconChannelId = "chrome.icons";

/**
The visual row each foldable region begins on.

Both lists are ordered by source position, so one two-pointer pass suffices;
same-row nested starts keep the outermost. The marker lands on the FIRST
identity-carrying row at-or-after the region's start that still lies inside it
— a markdown section starts at `##` while its heading row's identity starts
after the marker text, and a fence's opening line renders as a header row.
*/
FoldMarker[] foldMarkersOf(in DocRow[] rows, const(Span)[] foldable,
    in DisclosureState!size_t folds) @safe
{
    FoldMarker[] markers;
    size_t ri = 0;
    foreach (sp; foldable)
    {
        while (ri < rows.length && (rows[ri].srcStart == size_t.max
            || rows[ri].srcEnd <= sp.start))
            ++ri;
        if (ri < rows.length && rows[ri].srcStart != size_t.max
            && rows[ri].srcStart < sp.end
            && (!markers.length || markers[$ - 1].row != ri))
            markers ~= FoldMarker(ri, sp.start, folds.isOpen(sp.start));
    }
    return markers;
}

/**
The icon channel's cells: a fold arrow on each foldable region's first row.

Folds go in through $(REF mergedCells, sparkles,ui,components,gutter) rather
than straight into a channel of their own, which is the whole point — the strip
is shared, and `foldPriority` is the bottom of the order. When a breakpoint or a
diagnostic provider lands it claims the same rows at a higher rank and takes the
cell, including the click, with no change here.
*/
GutterCell[] iconCells(in FoldMarker[] markers, size_t rowCount, int width,
    in HitBlock foldHits) @safe
{
    import sparkles.ui.components.gutter : foldPriority, IconClaim, mergedCells;

    IconClaim[] claims;
    foreach (ref const fm; markers)
        claims ~= IconClaim(row: fm.row, priority: foldPriority,
            glyph: fm.open ? "\u25be" : "\u25b8", hitId: foldHits[fm.key]);
    return mergedCells(claims, rowCount, width);
}

@("viewer_model.iconCells.foldArrowsLandOnTheirRowsAndCarryTheirIds")
@safe unittest
{
    // `FLD5` as a channel: the arrow shows the region's state, and its hit id
    // is the fold block's id at the fold key — which is what lets the ONE
    // fold-block path in the host serve both the gutter arrow and the
    // inline placeholder, instead of a second column-shaped hit test.
    HitRegistry registry;
    registry.beginFrame();
    const folds = registry.block(HitKey("folds"), 64);
    const markers = [FoldMarker(row: 0, key: 7, open: true),
        FoldMarker(row: 3, key: 42, open: false)];
    const cells = iconCells(markers, 5, 1, folds);

    assert(cells.length == 5);
    assert(cells[0].text[] == "\u25be" && cells[0].hitId == folds[7]);
    assert(cells[3].text[] == "\u25b8" && cells[3].hitId == folds[42]);
    assert(cells[1].text[] == " " && cells[1].hitId == 0, "inert between them");
}

/// The source (physical) line containing byte `off` — a binary search over the
/// line-start offsets. The gutter's row → line mapping.
size_t srcLineOf(scope const size_t[] lineStarts, size_t off)
    @safe pure nothrow @nogc
{
    size_t lo = 0, hi = lineStarts.length;
    while (lo + 1 < hi)
    {
        const mid = (lo + hi) / 2;
        if (lineStarts[mid] <= off)
            lo = mid;
        else
            hi = mid;
    }
    return lo;
}

/**
One line number per visual row, blank on a wrapped line's continuations.

`NUM1`, and the reason the gutter is composed after layout: which visual row
carries which source line is not knowable before the document is laid out, and
a row that carries none — a below-line block, an interline annotation — must
number nothing rather than repeat its neighbour.
*/
GutterCell[] lineNumberCells(in DocRow[] rows, int width,
    scope size_t delegate(size_t) @safe lineOf) @safe
{
    auto cells = new GutterCell[](rows.length);
    size_t prev = size_t.max;
    foreach (i, ref row; rows)
    {
        if (row.srcStart == size_t.max)
        {
            cells[i] = blankCell(width);
            prev = size_t.max;
            continue;
        }
        const line = lineOf(row.srcStart);
        if (line == prev)
        {
            cells[i] = blankCell(width);   // a continuation row
            continue;
        }
        prev = line;
        cells[i] = lineNumberCell(line, width);
    }
    return cells;
}

@("viewer_model.lineNumberCells.numbersPhysicalLinesOncePerWrap")
@safe unittest
{
    import sparkles.ui.state : DocRow;

    // `NUM1`: number by physical source line, once, on the row that starts it.
    // The three cases that differ, and each of which a reader would notice:
    //   - a blank source line is still a line and carries its number (the
    //     backend painter used to skip these, which no editor does);
    //   - a wrapped line's continuation rows carry nothing, or the same number
    //     repeats down the page;
    //   - a row with no source identity at all — a below-line annotation, an
    //     interline block — numbers nothing rather than inheriting a neighbour.
    const lineStarts = [0UL, 6, 7, 20];   // line 2 (index 1) is blank
    size_t lineOf(size_t off) @safe => srcLineOf(lineStarts, off);

    const rows = [
        DocRow(srcStart: 0, srcEnd: 5),      // line 1
        DocRow(srcStart: 6, srcEnd: 6),      // line 2, blank source line
        DocRow(srcStart: 7, srcEnd: 14),     // line 3
        DocRow(srcStart: 14, srcEnd: 19),    // line 3 continued (wrapped)
        DocRow.init,                          // no identity at all
        DocRow(srcStart: 20, srcEnd: 24),    // line 4
    ];

    const cells = lineNumberCells(rows, 2, &lineOf);
    string[] shown;
    foreach (ref c; cells)
        shown ~= c.text[].idup;

    assert(shown == [" 1", " 2", " 3", "  ", "  ", " 4"]);
}

@("viewer_model.reservedChannels.budgetDropsTheWidestOverlayFirst")
@system unittest
{
    // The policy the ranks encode, on a pane narrow enough to force the choice.
    ViewerModel vm;
    vm.srcTotal = 393;            // three digits
    vm.hasCoverage = true;
    vm.foldable = [Span(0, 10)];  // one foldable region, so the icon strip exists
    vm.widthCols = 120;

    // 1 + 3 + 4, two separators and one before the code.
    assert(gutterWidth(vm.reservedChannels()) == 11);
    assert(vm.reservedChannels().length == 3);

    // A split pane: a third of 30 is 10, one short. Coverage is a whole column
    // for one overlay's data and goes first, whole rather than clipped — a
    // count cut to fit would read as a different number.
    vm.widthCols = 30;
    auto squeezed = vm.reservedChannels();
    assert(squeezed.length == 3, "dropped means disabled, not removed");
    assert(squeezed[2].id == coverageChannelId && !squeezed[2].enabled);
    assert(squeezed[0].enabled && squeezed[1].enabled);

    // Narrower still, and only the document's coordinate system survives.
    vm.widthCols = 12;
    auto narrow = vm.reservedChannels();
    assert(narrow[1].id == lineNumberChannelId && narrow[1].enabled);
    assert(!narrow[0].enabled && !narrow[2].enabled);

    // Before the first layout there is no pane to take a share of, so the
    // channels are reserved in full rather than being dropped against a -1.
    vm.widthCols = -1;
    assert(gutterWidth(vm.reservedChannels()) == 11);
}

@("viewer_model.setGutterChannels.addressesChannelsByName")
@system unittest
{
    ViewerModel vm;
    vm.srcTotal = 100;
    vm.hasCoverage = true;
    vm.foldable = [Span(0, 10)];
    vm.widthCols = 120;

    assert(vm.setGutterChannels("all"));
    assert(vm.reservedChannels().length == 3);

    // `none` leaves no strip at all, rather than three empty ones.
    assert(vm.setGutterChannels("none"));
    assert(gutterWidth(vm.reservedChannels()) == 0);

    // A subset, by short name — the id without its `chrome.`/`overlay.` prefix.
    assert(vm.setGutterChannels("numbers,coverage"));
    const some = vm.reservedChannels();
    assert(some.length == 2);
    assert(some[0].id == lineNumberChannelId && some[1].id == coverageChannelId);

    // The full id is the same word the model uses, so it is accepted too.
    assert(vm.setGutterChannels(iconChannelId));
    assert(vm.reservedChannels()[0].id == iconChannelId);

    // A typo is reported, and the names around it still apply — an unknown
    // channel is worth a message, not a reason to render no gutter.
    assert(!vm.setGutterChannels("numbers,blame"));
    assert(vm.reservedChannels().length == 1);
    assert(vm.reservedChannels()[0].id == lineNumberChannelId);
}

@("viewer_model.gotoSrcLine.revealsAndScrolls")
@system
unittest
{
    // The pair a caller must not split. Landing on a line that a fold hides
    // is the failure this exists to prevent: `scrollTo` alone would put the
    // viewport at a row the fold removed, so the reveal has to happen first
    // and the two cannot be separate call-site steps.
    import sparkles.syntax : HighlightEvent, LabelSet;

    static immutable src = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n";
    auto events = [HighlightEvent.sourceSpan(0, src.length)];

    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.widthCols = 40;
    vm.viewRows = 3;
    vm.applyTheme(0);
    vm.setDocument("t.txt", null, src, events,
        PreviewModel.init, TwoslashReturn.init);

    vm.gotoSrcLine(0);
    assert(vm.top == 0);

    vm.gotoSrcLine(5);
    assert(vm.top == vm.visualOfSrc(5),
        "the jump must land where the line's first visual row is");
    assert(vm.top > 0, "line 5 of 8 must have scrolled something");

    // Past the end clamps rather than throwing — a pasted `file.d:9999`
    // from a stale diagnostic must not take the pane down.
    vm.gotoSrcLine(9_999);
    assert(vm.top >= 0);
}

@("viewer_model.windowed.aRestoredPositionIsBuiltFirst")
@system unittest
{
    import sparkles.syntax : extractMarkdown, GrammarRegistry;
    import std.array : appender;
    import std.conv : text;
    import std.process : environment;
    import std.string : indexOf;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    auto a = appender!string;
    foreach (i; 0 .. 300)
        a ~= text("paragraph ", i, " with enough words to wrap twice at forty columns wide\n\n");
    const src = a[];
    auto registry = GrammarRegistry.fromEnvironment();
    auto doc = extractMarkdown(registry, src);

    ViewerModel open(bool windowed, ScrollAnchor keep)
    {
        ViewerModel vm;
        vm.names = ["dark"];
        vm.themes = [builtinDark];
        vm.labels = LabelSet.standard();
        vm.windowed = windowed;
        vm.viewRows = 12;
        vm.applyTheme(0);
        vm.setDocument("t.md", "", src, [HighlightEvent.sourceSpan(0, src.length)],
            PreviewModel(present: true, doc: doc), TwoslashReturn.init, "markdown");
        // A restored position arrives before the pane has a width.
        vm.restoreAnchor(keep);
        vm.relayout(40);
        return vm;
    }

    // Deep in the document: the first build is a window there, the reader's
    // paragraph at the top, the rest only estimated.
    const keep = ScrollAnchor(src.indexOf("paragraph 200 "), 0);
    auto whole = open(false, keep);
    auto quick = open(true, keep);
    assert(quick.window.end < quick.segments.length && quick.layoutPending);
    assert(quick.rows[cast(size_t) quick.top].srcStart == keep.src);
    assert(whole.rows[cast(size_t) whole.top].srcStart == keep.src);

    // Settled, it is the whole layout's length and place.
    settleAll(quick);
    assert(!quick.layoutPending);
    assert(quick.rows.length == whole.rows.length && quick.top == whole.top);
    assert(quick.rows[cast(size_t) quick.top].srcStart == keep.src);
}

@("viewer_model.scrollAnchor.aPositionRestoredBeforeTheFirstLayoutHolds")
@system unittest
{
    import sparkles.syntax : extractMarkdown, GrammarRegistry;
    import std.array : appender;
    import std.conv : text;
    import std.process : environment;
    import std.string : indexOf;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    // A restored session hands the pane its position before the pane has a
    // width, so before there are rows to find it in.
    auto a = appender!string;
    foreach (i; 0 .. 40)
        a ~= text("paragraph ", i, "\n\n");
    const src = a[];
    auto registry = GrammarRegistry.fromEnvironment();
    ViewerModel vm;
    vm.names = ["dark"];
    vm.themes = [builtinDark];
    vm.labels = LabelSet.standard();
    vm.applyTheme(0);
    vm.setDocument("t.md", "", src, [HighlightEvent.sourceSpan(0, src.length)],
        PreviewModel(present: true, doc: extractMarkdown(registry, src)), TwoslashReturn.init, "markdown");
    const keep = ScrollAnchor(src.indexOf("paragraph 30"), 0);
    vm.restoreAnchor(keep);
    assert(vm.captureAnchor() == keep);
    vm.relayout(40);
    assert(vm.rows[cast(size_t) vm.top].srcStart == keep.src);
}

@("viewer_model.diffEdit.editsTheWorktreeSideAndSaves")
@system unittest
{
    import sparkles.diff : diffText;
    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.doc_view.document : DiffSides;
    import sparkles.input.events : Key, Mods;
    import std.file : readText, remove, tempDir, write;
    import std.path : buildPath;

    // `DST5`: the worktree side opens in the editor at the hunk, re-diffs as
    // it is edited, draws its caret, and an explicit save writes the file.
    enum before = "a\nb\nc\n", after = "a\nB\nc\n";
    const dir = tempDir;
    write(buildPath(dir, "dst5.txt"), after);
    scope (exit)
        remove(buildPath(dir, "dst5.txt"));
    auto dd = diffText(before, after, "dst5.txt", "dst5.txt");
    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["dark"];
    vm.widthCols = 80;
    vm.viewRows = 20;
    vm.applyTheme(0);
    auto session = buildDiffSession(dd);
    vm.setDocument("diff", "", "", null, PreviewModel.init, TwoslashReturn.init, "diff",
        dd, [DiffSides("", before, after)], session);
    assert(vm.diffEditStart() !is null, "a read-only new side refuses");

    session.editable = true;
    session.editRoot = dir;
    vm.setDocument("diff", "", "", null, PreviewModel.init, TwoslashReturn.init, "diff",
        dd, [DiffSides("", before, after)], session);
    assert(vm.diffEditStart(EditorTarget.window) is null);
    assert(vm.diffEditing && vm.diffEdit.caretLine == 2, "the caret is at the hunk");
    assert(vm.diffEditKey(KeyEvent(Key.end)));
    assert(vm.diffEditKey(KeyEvent(Key.char_, '!')));
    assert(vm.diffEdit.text == "a\nB!\nc\n");
    bool caretDrawn;
    foreach (ref kr; vm.cells)
        caretDrawn = caretDrawn || kr.key == diffCaretKey;
    assert(caretDrawn, "the caret's row is in the tree");
    assert(vm.diffEditSave() is null && vm.diffEditSaved);
    assert(readText(buildPath(dir, "dst5.txt")) == "a\nB!\nc\n");
    assert(vm.diffEditKey(KeyEvent(Key.escape)) && !vm.diffEditing && !vm.diffEditOpen,
        "Escape leaves a clean edit");
}

@("viewer_model.comment.writtenUnderTheCursorRowAnchoredByContent")
@system unittest
{
    import sparkles.diff : diffText;
    import sparkles.doc_view.diff_comments : relocate;
    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.doc_view.document : DiffSides;
    import sparkles.input.events : Key;

    // `DCM1`/`DCM2`: the cursor starts on the hunk's first change and moves
    // row by row; a comment written under it is anchored to that line's
    // content and taken when posted.
    enum before = "a\nb\nc\nd\n", after = "a\nB\nc\nd\n";
    auto dd = diffText(before, after, "f.txt", "f.txt");
    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["dark"];
    vm.widthCols = 80;
    vm.viewRows = 20;
    vm.applyTheme(0);
    vm.setDocument("diff", "", "", null, PreviewModel.init, TwoslashReturn.init, "diff",
        dd, [DiffSides("", before, after)], buildDiffSession(dd));
    const first = vm.diffCursorRow();
    assert(dd.rows[first].kind != RowKind.context, "the hunk's first change");
    assert(vm.diffMoveRow(1) && vm.diffCursorRow() == first + 1);
    assert(vm.commentStart() is null && vm.composing);
    bool drawn;
    foreach (ref kr; vm.cells)
        drawn = drawn || kr.key == diffRowCursorKey;
    assert(drawn, "the cursor row is in the tree");

    LocalComment c;
    assert(!vm.commentTake(c), "nothing written yet");
    foreach (ch; "why?")
        vm.commentKey(KeyEvent(Key.char_, ch));
    assert(vm.commentTake(c, "me", 1));
    assert(!vm.composing && c.body_ == "why?" && c.path == "f.txt");
    const row = dd.rows[first + 1];
    assert(c.oldSide == (row.kind == RowKind.removed));
    assert(relocate(c, c.oldSide ? before : after) == (c.oldSide ? row.oldLine : row.newLine));
}

@("viewer_model.conflict.opensOnMarkersAndResolves")
@system unittest
{
    import std.file : readText, remove, tempDir, write;
    import std.path : buildPath;

    // `CFV1`–`CFV4` through the model: a document with markers opens the
    // conflict view; picks resolve it; a save writes it once none remain.
    const path = buildPath(tempDir, "vm-conflict.txt");
    enum text = "a\n<<<<<<< ours\nb\n=======\nc\n>>>>>>> theirs\n";
    write(path, text);
    scope (exit)
        remove(path);
    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["dark"];
    vm.widthCols = 100;
    vm.applyTheme(0);
    vm.setDocument("x", "", "plain\n", null, PreviewModel.init, TwoslashReturn.init, "text");
    assert(vm.conflictStart() == "no conflict markers here");
    vm.setDocument("vm-conflict.txt", "", text, null, PreviewModel.init, TwoslashReturn.init,
        "text");
    vm.docPath = path;
    assert(vm.conflictStart() is null && vm.conflictOpen && vm.conflict.remaining == 1);
    assert(vm.conflictSave() == "1 conflict remains");
    assert(vm.conflictPick(Pick.theirs) && vm.conflict.remaining == 0);
    assert(vm.conflictSave() is null && readText(path) == "a\nc\n");
}

version (unittest)
{
    // A window's prose: every wrapping run with text in the body role, half a
    // cell a byte, broken anywhere, a row a line.
    private final class HalfCellProse : Paragraphs
    {
        import sparkles.ui.canvas : GlyphLine;
        import sparkles.ui.paragraph : ParagraphCluster, ParagraphId;
        import sparkles.ui.widget : Align;
        import sparkles.ui.wrap : TextWrap;

        uint generation = 1;
        size_t prepared;
        private const(TextSpan)[][] held;
        private ParagraphId[] ids;

        const(ParagraphId)[] prepare(in WidgetTree tree) @trusted
        {
            ids = new ParagraphId[tree.nodes.length];
            foreach (i, ref n; tree.nodes)
            {
                bool prose;
                foreach (ref const s; n.spans)
                    prose = prose || s.textStyle.fontRole == FontRole.body;
                if (!prose || n.wrap == TextWrap.none)
                    continue;
                ids[i] = ParagraphId(cast(uint) held.length, generation);
                held ~= n.spans;
                ++prepared;
            }
            return ids;
        }

        private int bytes(ParagraphId id) const @safe
        {
            int n;
            foreach (ref const s; held[id.slot])
                n += cast(int) s.text.length;
            return n;
        }
        int naturalCells(ParagraphId id) => (bytes(id) + 1) / 2;
        int rows(ParagraphId id, int cells) => (bytes(id) + 2 * cells - 1) / (2 * cells);
        void eachRun(ParagraphId, int, int, Align, scope void delegate(size_t, in GlyphLine) @safe) {}
        void eachMark(ParagraphId, int, int, Align, size_t, size_t, size_t, scope void delegate(in GlyphLine) @safe) {}
        void eachCluster(ParagraphId id, int cells, int, Align, scope void delegate(in ParagraphCluster) @safe sink)
        {
            uint n;
            foreach (item, ref const s; held[id.slot])
                foreach (uint k; 0 .. cast(uint) s.text.length)
                {
                    const line = n / (2 * cells);
                    sink(ParagraphCluster(item, k, k + 1, line, n % (2 * cells) / 2f, 0.5f, line, 1));
                    ++n;
                }
        }
        bool keep(ParagraphId id) => id.generation == generation;
    }
}

@("viewer_model.setProse.readsTheHostsParagraphs")
@system unittest
{
    import sparkles.syntax : extractMarkdown, GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;
    import std.process : environment;
    import std.string : indexOf;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    const src = "Prose set in a proportional face, with [a link](http://x) in it.\n\n"
        ~ "A second paragraph, which goes on for longer than the first one does.\n\nThe last.\n";
    auto reg = GrammarRegistry.fromEnvironment();
    auto labels = LabelSet.standard();
    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["d"];
    vm.labels = labels;
    vm.widthCols = 20;
    vm.applyTheme(0);
    PreviewModel pm;
    pm.doc = extractMarkdown(reg, src);
    pm.present = true;
    vm.setDocument("t.md", "", src, [HighlightEvent.sourceSpan(0, src.length)], pm, TwoslashReturn.init);
    const inCells = vm.rows.length;

    auto host = new HalfCellProse;
    DelegateMeasure m;
    m.styledWidth = (scope const(char)[] s, in TextStyle) => cast(int) s.length;
    m.paragraphs = host;
    vm.setProse(FontRole.body, m);
    assert(host.prepared && vm.rows.length < inCells, "twice as much on a row");
    const prepared = host.prepared;
    vm.setProse(FontRole.body, m);
    assert(!vm.keepProse && host.prepared == prepared, "nothing changed: nothing is laid out");

    // The rows, the search and the link read it.
    const at = src.indexOf("second");
    vm.search("second");
    assert(vm.matchRects.length == 1 && vm.matchRects[0].length == 1 && vm.matchRects[0][0].width == 3);
    const box = vm.matchRects[0][0];
    assert(vm.sourceAt(box.x + 0.1f, box.y) == at && vm.sourceAt(box.x + 0.6f, box.y) == at + 1);
    assert(vm.boundaryAt(box.x + 0.4f, box.y) == at + 1, "a drag, to the nearest edge");
    assert(vm.rows[cast(size_t) box.y].srcStart <= at && at < vm.rows[cast(size_t) box.y].srcEnd);
    const label = vm.spansOf(src.indexOf("a link"), src.indexOf("a link") + 1)[0];
    assert(vm.linkAt(Point(cast(int) label.x, cast(int) label.y), PointF(label.x - cast(int) label.x, 0)) !is null);

    // The host let it go: the document is laid out again, the reader's place kept.
    vm.viewRows = 3;
    vm.scrollTo(cast(long) box.y);
    const top = vm.rows[cast(size_t) vm.top].srcStart;
    ++host.generation;
    assert(vm.keepProse && !vm.keepProse);
    assert(vm.rows[cast(size_t) vm.top].srcStart == top);

    // Without a host, cells again.
    vm.setProse(FontRole.body, DelegateMeasure.init);
    assert(vm.proseRole == FontRole.inherit && vm.rows.length == inCells);
}

/// `STX32`: while a long document's estimates settle, the line at the top of
/// the pane stays there on every frame.
@("viewer_model.setProse.estimateSettlesAnchored")
@system unittest
{
    import core.time : usecs;
    import sparkles.syntax : extractMarkdown, GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;
    import std.array : appender, replicate;
    import std.conv : text;
    import std.process : environment;
    import std.string : indexOf;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    auto a = appender!string;
    foreach (i; 0 .. 300)
        a ~= text("paragraph ", i, " says", " a few words more".replicate(i % 7), "\n\n");
    const src = a[];
    auto registry = GrammarRegistry.fromEnvironment();
    auto doc = extractMarkdown(registry, src);

    ViewerModel open(bool windowed)
    {
        ViewerModel vm;
        vm.names = ["dark"];
        vm.themes = [builtinDark];
        vm.labels = LabelSet.standard();
        vm.windowed = windowed;
        vm.viewRows = 12;
        vm.applyTheme(0);
        DelegateMeasure m;
        m.styledWidth = (scope const(char)[] s, in TextStyle) => cast(int) s.length;
        m.paragraphs = new HalfCellProse;
        vm.setProse(FontRole.body, m);
        vm.setDocument("t.md", "", src, [HighlightEvent.sourceSpan(0, src.length)],
            PreviewModel(present: true, doc: doc), TwoslashReturn.init, "markdown");
        vm.restoreAnchor(ScrollAnchor(src.indexOf("paragraph 200 "), 0));
        vm.relayout(24);
        return vm;
    }

    auto vm = open(true);
    assert(vm.layoutPending);
    const first = vm.rows[cast(size_t) vm.top];
    assert(first.srcStart == src.indexOf("paragraph 200 "));
    size_t frames;
    for (; vm.layoutPending; ++frames)
    {
        cast(void) vm.settleLayout(1.usecs);
        assert(vm.rows[cast(size_t) vm.top].srcStart == first.srcStart, "the reader's line moved");
    }
    auto whole = open(false);
    assert(frames > 10 && vm.rows.length == whole.rows.length && vm.top == whole.top);
}
