/**
`MdDoc` → `sparkles:ui` widgets — the $(B composable) markdown view (`UIA6`,
`XFM3`, `WGT2`): one pure, re-entrant mapping from the structural model to a
widget subtree, shared by every consumer — hue's document preview, a twoslash
popup's JSDoc, a fenced block inside either. The sibling of
$(MREF sparkles,syntax,md,render_html): same model, different target.

Re-entrancy is the contract: $(LREF viewMarkdownInto) $(B appends) to a caller's
$(REF Builder, sparkles,ui,widget), so any view may embed a markdown subtree at
any depth, and a `ctx.depth` cap keeps markdown ⊃ fence ⊃ markdown recursion
total (unknown or over-deep content degrades to plain text, never a crash).

Prose wraps as $(B rich runs) — the engine breaks styled spans, inline-`code`
pills are unbreakable spans, and the wrap width is the node's width maximum
(`LAY10`: the view owns no packing loop).
*/
module sparkles.source_view.markdown;

import sparkles.base.term_color : mix, RgbColor, toRgb;
import sparkles.base.text.width : CellAlign = TextAlign;
import sparkles.base.term_style : UnderlineStyle;
import sparkles.syntax.event : byStyledLine, HighlightEvent;
import sparkles.syntax.md.model : codeLineCount, ColAlign, fenceBody, MdBlock,
    MdBlockKind, MdDecoration, MdDiffStatus, MdDoc, MdInline, MdInlineKind,
    Span;
import sparkles.syntax.theme : ResolvedTheme;
import sparkles.syntax.ts.highlighter : highlightInjected;
import sparkles.syntax.ts.injection : TsConfigCache;
import sparkles.syntax.ts.registry : canonicalLanguage;
import sparkles.ui.canvas : RuleEdge;
import sparkles.base.text.writers : formatted;
import sparkles.ui.components.chrome : scrollbar, ScrollbarGlyphs,
    ScrollbarSpec;
import sparkles.ui.geometry : Insets, Point, SizeSpec;
import sparkles.ui.hit_ids : HitBlock;
import sparkles.ui.state : Axis;
import sparkles.ui.style : BorderStyle, Decoration, FontRole, Slot, TextStyle;
import sparkles.ui.widget : Builder, TextSpan, Widget, WidgetKind, WidgetTree;
import sparkles.ui.wrap : TextWrap;

import std.string : strip;
import std.sumtype : match, SumType;

@safe:

/// The view's configuration: measure, identity and recursion budget.
struct MdViewOptions
{
    /// Wrap width maximum in cells (`0` = unbounded; the viewport constrains).
    int maxWidth = 0;
    /// Hit identity stamped on every produced node (`0` = not hit-testable) —
    /// a popup's docs keep the popup's hover identity.
    size_t hitId = 0;
    /// Base text style for prose (a popup passes its docs face/scale).
    TextStyle baseStyle;
    /// Prose slot (`inherit` = the page text; a popup passes `docs`).
    Slot proseSlot = Slot.inherit;
    /// The face paragraphs, headings and list items read in — an
    /// application's viewer passes `FontRole.ui` (design-system D64). Tables,
    /// code spans and fences keep the cell font; `inherit` changes nothing.
    FontRole proseRole = FontRole.inherit;
    /// Nesting budget: markdown ⊃ fence ⊃ markdown recursion stops here and
    /// degrades to plain text (totality — `RND5`).
    int depthBudget = 8;

    /// Optional fence-body renderer (`XFM3`'s nested pipeline at the view
    /// level): `(infoLang, body) → per-line styled spans` — e.g. syntax
    /// highlighting through `highlightInjected`, or a twoslash sub-view.
    /// `null` (or an empty result) renders the fence as plain code lines.
    TextSpan[][] delegate(const(char)[] infoLang, const(char)[] body_) @safe
        fenceRenderer;

    /// The document's resolved theme colors (`MdViewTheme.derive`). Absent
    /// (`theme.present == false`), decorations fall back to palette slots.
    MdViewTheme theme;

    /// The decoration charset (Nerd-glyph defaults; the theme glyph channel).
    MdViewGlyphs glyphs;

    /// An issued block makes fence header bands copy targets: a fence's
    /// header gets `hitId = fenceHits[codeBody.start]` and shows the copy
    /// glyph, so an interactive backend maps a click back to the fence's
    /// source span with no per-fence counter — identity is source-anchored,
    /// like fold keys. Every `…Hits` block is the host's, asked of its
    /// `HitRegistry` (`INP27`) at least as long as the source it indexes;
    /// the empty block (the default) leaves the control inert.
    HitBlock fenceHits;

    /**
    The runners a host offers for try blocks (fileset explorer `FXT2`): the
    input fence of a `::: try <runner>` block whose runner is listed gets a
    ▶ cutout beside its copy cutout, with `hitId = tryHits[codeBody.start]`.
    A runner the host does not offer shows no ▶: the block
    reads as its fences.
    */
    const(char[])[] tryRunners;
    /// ditto
    HitBlock tryHits;
    /**
    What the host shows under a try block whose input fence starts at the
    given offset: a node it adds to `b`, or `uint.max` for nothing. The
    runner's result lives in the app; the view stays a pure function of it.
    */
    uint delegate(ref Builder b, size_t inputStart) @safe tryResult;

    /// Set by `viewTryBlock` for the input fence it renders (not a caller field).
    private bool tryInput;

    /// The `codeBody.start` of the fence just copied (`size_t.max` = none):
    /// its header shows the copied glyph instead of the copy glyph — the
    /// feedback state lives in the app, the view stays a pure function of it.
    size_t copiedFence = size_t.max;

    /// Span starts (`MdBlock.span.start`) of folded regions — each renders
    /// as a one-row placeholder (first source line + a `⋯ N lines` chip)
    /// carrying the whole region's source identity, so selection/copy over a
    /// fold still yields the folded source (`FLD` under `D1`: a fold is a
    /// subtree swapped for a placeholder, so it nests correctly).
    size_t[] foldedSpans;
    /// An issued block makes fold placeholders click targets:
    /// `hitId = foldHits[span.start]` (unfold on click).
    HitBlock foldHits;

    /// The placeholder's leading `▸ ` marker. A host with a gutter fold
    /// column (the GUI) disables it — the column carries the affordance,
    /// and the placeholder shows unobstructed content.
    bool inlineFoldMarker = true;

    /// `codeBody.start` of the fence showing in each code group (`MDP22`).
    /// Source-anchored like `foldedSpans`, so a selection survives a
    /// rebuild and no per-group counter exists to drift; a group whose
    /// fences are all absent from this set shows its first.
    size_t[] activeCodeTabs;
    /// Whether a fence's header repeats its `[label]`. A code group's tab
    /// carries it instead, so the group's active fence clears this.
    bool fenceLabelInHeader = true;
    /// An issued block makes a group's tabs click targets:
    /// `hitId = codeTabHits[fence.codeBody.start]`, so an activation
    /// names the fence itself rather than an index into a list that a
    /// re-parse may have renumbered.
    HitBlock codeTabHits;

    /// In-panel fence line numbers (`COD`): each code-fence body line gets
    /// a muted 1-based number gutter inside the panel.
    bool codeLineNumbers;

    /// How a fence body line longer than its panel behaves (`COD`):
    /// `ScrollOverflow` — lines keep their natural width behind a per-fence
    /// horizontal viewport (`fenceScrolls`), clipped at the panel;
    /// `WrapOverflow` — greedy in-panel wrapping, continuations hanging past
    /// the number gutter; `WrapAtOverflow(n)` — wrap the body so the whole
    /// box is at most `n` cells wide, then scroll horizontally when `n`
    /// exceeds the panel.
    OverflowPolicy codeOverflow;

    /// Per-fence scroll offsets (scroll mode), keyed by the fence's
    /// `codeBody.start` — source-anchored like `activeCodeTabs`, so a
    /// rebuild keeps the reader's place.
    const(FenceScroll)[] fenceScrolls;

    /// Scroll mode: a fence taller than this many lines shows a vertical
    /// viewport of exactly this height plus an inner right track
    /// (`--code-max-lines`; 0 = never).
    int codeMaxLines = 100;

    /// An issued block makes the bottom-border scrollbar a drag target:
    /// `hitId = fenceHBarHits[codeBody.start]`.
    HitBlock fenceHBarHits;
    /// ditto, for the vertical track.
    HitBlock fenceVBarHits;

    /// `codeBody.start` of the fence whose horizontal bar is hovered or
    /// grabbed (`size_t.max` = none): its thumb brightens to the accent —
    /// the cell-space analog of the pane bars' hover feedback. Like
    /// `copiedFence`, the state lives in the app; the view stays pure.
    size_t hotFenceHBar = size_t.max;
    /// ditto, for the vertical track.
    size_t hotFenceVBar = size_t.max;

    /// The left indentation the ancestor chain has already consumed, in
    /// cells (quote bars, list leaders) — maintained by the block cases so
    /// glyph-composed chrome (the fence box) knows its exact width.
    private int indentCols;

    /// The enclosing `::: code-group`'s tab strip, when this fence is its
    /// showing one (set by `viewCodeGroup`; not a caller field) — the strip
    /// renders inside the fence's header band.
    private GroupTabs groupTabs;

    /// The tallest sibling's line count in the enclosing code group (also
    /// set by `viewCodeGroup`): the showing fence pads its body to it —
    /// blank, UNNUMBERED rows — so switching tabs never reflows the
    /// document below the group.
    private int groupMinLines;

    /// `DVN6`: per-block diff verdicts, sorted by `spanStart`. A block whose
    /// `span.start` appears here renders decorated — added/removed tint the
    /// whole subtree through `proseSlot`, changed marks its `emphasis` ranges
    /// — and the verdict is inherited by everything nested inside it.
    const(MdDecoration)[] diffBlocks;

    /// The emphasis in force for the subtree being rendered (set by
    /// `viewBlock` from `diffBlocks`; not something a caller fills in).
    private MdEmphasis diffEmphasis;

    /// The emphasis to hand the inline mapper, or `null` when none is armed.
    private const(MdEmphasis)* emph() const return @safe pure nothrow @nogc
        => diffEmphasis.spans.length != 0 ? &diffEmphasis : null;

    /// Non-zero stamps every table cell wrapper with
    /// `key = tableKeyBase + cell.span.start` — source-anchored identity an
    /// interactive backend resolves back to the document's cell structure
    /// (2-D table selection, per-cell copy) via the cells' frames.
    size_t tableKeyBase = 0;

    /**
    A button after each code span in one column of a table: non-empty, every
    body cell under a header reading `codeActionHeader` follows each of its
    code spans with `codeActionGlyph`. The glyph carries the code span's
    source range, so `sourceOffsetAt` maps a click on it, or on the code, to
    the span — a host's "try it" or "copy".
    */
    string codeActionGlyph;
    /// ditto
    string codeActionHeader;

    /// Tables draw inner ROW separators (`├─┼─┤` between body rows) by
    /// default; the header keeps its heavy rule either way.
    bool tableRowRules = true;

    /// Where link destinations are interned for the terminal's OSC 8 channel.
    /// Non-null and every link's spans are stamped with an id; null (the
    /// default) and the view emits no hyperlink identity at all, which is what
    /// a GPU backend wants — there the pointer shape is the affordance. The
    /// caller owns the table and passes its `uris` to the renderer.
    MdLinkTable* linkTable;

    /// An issued block punches the whole-table copy button into a cutout of
    /// the table's top border, just before the corner (`╭──   ╮` — `TBL6`):
    /// `hitId = tableCopyHits[table.span.start]`, source-anchored like
    /// the fence copy targets.
    HitBlock tableCopyHits;

    /// The `span.start` of the table just copied (`size_t.max` = none): its
    /// cutout shows the copied glyph — feedback state lives in the app, like
    /// `copiedFence`.
    size_t copiedTable = size_t.max;

    /// How a table wider than its panel behaves (`TBL7`), sharing the fence's
    /// `OverflowPolicy` vocabulary: `ScrollOverflow` — natural column widths
    /// behind a per-table framed viewport (pinned frame, scrolled interior,
    /// the bottom border doubling as the scrollbar); `WrapOverflow` — cells
    /// wrap so the table fits the panel, never a bar; `WrapAtOverflow(n)` —
    /// wrap to a total width of `n`, then scroll when `n` exceeds the panel.
    OverflowPolicy tableOverflow;

    /// Scroll/wrap-at modes: a table whose interior (everything between the
    /// top and bottom border) exceeds this many lines shows a fixed-height
    /// vertical viewport whose right border is the track (`TBL8`;
    /// `--table-max-lines`; 0 = never).
    int tableMaxLines = 100;

    /// Per-table scroll offsets, keyed by the table's `span.start` —
    /// source-anchored like `fenceScrolls`.
    const(TableScroll)[] tableScrolls;

    /// An issued block makes the table's bottom-border scrollbar a drag
    /// target: `hitId = tableHBarHits[table.span.start]`.
    HitBlock tableHBarHits;
    /// ditto, for the vertical track.
    HitBlock tableVBarHits;

    /// `span.start` of the table whose horizontal bar is hovered or grabbed
    /// (`size_t.max` = none) — the fence bars' hover feedback, for tables.
    size_t hotTableHBar = size_t.max;
    /// ditto, for the vertical track.
    size_t hotTableVBar = size_t.max;

    /// Host-supplied table refinements beyond markdown's own vocabulary —
    /// the DSV grid's needs (`docs/specs/hue/dsv-preview.md` `DSG2`/`DSG4`/
    /// `DSG5`/`DSG7`). Markdown documents leave it default (inert).
    MdTableExtras tableExtras;
}

/// See $(LREF MdViewOptions.tableExtras). Every field composes with the
/// document's own table markup; defaults change nothing.
struct MdTableExtras
{
    /// Leading stub / row-header columns (`TableProps.headerCols`): the
    /// stub rule is drawn heavy and width-budgeted — hue's record-number
    /// gutter (`DSG5`).
    size_t headerCols;
    /// Uniform per-column content-width cap in cells (0 = none) —
    /// `TableProps.columnMaxWidths` filled for every column; over-cap
    /// content wraps (`DSG4`).
    size_t columnMaxWidth;
    /// EXACT per-column content widths in cells — the same array feeds
    /// `TableProps.columnMinWidths` and `columnMaxWidths`, so the column
    /// can neither shrink to its content nor grow past it. The
    /// geometry-stability channel: a host that renders only a WINDOW of a
    /// long table (hue's viewport-culled DSV grid, `DSN4`) pins the widths
    /// it measured over its sample here, so the grid keeps ONE geometry as
    /// the window scrolls over rows of differing width (`DSN3`). A floor
    /// alone would not do it — a row wider than the sample still widens a
    /// column, which is the table visibly resizing under the reader. A `0`
    /// entry or a column past the array is left to fit its content.
    const(size_t)[] columnWidths;
    /// `TableViewportSpec.virtualLines`/`virtualOffset` (`DSN4`): the extent
    /// of the view this table is a WINDOW onto, and where the window sits in
    /// it. 0 = the table carries its own rows and its bar describes them.
    size_t virtualRows;
    size_t virtualRowOffset; /// ditto
    /// Per-column alignment overrides. An `inherit` entry (or a column past
    /// the array) keeps the document's own `ColAlign`; `Align.decimal`
    /// engages the core's decimal-pad solver (`DSG7`).
    const(CellAlign)[] columnAligns;
    /// Pin the header band while the vertical table viewport scrolls
    /// (`TableViewportSpec.pinHeader`, `DSG2`). Sugar for
    /// `freezeTopRows = 1` (the md table's one header row).
    bool pinHeader;
    /// Per-VIEW-column header badges (`DSS1`'s rank chrome, e.g. `1▲`):
    /// rendered as an extra span after the header cell's text, carrying NO
    /// source identity — so selection skips it and copies never include it.
    /// "" / a column past the array = no badge.
    const(char[])[] headerBadges;
    /// Freeze panes (`TableViewportSpec.freeze*`): first/last grid rows and
    /// columns held at the viewport edges while the interior scrolls —
    /// frozen rows still scroll horizontally, frozen columns vertically.
    /// Rows engage with the vertical viewport, columns with the horizontal
    /// one; hue's DSV grid freezes its record-number gutter
    /// (`freezeLeftColumns`, `DSG5`).
    size_t freezeTopRows;
    size_t freezeBottomRows;   /// ditto
    size_t freezeLeftColumns;  /// ditto
    size_t freezeRightColumns; /// ditto
}

/// The emphasis in force while rendering a subtree: which source ranges are
/// marked and with what slot.
struct MdEmphasis
{
    const(Span)[] spans;
    Slot slot = Slot.inherit;
}

/// How content wider than its panel behaves — the one overflow vocabulary
/// shared by `--code-overflow` and `--table-overflow` (see
/// $(LREF MdViewOptions.codeOverflow) / `tableOverflow`). A `SumType` whose
/// default is `ScrollOverflow` (today's behavior); construct the others as
/// `OverflowPolicy(WrapOverflow())` / `OverflowPolicy(WrapAtOverflow(n))`.
struct ScrollOverflow
{
}

/// ditto — fit to the available box, never a bar.
struct WrapOverflow
{
}

/// ditto — wrap to a total width of `width` cells (frame included), then
/// scroll horizontally when `width` exceeds the available box.
struct WrapAtOverflow
{
    int width;
}

/// ditto
alias OverflowPolicy = SumType!(ScrollOverflow, WrapOverflow, WrapAtOverflow);

/// The policy's shape, without `match!` noise at the use sites.
bool isScroll(in OverflowPolicy p) @safe pure nothrow @nogc
    => p.match!((in ScrollOverflow _) => true, _ => false);

/// ditto
bool isWrap(in OverflowPolicy p) @safe pure nothrow @nogc
    => p.match!((in WrapOverflow _) => true, _ => false);

/// The wrap-at target width, or 0 for the other policies.
int wrapAtWidth(in OverflowPolicy p) @safe pure nothrow @nogc
    => p.match!((in WrapAtOverflow w) => w.width, _ => 0);

/// One fence's scroll position: `x` cells of the body scrolled off to the
/// left, `y` lines scrolled off the top (only fences past
/// `MdViewOptions.codeMaxLines` scroll vertically), keyed by the fence's
/// `codeBody.start`.
struct FenceScroll
{
    size_t bodyStart;
    int x;
    int y;
    /// How far past `x`/`y` the body is scrolled, in fractions of a cell
    /// (`LAY7`): a pixel target paints it, a cell target shows `x`/`y`.
    float fx = 0;
    /// ditto
    float fy = 0;
}

/**
The `Widget.key` a fence body's viewport (and its number gutter) carries,
and a table's scrolled parts: their shift brackets stay at every offset, so
a painter that knows the scroll sets the fraction as it paints (`LAY7`,
`Widget.shiftBracket`). Disjoint from every other key the views use by
their top bits.
*/
enum size_t fenceShiftKeyBase = 0xF5C0_0000_0000_0000UL;
/// ditto
enum size_t tableShiftKeyBase = 0xF5D0_0000_0000_0000UL;
/// ditto
enum size_t shiftKeyMask = 0xFFF0_0000_0000_0000UL;

/// ditto — a fence's, by its `codeBody.start`.
size_t fenceShiftKey(size_t bodyStart) @safe pure nothrow @nogc
    => fenceShiftKeyBase | (bodyStart & ~shiftKeyMask);

/// ditto — a table's, by its `span.start`.
size_t tableShiftKey(size_t tableStart) @safe pure nothrow @nogc
    => tableShiftKeyBase | (tableStart & ~shiftKeyMask);

/// One table's scroll position (`TBL7`/`TBL8`): `x` interior cells scrolled
/// off to the left, `y` interior lines scrolled off the top, keyed by the
/// table's `span.start`.
struct TableScroll
{
    size_t tableStart;
    int x;
    int y;
    /// How far past `x`/`y` the interior is scrolled, in fractions of a
    /// cell (`LAY7`).
    float fx = 0;
    /// ditto
    float fy = 0;
}

/// A code group's tab strip, as the showing fence's header sees it.
private struct GroupTabs
{
    string[] titles;
    size_t[] ids;
    size_t active;
}

/**
Theme-derived document colors — hue's render-markdown design language, resolved
once per (theme, page) pair: role colors from the theme's `markup.*` labels,
accent hues borrowed from stable syntax roles (functions blue, strings green,
numbers red, types yellow, keywords purple), and the mixed panel/band tints.
This is the $(B syntax channel) at document scope; the view stamps these as
resolved overrides (`TextSpan.fg`, `Widget.*Override`), bypassing the palette.
*/
struct MdViewTheme
{
    bool present;
    RgbColor pageFg, pageBg;
    RgbColor headingFg, codeFg, linkFg, quoteFg;
    RgbColor codePanelBg, codeHeaderBg, inlineCodeBg, ruleFg;
    RgbColor accentBlue, accentGreen, accentRed, accentYellow, accentPurple;
    RgbColor[6] headingAccents; /// per heading level (index = level-1)
    RgbColor[4] quoteBars;      /// nested quote-bar colors, by depth (mod 4)

    /// Resolves the set from `theme` against the page colors.
    static MdViewTheme derive(const ResolvedTheme theme, RgbColor pageFg,
        RgbColor pageBg) @safe
    {
        RgbColor role(string name, RgbColor fallback)
        {
            const spec = theme[theme.labels.resolve(name)];
            return toRgb(spec.fg, fallback);
        }

        MdViewTheme v = {present: true, pageFg: pageFg, pageBg: pageBg};
        v.headingFg = role("markup.heading", pageFg);
        v.codeFg = role("markup.raw", pageFg);
        v.linkFg = role("markup.link", pageFg);
        v.quoteFg = role("markup.quote", mix(pageFg, pageBg, 0.35));
        v.codePanelBg = mix(pageBg, pageFg, 0.08);
        v.codeHeaderBg = mix(pageBg, pageFg, 0.16);
        v.inlineCodeBg = mix(pageBg, pageFg, 0.12);
        v.ruleFg = mix(pageBg, pageFg, 0.4);
        v.accentBlue = role("function", v.linkFg);
        v.accentGreen = role("string", RgbColor(0x40, 0xc0, 0x60));
        v.accentRed = role("number", RgbColor(0xe0, 0x60, 0x50));
        v.accentYellow = role("type", RgbColor(0xd8, 0xb0, 0x40));
        v.accentPurple = role("keyword", RgbColor(0xb0, 0x70, 0xd0));
        v.headingAccents = [v.headingFg, v.accentBlue, v.accentPurple,
            v.accentGreen, v.accentYellow, v.accentRed];
        v.quoteBars = [v.quoteFg, v.accentBlue, v.accentGreen, v.accentPurple];
        return v;
    }
}

/// The markdown decoration charset — Nerd-glyph defaults (the theme's glyph
/// channel; pass an ASCII set for glyph-poor terminals).
struct MdViewGlyphs
{
    /// nf-md-format-header-1..6, painted per-level accent.
    string[6] headingIcons = [
        "\U000F0CA1", "\U000F0CA3", "\U000F0CA5",
        "\U000F0CA7", "\U000F0CA9", "\U000F0CAB",
    ];
    string checkedBox = "\U000F0C52 ";   /// 󰱒
    string uncheckedBox = "\U000F0131 "; /// 󰄱
    string[4] bullets = ["●", "○", "◆", "◇"]; /// unordered, cycled by depth
    string noteIcon = "\U000F02FD";      /// 󰋽
    string tipIcon = "\U000F0336";       /// 󰌶
    string importantIcon = "\U000F017E"; /// 󰅾
    string warningIcon = "\U000F002A";   /// 󰀪
    string cautionIcon = "\U000F0CE6";   /// 󰳦
    string copyIcon = "\U0000F0C5";      ///  (fence header copy affordance)
    string copiedIcon = "\U0000F00C";    ///  (feedback after a copy)
    string tryIcon = "▶";               /// a try block's run affordance (`FXT2`)
    string tryLabel = "try it";         /// the words beside it, widening its target
    /// A link's leading icon, by destination (`MDP8`): see $(LREF linkIcon).
    string linkGithubIcon = "\U0000F09B"; ///  github
    string linkGitlabIcon = "\U0000F296"; ///  gitlab
    string linkMailIcon = "\U000F01EE";   /// 󰇮 mailto
    string linkWebIcon = "\U000F059F";    /// 󰖟 any other http(s)
    string linkFileIcon = "\U0000F15C";   ///  a local path
    /// An image's glyph (`MDP9`): a monochrome Nerd icon, not the `🖼` emoji,
    /// which rasterizes as tofu through a font atlas.
    string imageIcon = "\U000F0976";      /// 󰥶

    /// The icon for a link to `dest`: by host, then by scheme, else a file.
    string linkIcon(scope const(char)[] dest) const @safe pure nothrow @nogc
    {
        import std.algorithm.searching : canFind, startsWith;

        if (dest.canFind("github.com"))
            return linkGithubIcon;
        if (dest.canFind("gitlab"))
            return linkGitlabIcon;
        if (dest.startsWith("mailto:"))
            return linkMailIcon;
        if (dest.startsWith("http://") || dest.startsWith("https://"))
            return linkWebIcon;
        return linkFileIcon;
    }
}

/// The whole document as its own tree (the common non-embedded case).
WidgetTree viewMarkdown(const MdDoc doc, MdViewOptions opt = MdViewOptions.init)
{
    auto b = Builder();
    const root = viewMarkdownInto(b, doc, opt);
    return b.finish(root);
}

/// Appends the document's view to `b` and returns its root index — the
/// re-entrant form every embedding view calls.
uint viewMarkdownInto(ref Builder b, const MdDoc doc,
    MdViewOptions opt = MdViewOptions.init)
    => blocksColumn(b, doc.root.children, doc.source, opt);

/**
A run of the document's top-level blocks, `[first, end)`, that lays out as
one child of the document's column: a block, or a folded heading together
with the blocks its fold hides.

A segment's height depends on nothing outside it but the options, so a
viewer can lay out the segments it shows and place the rest by their
heights ($(LREF viewMarkdownWindowInto)).
*/
struct MdSegment
{
    size_t first; /// the first block, by index into the root's children
    size_t end;   /// one past the last block
}

/// The segments of `blocks` under the fold set `foldedSpans` (block span
/// starts), in order: the children $(LREF viewMarkdownInto) lays out.
MdSegment[] mdSegments(in MdBlock[] blocks, in size_t[] foldedSpans) @safe pure nothrow
{
    MdSegment[] segments;
    for (size_t i = 0; i < blocks.length;)
    {
        const end = segmentEnd(blocks, i, foldedSpans);
        segments ~= MdSegment(i, end);
        i = end;
    }
    return segments;
}

/**
Appends the view of the segments `[first, end)` of `doc` (as
$(LREF mdSegments) numbers them) to `b`, the first one `above` rows down:
the window of a document whose other segments are only placed, not built.

Every row of the window is the row the whole document's view has there, as
long as `above` is the height of the segments before it with the column's
gap after each. Returns the column's root; its children are the segments,
after a blank spacer when `above > 0`.
*/
uint viewMarkdownWindowInto(ref Builder b, const MdDoc doc, MdViewOptions opt,
    MdSegment window, int above)
    in (window.first <= window.end && window.end <= doc.root.children.length)
    in (above >= 0)
    => blocksColumn(b, doc.root.children[window.first .. window.end], doc.source, opt,
        above: above);

/**
The frame's OSC 8 URI table: destinations interned to small ids, so a
`TextSpan` carries a `ushort` rather than a slice and the terminal renderer
turns a run of equal ids into one hyperlink.

Hand one to $(LREF MdViewOptions.linkTable) and it fills as the view is built;
pass `uris` to $(REF Screen.render, sparkles,tui,render) alongside the grid.
Ids are 1-based, `0` meaning "not a hyperlink". The entries borrow from the
document source, so the table must not outlive it.

Interning is a linear scan: a document has few distinct link destinations, and
one id per DESTINATION (rather than per link) means a URL repeated across a
page opens one hyperlink identity — which is what a terminal wants for
highlight-on-hover of all occurrences.
*/
struct MdLinkTable
{
    /// The destinations, indexed from 1 by a span's `linkId`.
    const(char)[][] uris;

    /// `dest`'s id, adding it if new. Returns `0` for an empty destination, or
    /// once the id space is exhausted (65535 distinct URLs on one screen is
    /// not a real document, and silently wrapping would mislink text).
    ushort intern(const(char)[] dest) @safe
    {
        if (dest.length == 0)
            return 0;
        foreach (i, u; uris)
            if (u == dest)
                return cast(ushort)(i + 1);
        if (uris.length >= ushort.max)
            return 0;
        uris ~= dest;
        return cast(ushort) uris.length;
    }
}

/// One rendered link: the source byte range its LABEL occupies, plus where it
/// points. The range is the link inline's own span, which contains every byte
/// the label's spans carry source identity for — so a pointer hit resolved
/// through $(REF sourceOffsetAt, sparkles,ui,state) lands inside it.
struct MdLinkRange
{
    size_t start; /// inclusive
    size_t end;   /// exclusive
    const(char)[] dest;  /// the resolved destination
    const(char)[] title; /// the title, or "" — borrowed from the document

    /// Whether `offset` falls inside this link.
    bool contains(size_t offset) const @safe pure nothrow @nogc
        => offset >= start && offset < end;
}

/**
Every link in `doc`, in document order — the data a host needs to answer "is
the pointer over a link?" without the widget tree learning about links.

A `TextSpan` carries no interactive identity (only `srcStart`/`srcEnd`), and a
whole prose row is one `rich` widget, so a link cannot be addressed by
`Widget.hitId`. Instead the caller maps a pointer cell to a source byte with
$(REF sourceOffsetAt, sparkles,ui,state) and looks it up here — the same
source-anchored idiom folds, fences and table cells already use, and the one
hue uses for twoslash token hover.

Images are included: they have a destination too, and a preview that shows the
alt text should still report the pointer over it. Links with no destination
(an unresolved reference degrades to text before reaching here, but a
malformed inline link can still produce one) are skipped — there is nothing to
point at.
*/
MdLinkRange[] mdLinkRanges(const MdDoc doc) @safe
{
    MdLinkRange[] out_;

    void walkInlines(const(MdInline)[] inls)
    {
        foreach (ref const inl; inls)
        {
            if ((inl.kind == MdInlineKind.link || inl.kind == MdInlineKind.image)
                && inl.linkDest.length != 0)
                out_ ~= MdLinkRange(inl.span.start, inl.span.end,
                    inl.linkDest, inl.linkTitle);
            walkInlines(inl.children); // a link inside an emphasis, say
        }
    }

    void walkBlocks(const(MdBlock)[] blocks)
    {
        foreach (ref const b; blocks)
        {
            walkInlines(b.inlines); // headings, paragraphs and TABLE CELLS
            walkBlocks(b.children);
        }
    }

    walkBlocks(doc.root.children);
    return out_;
}

// One column of blocks with a blank line's worth of gap between them. A
// folded block collapses to its placeholder; a folded HEADING folds its whole
// section (the sibling run up to the next heading of the same or higher level).

/**
Views a `::: code-group` (`MDP22`): a tab strip over exactly one fence.

The showing fence is named by its own `codeBody.start` in
`MdViewOptions.activeCodeTabs`, so the selection is source-anchored like a
fold and survives a rebuild; a group with no selection shows its first
fence. A tab's title is the fence's `[label]` with the brackets peeled,
falling back to its language — which is what an unlabelled ` ```ansi `
output fence inside a group needs, and what VitePress does.
*/
private uint viewCodeGroup(ref Builder b, ref const MdBlock blk,
    const(char)[] src, MdViewOptions opt)
{
    import sparkles.ui.components.chrome : tabStrip;
    import sparkles.ui.state : PressState;

    if (!blk.children.length)
        return blocksColumn(b, blk.children, src, opt);

    size_t active;
    string[] titles;
    size_t[] ids;
    foreach (i, ref const f; blk.children)
    {
        foreach (a; opt.activeCodeTabs)
            if (a == f.codeBody.start)
                active = i;
        titles ~= tabTitle(f);
        ids ~= opt.codeTabHits[f.codeBody.start];
    }

    MdViewOptions inner = opt;
    inner.fenceLabelInHeader = false;
    // Height stability: the group renders as tall as its TALLEST member,
    // so activating a tab never reflows the document below the group.
    foreach (ref const f; blk.children)
    {
        const n = codeLineCount(fenceBody(f, src).text);
        if (n > inner.groupMinLines)
            inner.groupMinLines = n;
    }
    // Themed, the strip renders INSIDE the showing fence's header band —
    // tabs, language icons, and the copy affordance share the one line.
    if (opt.theme.present)
    {
        inner.groupTabs = GroupTabs(titles, ids, active);
        return viewBlock(b, blk.children[active], src, inner);
    }
    const strip = tabStrip(b, titles, active, HitBlock.init, PressState.init,
        fitLabels: true, ids: ids);
    const body = viewBlock(b, blk.children[active], src, inner);
    return b.add(Widget(kind: WidgetKind.column, children: [strip, body],
        width: SizeSpec.grow()));
}

/**
A try block (`FXT1`, `FXT2`): its input fence, with the ▶ cutout when the host
offers its runner, then the expected result's fence under an `expected` rule,
then whatever the host's `tryResult` shows for it.
*/
private uint viewTryBlock(ref Builder b, ref const MdBlock blk, const(char)[] src,
    MdViewOptions opt)
{
    import std.algorithm.searching : canFind;

    MdViewOptions input = opt;
    input.tryInput = opt.tryHits && opt.tryRunners.canFind(blk.infoLang);
    uint[] rows = [viewBlock(b, blk.children[0], src, input)];
    if (blk.children.length > 1)
    {
        rows ~= b.add(Widget(kind: WidgetKind.text, text: "expected", slot: Slot.muted,
            textStyle: proseStyle(opt, title: false)));
        rows ~= viewBlock(b, blk.children[1], src, opt);
    }
    if (opt.tryResult !is null)
    {
        const shown = opt.tryResult(b, blk.children[0].codeBody.start);
        if (shown != uint.max)
            rows ~= shown;
    }
    return b.add(Widget(kind: WidgetKind.column, children: rows, width: SizeSpec.grow()));
}

/// A fence's tab title: its `[label]` unbracketed (with the language icon in
/// front when one exists), else its language — which the icon replaces
/// outright, the glyph being the recognizable form.
private string tabTitle(ref const MdBlock fence) @safe pure nothrow
{
    const(char)[] l = fence.label;
    if (l.length >= 2 && l[0] == '[' && l[$ - 1] == ']')
        l = l[1 .. $ - 1];
    if (!l.length)
        return langTitle(fence.infoLang);
    const icon = langIcon(fence.infoLang);
    return icon.length ? icon ~ " " ~ l.idup : l.idup;
}

// One past the last block of the segment starting at `i`: a folded heading
// hides every following block up to the next heading of its level or above.
private size_t segmentEnd(in MdBlock[] blocks, size_t i, in size_t[] foldedSpans)
    @safe pure nothrow @nogc
{
    import std.algorithm.searching : canFind;

    if (!foldedSpans.canFind(blocks[i].span.start) || blocks[i].kind != MdBlockKind.heading)
        return i + 1;
    const level = blocks[i].level;
    size_t end = i + 1;
    while (end < blocks.length
        && !(blocks[end].kind == MdBlockKind.heading && blocks[end].level <= level))
        ++end;
    return end;
}

private uint blocksColumn(ref Builder b, in MdBlock[] blocks,
    const(char)[] src, MdViewOptions opt, int listDepth = 0,
    int quoteDepth = 0, int above = 0)
{
    import std.algorithm.searching : canFind;

    auto rows = new uint[](0);
    // A window's spacer: the column's gap after it puts the first block
    // `above` rows down.
    if (above > 0)
        rows ~= b.add(Widget(kind: WidgetKind.box, height: SizeSpec.fixed(above - 1)));
    for (size_t i = 0; i < blocks.length; ++i)
    {
        if (opt.foldedSpans.canFind(blocks[i].span.start))
        {
            // Capture the folded block's identity BEFORE the sibling scan
            // advances `i`: re-reading blocks[i] inside the loop compared
            // every next heading against the just-consumed block (usually a
            // level-0 paragraph), so the scan swallowed the rest of the
            // document — and the placeholder then carried the LAST consumed
            // block's start as its unfold key, so the fold could never be
            // reopened.
            const foldIdx = i;
            const foldStart = blocks[i].span.start;
            i = segmentEnd(blocks, i, opt.foldedSpans) - 1;
            const srcEnd = blocks[i].span.end;
            rows ~= collapsedFace(b, blocks[foldIdx], foldStart, srcEnd, src,
                opt, listDepth, quoteDepth);
            continue;
        }
        rows ~= viewBlock(b, blocks[i], src, opt, listDepth, quoteDepth);
    }
    // `grow`: fill the viewport (or the parent's content box) so full-width
    // chrome — heading bands, fence panels, rules — really is full-width.
    // Under an unbounded root the natural size still shrink-wraps, so a
    // hover popup keeps its content-sized measure.
    return b.add(Widget(kind: WidgetKind.column, children: rows, gap: 1,
        width: SizeSpec.grow()));
}

// A folded region's one-row stand-in: `▸ <first source line> ⋯ N lines`,
// carrying the whole region's source identity (selection copies the fold).
private uint foldPlaceholder(ref Builder b, size_t start, size_t end,
    const(char)[] src, MdViewOptions opt)
{
    import sparkles.base.text.writers : writeInteger;
    import sparkles.base.buffer : SharedBuffer;

    const clampedEnd = end > src.length ? src.length : end;
    const body_ = src[start .. clampedEnd];
    size_t firstLen = body_.length;
    size_t lines = 1;
    foreach (i, ch; body_)
        if (ch == '\n')
        {
            if (lines == 1)
                firstLen = i;
            ++lines;
        }

    SharedBuffer!(char, 32) n;
    writeInteger(n, lines);
    TextSpan[] spans;
    if (opt.inlineFoldMarker)
        spans ~= TextSpan("▸ ", opt.proseSlot, opt.baseStyle, noBreak: true);
    spans ~= TextSpan(body_[0 .. firstLen], opt.proseSlot, opt.baseStyle,
        noBreak: true, srcStart: start, srcEnd: clampedEnd);
    spans ~= TextSpan("  ⋯ " ~ n[].idup ~ " lines", Slot.gutter,
        opt.baseStyle, noBreak: true);
    Widget w = Widget(kind: WidgetKind.rich, spans: spans,
        slot: opt.proseSlot, textStyle: opt.baseStyle,
        hitId: opt.foldHits ? opt.foldHits[start] : opt.hitId);
    return b.add(w);
}

/**
The markdown fold-range provider (`FSR3`): the foldable regions of `doc` as
source byte spans, document order — heading sections (heading start → the end
of the sibling run before the next same-or-higher heading), fenced code,
block quotes, lists, and tables. Spans are the fold keys (the same
source-anchored identity the copy targets use), consumed by
$(REF DisclosureState, sparkles,ui,state) + `MdViewOptions.foldedSpans`.
*/
Span[] foldableSpans(const MdDoc doc) @safe
{
    Span[] spans;

    void walk(in MdBlock[] blocks)
    {
        for (size_t i = 0; i < blocks.length; ++i)
        {
            final switch (blocks[i].kind) with (MdBlockKind)
            {
                case codeGroup, tryBlock:
                    walk(blocks[i].children);
                    break;

                case heading:
                {
                    size_t end = blocks[i].span.end;
                    size_t j = i + 1;
                    while (j < blocks.length
                        && !(blocks[j].kind == heading
                            && blocks[j].level <= blocks[i].level))
                        end = blocks[j++].span.end;
                    if (j > i + 1) // an empty section has nothing to fold
                        spans ~= Span(blocks[i].span.start, end);
                    break;
                }
                case codeFence, blockQuote, list, table:
                    spans ~= blocks[i].span;
                    break;
                case document, paragraph, listItem, tableRow, tableCell,
                    thematicBreak, htmlBlock:
                    break;
            }
            walk(blocks[i].children);
        }
    }

    walk(doc.root.children);
    return spans;
}

// The collapsed face of a folded region (`FLD3`): the block keeps its
// styled look — a heading its icon/accent/band, a themed fence its header
// band — with the `⋯ N lines` chip appended; the face is the unfold click
// target and its last identity span stretches over the whole region, so
// selection-copy of a fold yields the folded source. Blocks without a
// styled one-row face keep the raw-first-line placeholder.
private uint collapsedFace(ref Builder b, ref const MdBlock blk,
    size_t start, size_t end, const(char)[] src, MdViewOptions opt,
    int listDepth, int quoteDepth)
{
    const clampedEnd = end > src.length ? src.length : end;
    const foldHit = opt.foldHits ? opt.foldHits[start] : opt.hitId;

    uint styledFace(Widget w)
    {
        import sparkles.ui.wrap : TextWrap;

        w.hitId = foldHit;
        // A face never wraps: the wrap engine re-derives sliced fragments'
        // srcEnd, which would clip the region identity back to the text.
        w.wrap = TextWrap.none;
        w.spans ~= TextSpan(formatted!writeFoldChip(src, start, clampedEnd).toString,
            Slot.gutter, opt.baseStyle, noBreak: true);
        foreach_reverse (ref sp; w.spans)
            if (sp.srcStart != size_t.max)
            {
                sp.srcEnd = clampedEnd; // block-granular region identity
                break;
            }
        return b.add(w);
    }

    if (blk.kind == MdBlockKind.heading && opt.theme.present)
    {
        // Render the heading through its normal case, then re-shape the
        // produced rich node into the face (chip + hit id + identity).
        const id = viewBlock(b, blk, src, opt, listDepth, quoteDepth);
        Widget w = b.nodes[id];
        b.nodes = b.nodes[0 .. id]; // reclaim; styledFace re-adds
        return styledFace(w);
    }
    if (blk.kind == MdBlockKind.codeFence && opt.theme.present)
        return styledFace(themedFenceHeader(blk, opt));

    return foldPlaceholder(b, start, end, src, opt);
}

// Writes the `  ⋯ N lines` chip text for a folded region.
private void writeFoldChip(W)(ref W w, const(char)[] src, size_t start, size_t end)
{
    import sparkles.base.text.writers : writeText;

    size_t lines = 1;
    foreach (char ch; src[start .. end])
        if (ch == '\n')
            ++lines;
    writeText(w, i"  \u22EF $(lines) lines");
}

// A rule-glyph text span in the fence chrome's colors.
private TextSpan ruleSpan(in MdViewOptions opt, string text_) @safe
    => TextSpan(text_, Slot.border, opt.baseStyle, noBreak: true,
        fg: opt.theme.ruleFg, hasFg: opt.theme.present);

/// ditto — `n` repetitions of `glyph`.
private string repGlyph(string glyph, int n) @safe pure nothrow
{
    string s;
    foreach (_; 0 .. n)
        s ~= glyph;
    return s;
}

// The fence header as the collapsed fold face sees it: one rich widget in
// the top-border style (`╭─ <title> ─`), carrying the opening line's
// identity — `collapsedFace` appends its chip and re-anchors it.
private Widget themedFenceHeader(ref const MdBlock blk, MdViewOptions opt)
{
    const(char)[] lbl = langTitle(blk.infoLang);
    if (blk.label.length && opt.fenceLabelInHeader)
        lbl = lbl ~ " " ~ blk.label;
    Widget w = Widget(kind: WidgetKind.rich, spans: [
            ruleSpan(opt, "╭─ "),
            TextSpan(lbl, Slot.code, codeStyle(opt),
                fg: opt.theme.codeFg, hasFg: opt.theme.present,
                srcStart: blk.span.start,
                srcEnd: blk.codeBody.start),
            ruleSpan(opt, " ─")],
        slot: Slot.code, hitId: opt.hitId,
        paintBackground: true, textStyle: codeStyle(opt));
    if (opt.theme.present)
    {
        w.bgOverride = opt.theme.codePanelBg;
        w.hasBgOverride = true;
    }
    return w;
}

// The fence's TOP border row (`COD1`/`COD2`): the language — or the code
// group's tab strip (`MDP22`) — embedded in the border line, the copy
// affordance in a cutout before the corner (`COD3`):
// `╭─ 󰌠 python ────── ⧉ ─╮`. Glyph-composed, so every backend renders it
// identically; widths are exact because the box width is.
private uint fenceTopBorder(ref Builder b, ref const MdBlock blk,
    MdViewOptions opt, int boxW)
{
    import sparkles.ui.components.chrome : tabStrip;
    import sparkles.base.text.grapheme : visibleWidth;
    import sparkles.ui.state : PressState;

    const hit = opt.fenceHits ? opt.fenceHits[blk.codeBody.start] : opt.hitId;

    // Every box-drawing cell of the header — grouped or not — sits on the
    // code panel's band; in a grouped header only the tab CAPTIONS keep
    // their own fills (the strip's walls band via `TabCaps`).
    uint rich(TextSpan[] spans, size_t hitId = 0, bool banded = true)
    {
        Widget w = Widget(kind: WidgetKind.rich, spans: spans,
            slot: Slot.border, wrap: TextWrap.none,
            hitId: hitId ? hitId : opt.hitId,
            paintBackground: banded, textStyle: codeStyle(opt));
        if (banded && opt.theme.present)
        {
            w.bgOverride = opt.theme.codePanelBg;
            w.hasBgOverride = true;
        }
        return b.add(w);
    }

    uint[] kids;
    int used;

    if (opt.groupTabs.titles.length)
    {
        // The strip is a BOXED part of the border (MDP22): its own top
        // border above, the tabs' bottom edge being the box's top border
        // line — the strip's `╭` is the box's top-left corner and the left
        // wall flows straight down through it:
        //   ╭─────────┬─────────╮
        //   │ 󰡨 app.d │ 󰌠 build ├─────────── ⧉ ─╮
        //   │ 1 void main() {}                   │
        import sparkles.ui.components.chrome : TabCaps, tabStripTopBorder;

        // The strip's BOX-DRAWING cells sit on the code panel's own
        // background — the chrome reads as one piece with the block below —
        // while the captions keep their fills (accent tint active, page
        // idle).
        TabCaps caps = TabCaps("│", "│", "└");
        if (opt.theme.present)
        {
            caps.bandBg = opt.theme.codePanelBg;
            caps.hasBandBg = true;
        }
        const strip = tabStrip(b, opt.groupTabs.titles, opt.groupTabs.active,
            HitBlock.init, PressState.init, fitLabels: true, ids: opt.groupTabs.ids,
            caps: caps);
        kids ~= strip;
        used = 2 + cast(int) opt.groupTabs.titles.length - 1; // walls
        foreach (t; opt.groupTabs.titles)
            used += cast(int) visibleWidth(t) + 2;
        const hasCopy0 = cast(bool) opt.fenceHits;
        const tailW0 = hasCopy0 ? 5 : 1;
        int fill0 = boxW - used - tailW0;
        if (fill0 < 0)
            fill0 = 0;
        kids ~= rich([ruleSpan(opt, repGlyph("─", fill0))]);
        if (hasCopy0)
        {
            TextSpan icon0 = TextSpan(" "
                ~ (opt.copiedFence == blk.codeBody.start
                    ? opt.glyphs.copiedIcon : opt.glyphs.copyIcon) ~ " ",
                Slot.code, codeStyle(opt), noBreak: true,
                fg: opt.theme.codeFg, hasFg: opt.theme.present);
            kids ~= rich([icon0], hit);
            kids ~= rich([ruleSpan(opt, "─╮")]);
        }
        else
            kids ~= rich([ruleSpan(opt, "╮")]);
        const tabsRow = b.add(Widget(kind: WidgetKind.row, children: kids,
            width: SizeSpec.fixed(boxW)));
        return b.add(Widget(kind: WidgetKind.column, children: [
                tabStripTopBorder(b, opt.groupTabs.titles, caps), tabsRow],
            width: SizeSpec.fixed(boxW)));
    }

    // `FXU24`: the language after the corner, the try block's ▶ (`FXT2`) and
    // the copy affordance (`COD3`) before the other:
    // `╭─ 󰌠 python ──────── ▶ try it  ⧉ ─╮`. On a pixel target the fence's
    // ring runs through the row's middle and the language and the ▶ are
    // badges on it, rounded, centred on its line and filled with the page's
    // colour, which hides the ring behind them; the copy icon is a cutout in
    // it. The rule's glyphs are a cell target's only, and on a cell target
    // the row is the code panel's band throughout.
    const(char)[] lbl = langTitle(blk.infoLang);
    if (blk.label.length && opt.fenceLabelInHeader)
        lbl = lbl ~ " " ~ blk.label;
    uint frameRule(string glyphs)
    {
        const w = rich([ruleSpan(opt, glyphs)]);
        b.nodes[w].decoration.cellsOnly = true;
        return w;
    }
    // `spans` on the ring: on a pixel target the page's colour behind them
    // (a badge's rounded and outlined in `outline`, a cutout's square), on a
    // cell target the band.
    uint onRing(TextSpan[] spans, size_t hitId, bool badge, RgbColor outline = RgbColor.init,
        bool hasOutline = false, Slot outlineSlot = Slot.border)
    {
        Widget band = Widget(kind: WidgetKind.row, children: [rich(spans, hitId, false)],
            slot: Slot.code, paintBackground: true, decoration: Decoration(cellsOnly: true));
        if (opt.theme.present)
        {
            band.bgOverride = opt.theme.codePanelBg;
            band.hasBgOverride = true;
        }
        Widget w = Widget(kind: WidgetKind.row, children: [b.add(band)],
            slot: Slot.surfaceBase, paintBackground: true,
            decoration: badge
                ? Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets.all(1),
                    borderSlot: outlineSlot, borderRadius: fenceBadgeRadiusPx,
                    drawInset: fenceBadgeInsetPx, pixelsOnly: true)
                : Decoration(drawHeight: fenceCutoutHeightPx, pixelsOnly: true));
        if (opt.theme.present)
        {
            w.bgOverride = opt.theme.pageBg;
            w.hasBgOverride = true;
            w.borderOverride = opt.theme.ruleFg;
            w.hasBorderOverride = true;
        }
        if (hasOutline)
        {
            w.borderOverride = outline;
            w.hasBorderOverride = true;
        }
        return b.add(w);
    }
    TextSpan pad(string s) => TextSpan(s, Slot.code, codeStyle(opt), noBreak: true);

    kids ~= frameRule("╭─");
    kids ~= onRing([pad(" "),
        TextSpan(lbl, Slot.code, codeStyle(opt),
            fg: opt.theme.codeFg, hasFg: opt.theme.present,
            srcStart: blk.span.start, srcEnd: blk.codeBody.start),
        pad(" ")], 0, true);
    used = 2 + 1 + cast(int) visibleWidth(lbl) + 1;

    // The right end, laid out first so the rule between knows its length.
    uint[] tail;
    int tailW;
    if (opt.tryInput)
    {
        // A button, not a label: its glyph and words in the success colour,
        // outlined in it, bold, and a cell wider each side than the label.
        const run = opt.glyphs.tryIcon ~ " " ~ opt.glyphs.tryLabel;
        auto codeBold = codeStyle(opt);
        codeBold.bold = true;
        TextSpan words = TextSpan(run, Slot.success, codeBold, noBreak: true,
            fg: opt.theme.accentGreen, hasFg: opt.theme.present);
        tail ~= onRing([pad("  "), words, pad("  ")], opt.tryHits[blk.codeBody.start], true,
            opt.theme.accentGreen, opt.theme.present, Slot.success);
        tailW += 4 + cast(int) visibleWidth(run);
    }
    const hasCopy = cast(bool) opt.fenceHits;
    if (hasCopy)
    {
        if (tail.length)
        {
            tail ~= frameRule("─");
            tailW += 1;
        }
        const run = opt.copiedFence == blk.codeBody.start
            ? opt.glyphs.copiedIcon : opt.glyphs.copyIcon;
        tail ~= onRing([pad(" "), TextSpan(run, Slot.code, codeStyle(opt), noBreak: true,
            fg: opt.theme.codeFg, hasFg: opt.theme.present), pad(" ")], hit, false);
        tailW += 2 + cast(int) visibleWidth(run);
    }

    int fill = boxW - used - tailW - 2;
    if (fill < 0)
        fill = 0;
    kids ~= frameRule(repGlyph("─", fill));
    kids ~= tail;
    kids ~= frameRule("─╮");

    return b.add(Widget(kind: WidgetKind.row, children: kids,
        width: SizeSpec.fixed(boxW)));
}

/// The corner radius of a badge on a fence's ring (its language, its ▶) on
/// a pixel target, in CSS px (`FXU24`).
enum int fenceBadgeRadiusPx = 6;

/// How far inside its row a fence's badge is drawn, in CSS px: nearly the
/// row's height, centred on the ring's line.
enum int fenceBadgeInsetPx = 1;

/// The height of the copy icon's cutout in a fence's ring, in CSS px: the
/// ring's line and a little either side.
enum int fenceCutoutHeightPx = 4;

// The fence's BOTTOM border row: `╰──╯` — and, when the body overflows
// horizontally, the horizontal SCROLLBAR (`COD6`). The ordinary border line
// remains below one semantic scrollbar leaf, so a cell backend gets
// `╰──━━━━────╯` while a pixel backend expands the same thumb around the
// border's centre. The leaf's interior rect is the drag target; the corners
// are decoration, not an independently re-derived track inset.
private uint fenceRuleRun(ref Builder b, MdViewOptions opt, string text)
{
    return b.add(Widget(kind: WidgetKind.rich,
        spans: [ruleSpan(opt, text)], slot: Slot.border,
        wrap: TextWrap.none, textStyle: codeStyle(opt),
        decoration: Decoration(cellsOnly: fenceRinged(opt))));
}

/**
Whether a fence's frame is one ring on a pixel target (`FXU24`): its
surface's rounded border, at the lines its glyphs draw on a cell target,
which are then a cell target's only. A code group's fence keeps its glyphs:
its tabs rise above the frame's top line, which a ring would cross.
*/
private bool fenceRinged(in MdViewOptions opt) @safe pure nothrow @nogc
    => opt.groupTabs.titles.length == 0;

private uint fenceBottomBorder(ref Builder b, MdViewOptions opt,
    ref const MdBlock blk, int boxW, int widest, int innerW, int offsetX,
    bool hOver)
{
    const track = boxW - 2;
    uint[] parts = [fenceRuleRun(b, opt, "╰")];
    if (hOver && track > 0)
    {
        // The bar IS this border (`SCV11`): its track glyph is the rule glyph
        // and its track colour the rule colour, so it owns the line instead of
        // overlaying a copy of it. `paintsIdleTrack` is what makes that true on
        // the pixel target too — the hairline it draws idle is the same 1px
        // `OpKind.rule` paints and `drawBox` gives a light arm (`BOX1`), which
        // is why the separate rule run underneath can go.
        const hot = opt.hotFenceHBar == blk.codeBody.start;
        parts ~= scrollbar(b, ScrollbarSpec(
            content: widest,
            viewport: innerW,
            offset: offsetX,
            axis: Axis.x,
            glyphs: ScrollbarGlyphs('━', '─'),
            edge: RuleEdge.centerY,
            hasEdge: true,
            hitId: opt.fenceHBarHits
                ? opt.fenceHBarHits[blk.codeBody.start] : opt.hitId,
            trackFg: opt.theme.ruleFg,
            hasTrackFg: opt.theme.present,
            thumbFg: hot ? opt.theme.accentBlue : opt.theme.codeFg,
            hasThumbFg: opt.theme.present,
            paintsIdleTrack: true,
        ), track);
    }
    else
        parts ~= fenceRuleRun(b, opt, repGlyph("─", track));
    parts ~= fenceRuleRun(b, opt, "╯");

    Widget w = Widget(kind: WidgetKind.row, children: parts,
        slot: Slot.border, paintBackground: true,
        textStyle: opt.baseStyle, width: SizeSpec.fixed(boxW),
        decoration: Decoration(cellsOnly: fenceRinged(opt)));
    if (opt.theme.present)
    {
        w.bgOverride = opt.theme.codePanelBg;
        w.hasBgOverride = true;
    }
    return b.add(w);
}

// The vertical track of a tall fence (`COD6`): the `│` border column below
// one semantic scrollbar leaf. Its `┃` cell fallback and the pixel rail are
// therefore two renderings of the same extent/offset payload.
private uint fenceVTrack(ref Builder b, MdViewOptions opt,
    ref const MdBlock blk, int lines, int shownRows, int offsetY)
{
    // The right border IS this bar (`SCV11`), the vertical twin of the bottom
    // one: one leaf owning the border column instead of a bar stacked over a
    // run of `│` cells.
    const hot = opt.hotFenceVBar == blk.codeBody.start;
    return scrollbar(b, ScrollbarSpec(
        content: lines,
        viewport: shownRows,
        offset: offsetY,
        axis: Axis.y,
        glyphs: ScrollbarGlyphs('┃', '│'),
        edge: RuleEdge.centerX,
        hasEdge: true,
        hitId: opt.fenceVBarHits
            ? opt.fenceVBarHits[blk.codeBody.start] : opt.hitId,
        trackFg: opt.theme.ruleFg,
        hasTrackFg: opt.theme.present,
        thumbFg: hot ? opt.theme.accentBlue : opt.theme.codeFg,
        hasThumbFg: opt.theme.present,
        paintsIdleTrack: true,
    ), shownRows);
}

// A fenced code block: the bordered panel, its body lines, the scrollbars and
// the copy affordance. Out of `viewBlock` so its locals stay out of the frame
// every level of that recursion pays for: an unoptimized build does not share
// stack slots, so they cost each list and quote level as much as the fence.
private uint viewCodeFence(ref Builder b, ref const MdBlock blk,
    const(char)[] src, MdViewOptions opt)
{
    // A bordered code panel. The body's lines come from the nested
    // pipeline when a fenceRenderer is supplied (syntax highlighting,
    // a twoslash sub-view); plain pre-formatted code otherwise.
    auto rows = new uint[](0);
    // The body as CODE: a quoted fence's `> ` continuation prefixes
    // dropped, `fb.srcAt` keeping the identity channel exact.
    const fb = fenceBody(blk, src);
    const code = fb.text;

    TextSpan[][] styled;
    if (opt.fenceRenderer !is null)
        styled = opt.fenceRenderer(blk.infoLang, code);

    // The in-panel number gutter (COD): 1-based, right-aligned over
    // the body's digit width, muted, synthetic (no identity).
    size_t bodyLines = 1;
    foreach (char c; code)
        if (c == '\n')
            ++bodyLines;

    // `DVN6`: a fence is diffed by LINE, and its rows do not go
    // through the prose path, so a changed line is tinted as a whole
    // row. Offsets come from the body itself rather than from the
    // spans, which a fence renderer may leave unanchored.
    Slot rowSlot(size_t li) @safe
    {
        if (opt.diffEmphasis.spans.length == 0)
            return Slot.code;
        size_t at, n;
        foreach (i, char c; code)
        {
            if (c != '\n')
                continue;
            if (n++ == li)
                return lineTouched(opt, fb.srcAt(at), fb.srcAt(i));
            at = i + 1;
        }
        return n == li
            ? lineTouched(opt, fb.srcAt(at), fb.srcAt(code.length))
            : Slot.code;
    }
    int numW;
    // The gutter width follows the tallest GROUP sibling too, so a
    // tab switch cannot shift the code column sideways.
    for (auto n = bodyLines > opt.groupMinLines ? bodyLines
            : opt.groupMinLines; n; n /= 10)
        ++numW;
    TextSpan numberSpan(size_t lineNo) @safe
    {
        import sparkles.base.buffer : SharedBuffer;
        import sparkles.base.text.writers : writeInteger;

        SharedBuffer!(char, 24) t;
        writeInteger(t, lineNo);
        char[] cell;
        foreach (_; t[].length .. numW)
            cell ~= ' ';
        cell ~= t[];
        cell ~= ' ';
        return TextSpan(cell.idup, Slot.gutter, codeStyle(opt),
            noBreak: true);
    }

    // Per-line span lists + their (diff-tinted) slots, mode-agnostic.
    TextSpan[][] lineSpans;
    Slot[] lineSlots;
    if (styled.length)
    {
        foreach (li, line; styled)
        {
            // Renderer offsets are body-relative; anchor them to the
            // fence body's source position (the identity channel).
            foreach (ref s; line)
                if (s.srcStart != size_t.max)
                {
                    s.srcStart = fb.srcAt(s.srcStart);
                    s.srcEnd = fb.srcAt(s.srcEnd);
                }
            lineSpans ~= line.length ? line
                : [TextSpan(" ", Slot.code, codeStyle(opt))];
            lineSlots ~= rowSlot(li);
        }
    }
    else
    {
        size_t start = 0;
        void line(const(char)[] t, size_t at) @safe
        {
            lineSpans ~= [
                TextSpan(t.length ? t : " ", Slot.code, codeStyle(opt),
                    srcStart: fb.srcAt(at),
                    srcEnd: fb.srcAt(at + t.length))];
            lineSlots ~= lineTouched(opt, fb.srcAt(at),
                fb.srcAt(at + t.length));
        }

        foreach (i, char c; code)
            if (c == '\n')
            {
                line(code[start .. i], start);
                start = i + 1;
            }
        if (start < code.length)
            line(code[start .. $], start);
    }

    import sparkles.base.text.grapheme : visibleWidth;

    // Group height stability (`MDP22`): the showing fence pads its
    // body to the tallest sibling with blank rows — the number
    // gutter finishes at the REAL line count, never numbering the
    // padding — so a tab switch cannot reflow the document below.
    const realLines = cast(int) lineSpans.length;
    while (cast(int) lineSpans.length < opt.groupMinLines)
    {
        lineSpans ~= [TextSpan(" ", Slot.code, codeStyle(opt))];
        lineSlots ~= Slot.code;
    }

    // ── The integrated-border chrome (COD1/COD2/COD6) ─────────────
    // Geometry first: the box is glyph-composed, so its width must
    // be exact — which it is, because `opt.indentCols` tracked every
    // ancestor's left padding. Unbounded (a popup's docs): the box
    // shrink-wraps to its content.
    const gutterW = opt.codeLineNumbers ? numW + 1 : 0;

    // `wrap-at:N` pre-wraps the body to N's interior and then rides
    // the scroll structure over the wrapped lines: the box caps at N,
    // the h bar appears only when N exceeds the panel, and
    // `codeMaxLines` counts visual lines. `srcLineOf` keeps the
    // gutter numbering on first lines; continuations blank.
    const wrapAtW = wrapAtWidth(opt.codeOverflow);
    int[] srcLineOf;
    if (wrapAtW > 0)
    {
        import sparkles.ui.wrap : wrapSpans;

        const wrapW = wrapAtW - 4 - gutterW > 1
            ? wrapAtW - 4 - gutterW : 1;
        TextSpan[][] visual;
        Slot[] visualSlots;
        foreach (li, spans; lineSpans)
        {
            auto wl = wrapSpans(spans, wrapW);
            if (!wl.length)
                wl = [spans];
            foreach (k, line; wl)
            {
                visual ~= line;
                visualSlots ~= lineSlots[li];
                srcLineOf ~= k == 0 ? cast(int) li : -1;
            }
        }
        lineSpans = visual;
        lineSlots = visualSlots;
    }

    int widest;
    foreach (spans; lineSpans)
    {
        int w;
        foreach (ref const s; spans)
            w += cast(int) visibleWidth(s.text);
        if (w > widest)
            widest = w;
    }
    const bounded = opt.maxWidth > 0;
    int boxW = bounded ? opt.maxWidth - opt.indentCols
        : widest + gutterW + 4;
    if (wrapAtW > 0 && wrapAtW < boxW)
        boxW = wrapAtW;
    const innerW = boxW - 4 - gutterW; // border + pad each side
    const lines = cast(int) lineSpans.length;
    const scrolling = !isWrap(opt.codeOverflow);
    const shownRows = scrolling && opt.codeMaxLines > 0
        && lines > opt.codeMaxLines ? opt.codeMaxLines : lines;
    const vOver = shownRows < lines;
    const hOver = scrolling && bounded && innerW > 0
        && widest > innerW;
    const fs = fenceScrollOf(opt, blk.codeBody.start);

    uint body_;
    if (scrolling)
    {
        // The body is a horizontal — and, past `codeMaxLines`, a
        // vertical — VIEWPORT (`LAY7`): lines keep their natural
        // extent; `clipX`/`clipY` scissor them, `childOffset` is
        // this fence's scroll. The number gutter is a twin viewport
        // scrolling y only, pinned in x — like every code view
        // worth reading.
        foreach (li, spans; lineSpans)
            rows ~= b.add(Widget(kind: WidgetKind.rich,
                spans: spans, slot: lineSlots[li],
                hitId: opt.hitId, paintBackground: true,
                textStyle: codeStyle(opt)));
        Widget vp = Widget(kind: WidgetKind.column, children: rows,
            clipX: true, clipY: vOver,
            childOffset: Point(fs.x, vOver ? fs.y : 0),
            width: SizeSpec.grow());
        // Scrolled between cells (`LAY7`), on a target that can —
        // keyed, so a painter sets the fraction without a rebuild.
        vp.childOffsetFracX = fs.fx;
        vp.childOffsetFracY = vOver ? fs.fy : 0;
        vp.key = fenceShiftKey(fs.bodyStart);
        vp.shiftBracket = true;
        if (vOver)
            vp.height = SizeSpec.fixed(shownRows);
        const viewport = b.add(vp);

        uint[] parts;
        if (opt.codeLineNumbers)
        {
            auto nums = new uint[](0);
            foreach (li; 0 .. lineSpans.length)
            {
                // Under wrap-at, continuations carry no number.
                const srcLi = wrapAtW > 0 ? srcLineOf[li]
                    : cast(int) li;
                nums ~= b.add(Widget(kind: WidgetKind.rich,
                    spans: [srcLi >= 0 && srcLi < realLines
                        ? numberSpan(srcLi + 1)
                        : TextSpan(repGlyph(" ", numW + 1),
                            Slot.gutter, codeStyle(opt),
                            noBreak: true)],
                    slot: Slot.gutter, textStyle: codeStyle(opt)));
            }
            // Fixed, not fit: the viewport's natural width is its
            // widest (overflowing) line, and the row's deficit
            // would otherwise squeeze the gutter's trailing space.
            Widget nc = Widget(kind: WidgetKind.column,
                children: nums, width: SizeSpec.fixed(numW + 1),
                clipY: vOver,
                childOffset: Point(0, vOver ? fs.y : 0));
            nc.childOffsetFracY = vOver ? fs.fy : 0;
            nc.key = fenceShiftKey(fs.bodyStart);
            nc.shiftBracket = vOver;
            if (vOver)
                nc.height = SizeSpec.fixed(shownRows);
            parts ~= b.add(nc);
        }
        parts ~= viewport;
        if (vOver)
        {
            // The track IS the right border (like the bottom-border
            // h bar): a 1-cell gap where the padding was, then the
            // `│/┃` column sitting on the panel's right edge — the
            // decoration drops its right side to make room.
            parts ~= b.add(Widget(kind: WidgetKind.column,
                width: SizeSpec.fixed(1)));
            parts ~= fenceVTrack(b, opt, blk, lines, shownRows,
                fs.y);
        }
        body_ = b.add(Widget(kind: WidgetKind.row, children: parts,
            width: SizeSpec.grow()));
    }
    else
    {
        // In-panel greedy wrapping; continuations hang past the
        // number gutter (which therefore blanks on them, like the
        // old preview's wrapped code rows). The rows carry the
        // interior as their width MAXIMUM — the measure pass sizes
        // wrapped heights against it; without the bound it measures
        // the unwrapped line (one row) and the continuations would
        // overflow the panel onto the bottom border.
        foreach (li, spans; lineSpans)
        {
            if (opt.codeLineNumbers && cast(int) li < realLines)
                spans = numberSpan(li + 1) ~ spans;
            Widget w = Widget(kind: WidgetKind.rich,
                spans: spans, slot: lineSlots[li],
                hitId: opt.hitId, paintBackground: true,
                wrap: TextWrap.greedy,
                hangIndent: opt.codeLineNumbers ? numW + 1 : 0,
                textStyle: codeStyle(opt));
            w.width.max = innerW + gutterW;
            rows ~= b.add(w);
        }
        body_ = b.container(WidgetKind.column, rows);
    }

    // The sides are paint-time decoration, so a wrap-mode body of
    // any wrapped height still gets them; the top and bottom borders
    // are glyph rows in BOTH modes — corners, row-center alignment,
    // and an empty body's closing line come for free, and scroll
    // mode's bottom row doubles as the scrollbar.
    Widget panel = Widget(kind: WidgetKind.panel, children: [body_],
        slot: Slot.surface, paintBackground: true,
        padding: vOver ? Insets(0, 0, 0, 2) : Insets(0, 2, 0, 2),
        hitId: opt.hitId,
        width: SizeSpec.fixed(boxW),
        decoration: Decoration(
            borderWidth: vOver ? Insets(0, 0, 0, 1)
                : Insets(0, 1, 0, 1),
            borderStyle: BorderStyle.solid,
            borderSlot: Slot.border,
            cellsOnly: fenceRinged(opt)));
    if (opt.theme.present)
    {
        panel.bgOverride = opt.theme.codePanelBg;
        panel.hasBgOverride = true;
        panel.borderOverride = opt.theme.ruleFg;
        panel.hasBorderOverride = true;
    }

    // On a pixel target the panel's surface is one rounded box inside the
    // frame the border rows and sides draw, from rule to rule, rather than
    // whole cells under the body alone; a cell target draws none of it.
    // Ringed (`FXU24`), the frame is that box's border: one stroke, as wide on
    // the sides as on the top and bottom, the surface filling its corners.
    // Its top runs through the top row's middle, under the badges there, and
    // the body's first line is the next row's, as on a cell target.
    const ringed = fenceRinged(opt);
    Widget fence = Widget(kind: WidgetKind.column, children: [
            fenceTopBorder(b, blk, opt, boxW), b.add(panel),
            fenceBottomBorder(b, opt, blk, boxW, widest, innerW, fs.x, hOver)],
        slot: Slot.surface, paintBackground: true,
        width: SizeSpec.fixed(boxW),
        decoration: Decoration(borderRadius: fenceRadiusPx, insideGlyphFrame: true,
            borderStyle: ringed ? BorderStyle.solid : BorderStyle.none,
            borderWidth: ringed ? Insets.all(1) : Insets.init, borderSlot: Slot.border));
    fence.bgOverride = panel.bgOverride;
    fence.hasBgOverride = panel.hasBgOverride;
    fence.borderOverride = panel.borderOverride;
    fence.hasBorderOverride = panel.hasBorderOverride;
    return b.add(fence);
}

/// The corner radius a fence's surface is drawn with on a pixel target, in
/// CSS px: about the arc a `╭` glyph draws.
enum int fenceRadiusPx = 6;

/*
`spans` with `glyph` after each code span (`MdViewOptions.codeActionGlyph`),
carrying its source range. A code span a `\|` cut in pieces is one run of
pieces a backslash apart, and gets one.
*/
private TextSpan[] withCodeActions(TextSpan[] spans, string glyph) @safe pure nothrow
{
    static bool code(in TextSpan s) => s.slot == Slot.chip && s.srcStart != size_t.max;
    TextSpan[] out_;
    foreach (i, s; spans)
    {
        out_ ~= s;
        if (!code(s))
            continue;
        if (i + 1 < spans.length && code(spans[i + 1]) && spans[i + 1].srcStart <= s.srcEnd + 1)
            continue; // the run goes on
        size_t start = s.srcStart;
        for (size_t j = i; j > 0 && code(spans[j - 1]) && s.srcStart != size_t.max
            && spans[j].srcStart <= spans[j - 1].srcEnd + 1; --j)
            start = spans[j - 1].srcStart;
        out_ ~= TextSpan(glyph, Slot.accentPrimary, noBreak: true, srcStart: start, srcEnd: s.srcEnd);
    }
    return out_;
}

@("md.view.codeActions")
@safe pure nothrow unittest
{
    // `a`, `b \| c`: the second is one span in two pieces, a backslash apart.
    auto spans = [TextSpan("a", Slot.chip, srcStart: 0, srcEnd: 3), TextSpan(", "),
        TextSpan("b ", Slot.chip, srcStart: 5, srcEnd: 8), TextSpan("| c", Slot.chip, srcStart: 9, srcEnd: 13)];
    const got = withCodeActions(spans, " ▶");
    assert(got.length == 6);
    assert(got[1].text == " ▶" && got[1].srcStart == 0 && got[1].srcEnd == 3);
    assert(got[5].text == " ▶" && got[5].srcStart == 5 && got[5].srcEnd == 13);
}

// A table, out of `viewBlock` for the same reason as `viewCodeFence`.
private uint viewTable(ref Builder b, ref const MdBlock blk,
    const(char)[] src, MdViewOptions opt)
{
    import sparkles.base.text.width : TextAlign;
    import sparkles.ui.components.table : TableProps;
    import sparkles.ui.components.table.widgets : buildTableWidgets,
        SpanCell, TableCutout, TableViewportSpec, TableWidgetStyle;

    // The table is the shared span-capable component's widget view
    // (`MDP10` via `sparkles.ui.components.table`): this arm only
    // assembles styled cell spans from the AST — measurement, track
    // sizing, the grid glyphs, the header rule and the copy cutout
    // all live in `buildTableWidgets`. Rows may be ragged (missing
    // trailing cells render as blank fillers, unkeyed).
    size_t cols;
    foreach (ref const row; blk.children)
        if (row.children.length > cols)
            cols = row.children.length;
    if (cols == 0)
        return b.container(WidgetKind.column, null);

    // The column whose code spans get a button, by its header.
    size_t actionCol = size_t.max;
    if (opt.codeActionGlyph.length && blk.children.length)
        foreach (ci, ref const cell; blk.children[0].children)
            if (cell.span.end <= src.length
                && src[cell.span.start .. cell.span.end].strip == opt.codeActionHeader)
                actionCol = ci;

    auto cells = new SpanCell[][](blk.children.length);
    foreach (ri, ref const row; blk.children)
    {
        // `DVN6` twice, because a table has two levels a verdict can
        // land on and neither reaches `viewBlock`: a whole ROW added
        // or removed, and a CELL edited inside a row that survived.
        // Resolving only the cell loses the added row entirely — the
        // exact case a re-wrapped table with one new row produces.
        MdViewOptions rowOpt = decorated(opt, row.span.start);
        cells[ri] = new SpanCell[](row.children.length);
        foreach (ci, ref const cell; row.children)
        {
            TextSpan[] spans;
            // The row's verdict flows into its cells, so an added row
            // tints across; a cell's own verdict refines within it.
            const cellOpt = decorated(rowOpt, cell.span.start);
            TextStyle style = cellOpt.baseStyle;
            style.bold = ri == 0; // the header row
            inlinesToSpans(cell.inlines, src, style, cellOpt.proseSlot,
                spans, opt.theme.present ? &opt.theme : null,
                cellOpt.emph, opt.linkTable, &opt.glyphs);
            fillDiffTints(spans); // the cell path is not a prose row
            trimCellEdges(spans); // measured text sizes the track
            if (ri > 0 && ci == actionCol)
                spans = withCodeActions(spans, opt.codeActionGlyph);
            // The sort-rank badge (`DSS1`): chrome, not content —
            // no srcStart, so it neither selects nor copies.
            if (ri == 0 && ci < opt.tableExtras.headerBadges.length
                && opt.tableExtras.headerBadges[ci].length)
                spans ~= TextSpan(opt.tableExtras.headerBadges[ci],
                    Slot.info, noBreak: true);
            // Stub columns are chrome (`DSG5`): unkeyed — a drag
            // cannot anchor a grid selection there — and stripped of
            // source identity, so text-regime selection skips them
            // (`SEL2`) and copies never include them.
            const isStub = ci < opt.tableExtras.headerCols;
            if (isStub)
                foreach (ref sp; spans)
                {
                    sp.srcStart = size_t.max;
                    sp.srcEnd = size_t.max;
                }
            // An extras entry owns the column: the cell defers to
            // `TableProps.columnAligns` (which is how `decimal`
            // reaches the core's pad solver); otherwise markdown's
            // own `ColAlign` maps per cell as before.
            const overridden = ci < opt.tableExtras.columnAligns.length
                && opt.tableExtras.columnAligns[ci] != TextAlign.inherit;
            const a = ci < blk.aligns.length ? blk.aligns[ci]
                : ColAlign.none;
            cells[ri][ci] = SpanCell(spans,
                halign: overridden ? TextAlign.inherit
                    : a == ColAlign.right ? TextAlign.right
                    : a == ColAlign.center ? TextAlign.center
                    : TextAlign.left,
                // Source-anchored cell identity for interactive
                // backends; stub cells stay anonymous (`DSG5`).
                key: opt.tableKeyBase != 0 && !isStub
                    ? opt.tableKeyBase + cell.span.start : 0);
        }
    }

    // `TBL6`: the whole-table copy button in the top border,
    // mirroring the fence header's affordance (the component skips it
    // for too-narrow tables).
    const copied = opt.copiedTable == blk.span.start;
    TableProps props = {
        headerRows: 1,
        rowSeparators: opt.tableRowRules,
        headerCols: opt.tableExtras.headerCols,
        columnAligns: opt.tableExtras.columnAligns.dup,
    };
    if (opt.tableExtras.columnMaxWidth > 0)
    {
        auto caps = new size_t[](cols);
        caps[] = opt.tableExtras.columnMaxWidth;
        props.columnMaxWidths = caps;
    }
    if (opt.tableExtras.columnWidths.length)
    {
        // Pinned geometry (`DSN3`): both bounds from one array, so a
        // windowed table keeps exactly one width per column however
        // wide the rows it happens to be showing are.
        auto pinned = new size_t[](cols);
        auto capped = new size_t[](cols);
        const given = opt.tableExtras.columnWidths;
        foreach (i; 0 .. cols)
        {
            pinned[i] = i < given.length ? given[i] : 0;
            // A pinned column keeps its own cap; an unpinned one
            // keeps whatever the uniform cap said.
            capped[i] = pinned[i] != 0 ? pinned[i]
                : (props.columnMaxWidths.length > i
                    ? props.columnMaxWidths[i] : 0);
        }
        props.columnMinWidths = pinned;
        props.columnMaxWidths = capped;
    }

    // `TBL7`/`TBL8`: the overflow policy. The available box is
    // `maxWidth - indentCols` — the fence convention, so a nested
    // table respects its ancestors' left indentation. Wrap modes hand
    // the core a total-width cap; scroll and wrap-at additionally arm
    // the framed viewport (which engages only on real overflow).
    const boxW = opt.maxWidth > 0
        ? cast(int) opt.maxWidth - opt.indentCols : 0;
    const wrapAtW = wrapAtWidth(opt.tableOverflow);
    if (isWrap(opt.tableOverflow) && boxW > 0)
        props.maxWidth = boxW;
    else if (wrapAtW > 0)
        props.maxWidth = wrapAtW;
    TableViewportSpec vps;
    if (!isWrap(opt.tableOverflow))
    {
        const ts = tableScrollOf(opt, blk.span.start);
        const availW = wrapAtW > 0 && (boxW == 0 || wrapAtW < boxW)
            ? wrapAtW : boxW;
        vps = TableViewportSpec(
            availWidth: availW,
            maxLines: opt.tableMaxLines > 0 ? opt.tableMaxLines : 0,
            x: ts.x,
            fx: ts.fx,
            shiftKey: tableShiftKey(blk.span.start),
            fy: opt.tableExtras.virtualRows > 0 ? 0 : ts.fy,
            // `DSN4`: a windowed table was handed exactly the rows
            // its viewport shows, so the scroll already happened —
            // applying it again inside the table would skip past the
            // window's own head and run off its end.
            y: opt.tableExtras.virtualRows > 0 ? 0 : ts.y,
            virtualLines: opt.tableExtras.virtualRows,
            virtualOffset: opt.tableExtras.virtualRowOffset,
            hBarHitId: opt.tableHBarHits[blk.span.start],
            vBarHitId: opt.tableVBarHits[blk.span.start],
            hThumbFg: opt.hotTableHBar == blk.span.start
                ? opt.theme.accentBlue : opt.theme.codeFg,
            hasHThumbFg: opt.theme.present,
            vThumbFg: opt.hotTableVBar == blk.span.start
                ? opt.theme.accentBlue : opt.theme.codeFg,
            hasVThumbFg: opt.theme.present,
            pinHeader: opt.tableExtras.pinHeader,
            freezeTopRows: opt.tableExtras.freezeTopRows,
            freezeBottomRows: opt.tableExtras.freezeBottomRows,
            freezeLeftColumns: opt.tableExtras.freezeLeftColumns,
            freezeRightColumns: opt.tableExtras.freezeRightColumns);
    }
    TableWidgetStyle st = {
        hitId: opt.hitId,
        baseStyle: opt.baseStyle,
        cellSlot: opt.proseSlot,
        ruleFg: opt.theme.ruleFg,
        hasRuleFg: opt.theme.present,
        cutout: TableCutout(
            present: cast(bool) opt.tableCopyHits,
            hitId: opt.tableCopyHits[blk.span.start],
            icon: TextSpan(" " ~ (copied ? opt.glyphs.copiedIcon
                : opt.glyphs.copyIcon) ~ " ", Slot.gutter,
                opt.baseStyle, noBreak: true),
            fg: copied ? opt.theme.accentGreen : opt.theme.ruleFg,
            hasFg: opt.theme.present),
    };
    return buildTableWidgets(b, cells, props, st, vps).root;
}

private uint viewBlock(ref Builder b, ref const MdBlock blk, const(char)[] src,
    MdViewOptions opt, int listDepth = 0, int quoteDepth = 0)
{
    // `DVN6`: a decorated block hands its treatment to its whole subtree
    // through the options that already flow down it — an added or removed
    // block by taking over the prose slot (and, removed, the strike), a
    // changed one by arming the emphasis its words are marked with. No block
    // case below has to know a diff is being rendered.
    opt = decorated(opt, blk.span.start);

    if (opt.depthBudget <= 0) // recursion cap: degrade to the raw source slice
        return proseRow(b, [TextSpan(sliceOf(src, blk.span), opt.proseSlot,
            opt.baseStyle)], opt);

    final switch (blk.kind) with (MdBlockKind)
    {
        case document:
            return blocksColumn(b, blk.children, src, opt);

        case codeGroup:
            return viewCodeGroup(b, blk, src, opt);

        case tryBlock:
            return viewTryBlock(b, blk, src, opt);

        case heading:
        {
            TextSpan[] spans;
            TextStyle style = proseStyle(opt, title: blk.level <= 2);
            style.bold = true;
            if (opt.theme.present)
            {
                // Per-level icon + accent text + a subtle full-width band.
                const lvl = blk.level < 1 ? 1 : (blk.level > 6 ? 6 : blk.level);
                const accent = opt.theme.headingAccents[lvl - 1];
                spans ~= TextSpan(opt.glyphs.headingIcons[lvl - 1] ~ " ",
                    opt.proseSlot, iconStyle(style), fg: accent, hasFg: true, noBreak: true);
                inlinesToSpans(blk.inlines, src, style, opt.proseSlot, spans,
                    &opt.theme, opt.emph, opt.linkTable,
                    &opt.glyphs);
                foreach (ref s; spans[1 .. $])
                    if (!s.hasFg)
                    {
                        s.fg = accent;
                        s.hasFg = true;
                    }
                auto w = richWidget(spans, opt, leaderHang(spans[0]));
                w.stretch = true;
                w.paintBackground = true;
                w.bgOverride = mix(opt.theme.pageBg, accent, 0.12);
                w.hasBgOverride = true;
                return b.add(w);
            }
            inlinesToSpans(blk.inlines, src, style, Slot.chromeAccent, spans,
                null, opt.emph, opt.linkTable, &opt.glyphs);
            return proseRow(b, spans, opt);
        }

        case paragraph:
        {
            TextSpan[] spans;
            inlinesToSpans(blk.inlines, src, proseStyle(opt), opt.proseSlot, spans,
                opt.theme.present ? &opt.theme : null, opt.emph, opt.linkTable,
                &opt.glyphs);
            return proseRow(b, spans, opt);
        }

        case blockQuote:
        {
            MdViewOptions inner = opt;
            inner.depthBudget = opt.depthBudget - 1;
            inner.indentCols = opt.indentCols + 2; // the bar panel's padding
            // The card's RIGHT padding narrows the room too: `maxWidth` is
            // the content's right boundary, so a fence inside the card stops
            // at the card's edge instead of running to the document's.
            if (opt.maxWidth > 0)
                inner.maxWidth = opt.maxWidth - 1;

            Callout co;
            if (opt.theme.present && detectCallout(blk, src, opt, co))
                return calloutPanel(b, blk, src, inner, co, listDepth, quoteDepth);

            const body_ = blocksColumn(b, blk.children, src, inner,
                listDepth, quoteDepth + 1);
            // The same card treatment as a callout: a heavy bar (its color
            // cycling by nesting depth) over a bar-tinted panel, the tint
            // deepening with each level so nesting reads at a glance.
            Widget w = Widget(kind: WidgetKind.panel, children: [body_],
                padding: Insets(0, 1, 0, 2), hitId: opt.hitId,
                slot: Slot.surface, paintBackground: true, stretch: true,
                decoration: Decoration(borderWidth: Insets(0, 0, 0, 2),
                    borderStyle: BorderStyle.solid, borderSlot: Slot.border));
            if (opt.theme.present)
            {
                const bar = opt.theme.quoteBars[quoteDepth % 4];
                w.borderOverride = bar;
                w.hasBorderOverride = true;
                w.bgOverride = mix(opt.theme.pageBg, bar,
                    0.06f + 0.04f * quoteDepth);
                w.hasBgOverride = true;
            }
            return b.add(w);
        }

        case list:
        {
            import std.conv : text;

            auto rows = new uint[](0);
            int ord = 1;
            foreach (ref const item; blk.children)
            {
                if (item.kind != MdBlockKind.listItem)
                    continue;
                // Leader: a checkbox (green when checked), an ordinal, or a
                // depth-cycled bullet.
                TextSpan leader;
                if (item.checkbox == 1)
                    leader = TextSpan(opt.glyphs.checkedBox, Slot.gutter,
                        opt.baseStyle, noBreak: true,
                        fg: opt.theme.accentGreen, hasFg: opt.theme.present);
                else if (item.checkbox == 0)
                    leader = TextSpan(opt.glyphs.uncheckedBox, Slot.gutter,
                        opt.baseStyle, noBreak: true);
                else if (blk.ordered)
                    leader = TextSpan(text(ord, ". "), Slot.gutter,
                        opt.baseStyle, noBreak: true);
                else
                    leader = TextSpan(opt.glyphs.bullets[listDepth % 4] ~ " ",
                        Slot.gutter, opt.baseStyle, noBreak: true);
                ++ord;

                TextSpan[] spans = [leader];
                const inls = item.inlines.length ? item.inlines
                    : (item.children.length ? item.children[0].inlines : null);
                inlinesToSpans(inls, src, proseStyle(opt), opt.proseSlot, spans,
                    opt.theme.present ? &opt.theme : null, opt.emph,
                    opt.linkTable, &opt.glyphs);
                const lead = leaderHang(leader);
                rows ~= proseRow(b, spans, opt, lead);
                // Nested blocks (a sub-list, a nested paragraph) after the
                // first, indented by the item's leader width so depth reads
                // as the sum of ancestor leaders — 2 cells under "● ", 3
                // under "1. " — exactly where the item's own text starts.
                bool first = true;
                foreach (ref const c; item.children)
                {
                    if (c.kind == MdBlockKind.paragraph && first)
                    {
                        first = false;
                        continue;
                    }
                    MdViewOptions childOpt = opt;
                    childOpt.indentCols = opt.indentCols + lead;
                    const child = viewBlock(b, c, src, childOpt, listDepth + 1,
                        quoteDepth);
                    rows ~= b.add(Widget(kind: WidgetKind.panel,
                        children: [child], padding: Insets(0, 0, 0, lead)));
                }
            }
            return b.container(WidgetKind.column, rows);
        }

        case codeFence:
            return viewCodeFence(b, blk, src, opt);

        case thematicBreak:
        {
            // A full-width rule: a stretch box with a bottom border.
            Widget w = Widget(kind: WidgetKind.box, stretch: true,
                height: SizeSpec.fixed(1), hitId: opt.hitId,
                decoration: Decoration(borderWidth: Insets(0, 0, 1, 0),
                    borderStyle: BorderStyle.solid, borderSlot: Slot.border));
            if (opt.theme.present)
            {
                w.borderOverride = opt.theme.ruleFg;
                w.hasBorderOverride = true;
            }
            return b.add(w);
        }

        case table:
            return viewTable(b, blk, src, opt);

        case listItem, tableRow, tableCell:
            // Handled by their parents; standalone appearance degrades.
            return blocksColumn(b, blk.children, src, opt, listDepth, quoteDepth);

        case htmlBlock:
            return proseRow(b, [TextSpan(sliceOf(src, blk.span), Slot.muted,
                opt.baseStyle)], opt);
    }
}

/// The scroll armed for the fence whose body starts at `bodyStart`
/// (scroll mode), else zero offsets.
private FenceScroll fenceScrollOf(in MdViewOptions opt, size_t bodyStart)
    @safe pure nothrow @nogc
{
    foreach (ref const fs; opt.fenceScrolls)
        if (fs.bodyStart == bodyStart)
            return fs;
    return FenceScroll(bodyStart, 0, 0);
}

/// ditto, for a table (keyed by the table's `span.start`).
private TableScroll tableScrollOf(in MdViewOptions opt, size_t tableStart)
    @safe pure nothrow @nogc
{
    foreach (ref const ts; opt.tableScrolls)
        if (ts.tableStart == tableStart)
            return ts;
    return TableScroll(tableStart, 0, 0);
}

// A table cell's text, edge-trimmed: `| cell |` sources collapse to one
// leading/trailing space, which would widen the measured track and skew
// right/center alignment inside it. Collapsing guarantees at most one
// space per edge; the source identity of a trimmed span follows the text.
private void trimCellEdges(ref TextSpan[] spans) @safe
{
    while (spans.length && spans[0].text.length
        && spans[0].text[0] == ' ')
    {
        spans[0].text = spans[0].text[1 .. $];
        if (spans[0].srcStart != size_t.max)
            ++spans[0].srcStart;
        if (spans[0].text.length)
            break;
        spans = spans[1 .. $];
    }
    while (spans.length && spans[$ - 1].text.length
        && spans[$ - 1].text[$ - 1] == ' ')
    {
        spans[$ - 1].text = spans[$ - 1].text[0 .. $ - 1];
        if (spans[$ - 1].srcEnd != size_t.max && spans[$ - 1].srcEnd > 0)
            --spans[$ - 1].srcEnd;
        if (spans[$ - 1].text.length)
            break;
        spans = spans[0 .. $ - 1];
    }
}

// One wrapping rich run with the view's width maximum (LAY10). `hang` > 0
// indents wrapped continuations (a leader's width — bullet, heading icon,
// callout icon — so they align under the text, not under the marker).
private Widget richWidget(TextSpan[] spans, MdViewOptions opt, int hang = 0)
{
    if (!spans.length)
        spans = [TextSpan(" ", opt.proseSlot, opt.baseStyle)];
    Widget w = Widget(kind: WidgetKind.rich, spans: spans, hitId: opt.hitId,
        slot: opt.proseSlot, wrap: TextWrap.greedy, textStyle: opt.baseStyle,
        hangIndent: hang);
    if (opt.maxWidth > 0)
        w.width.max = opt.maxWidth;
    return w;
}

/// ditto
/// The slot for a fence body row covering `[start, end)`: the changed-line
/// tint when `DVN6` marked it, the plain code slot otherwise.
private Slot lineTouched(in MdViewOptions opt, size_t start, size_t end) @safe
{
    foreach (r; opt.diffEmphasis.spans)
        if (r.start < end && r.end > start)
            return opt.diffEmphasis.slot;
    return Slot.code;
}

/// `opt` with any verdict for the block starting at `spanStart` applied.
///
/// Added and removed take over the prose slot so every span the subtree emits
/// is tinted, and removed also strikes the base style: a deletion should read
/// as struck-out prose, not as a red paragraph the reviewer might mistake for
/// current text. Changed arms the word ranges instead, leaving the block
/// itself untinted — the words carry the answer.
private MdViewOptions decorated(MdViewOptions opt, size_t spanStart) @safe
{
    if (opt.diffBlocks.length == 0)
        return opt;

    size_t lo, hi = opt.diffBlocks.length;
    while (lo < hi)
    {
        const mid = lo + (hi - lo) / 2;
        if (opt.diffBlocks[mid].spanStart < spanStart)
            lo = mid + 1;
        else
            hi = mid;
    }
    if (lo >= opt.diffBlocks.length
        || opt.diffBlocks[lo].spanStart != spanStart)
        return opt;

    const d = opt.diffBlocks[lo];
    final switch (d.status) with (MdDiffStatus)
    {
        case unchanged:
            break;
        case added:
            opt.proseSlot = Slot.diffAdded;
            break;
        case removed:
            opt.proseSlot = Slot.diffRemoved;
            opt.baseStyle.strikethrough = true;
            break;
        case changed:
            opt.diffEmphasis = MdEmphasis(d.emphasis, Slot.diffEmphAdded);
            break;
    }
    return opt;
}

private uint proseRow(ref Builder b, TextSpan[] spans, MdViewOptions opt,
    int hang = 0)
{
    fillDiffTints(spans);
    return b.add(richWidget(spans, opt, hang));
}

/// A slot alone does not tint a span — a span's background is gated by
/// `paintBackground`, so that an inline-`code` pill is the only thing that
/// fills by default. `DVN6`'s tints are exactly the other case that should,
/// and this is the single funnel every prose row passes through.
private void fillDiffTints(TextSpan[] spans) @safe
{
    foreach (ref sp; spans)
        if (sp.slot == Slot.diffAdded || sp.slot == Slot.diffRemoved
            || sp.slot == Slot.diffEmphAdded || sp.slot == Slot.diffEmphRemoved)
            sp.paintBackground = true;
}

// The hang for a leader span: its own column width.
private int leaderHang(in TextSpan leader) @safe
{
    import sparkles.base.text.grapheme : visibleWidth;

    return cast(int) visibleWidth(leader.text);
}

// The style prose takes: the base, in `proseRole` when one is set — a
// heading at the title step when `title`, else the body.
private TextStyle proseStyle(in MdViewOptions opt, bool title = false) @safe
{
    import sparkles.ui.style : TypeStep;

    TextStyle s = opt.baseStyle;
    if (opt.proseRole != FontRole.inherit)
    {
        s.fontRole = opt.proseRole;
        s.typeStep = title ? TypeStep.title : TypeStep.body;
    }
    return s;
}

// An icon beside text in `style`: from the cell font, whose space keeps it off
// the text, where the text is in a face of its own.
private TextStyle iconStyle(TextStyle style) @safe pure nothrow @nogc
{
    if (style.fontRole == FontRole.body)
        style.fontRole = FontRole.code;
    return style;
}

private TextStyle codeStyle(MdViewOptions opt)
{
    TextStyle s = opt.baseStyle;
    s.fontRole = FontRole.code;
    return s;
}

/**
Inline markdown → styled spans, threading style through
emphasis/strong/strikethrough/link and slicing leaves from `src`. Inline
`code` is an unbreakable pill span. $(B The) inline mapper — the twoslash
popup and the document view share it, which is what "JSDoc renders through
the same markdown view" means concretely.

With `glyphs`, a link leads with its destination's icon (`MDP8`) and an
image renders as its glyph, its alt text and its destination (`MDP9`).
Without them (the twoslash popup) both show their text alone.
*/
void inlinesToSpans(in MdInline[] inls, const(char)[] src, TextStyle base,
    Slot slot, ref TextSpan[] spans, scope const(MdViewTheme)* vt = null,
    scope const(MdEmphasis)* em = null, scope MdLinkTable* links = null,
    scope const(MdViewGlyphs)* glyphs = null)
{
    import sparkles.base.text.wrap_plan : ProvenanceKind;

    foreach (ref const inl; inls)
        final switch (inl.kind) with (MdInlineKind)
        {
            case text:
                pushProse(sliceOf(src, inl.span), base, slot, spans,
                    inl.span.start, em);
                break;
            case reference:
                // One mark on the page however it is written, so a selection
                // that reaches it copies all of it.
                spans ~= TextSpan(inl.text, em !is null && covers(em.spans, inl.span.start) ? em.slot : slot, base,
                    srcStart: inl.span.start, srcEnd: inl.span.end, sourceRelation: ProvenanceKind.replacement);
                break;
            case strong:
            {
                auto s = base;
                s.bold = true;
                inlinesToSpans(inl.children, src, s, slot, spans, vt, em, links,
                    glyphs);
                break;
            }
            case emphasis:
            {
                auto s = base;
                s.italic = true;
                inlinesToSpans(inl.children, src, s, slot, spans, vt, em, links,
                    glyphs);
                break;
            }
            case strikethrough:
            {
                auto s = base;
                s.strikethrough = true;
                inlinesToSpans(inl.children, src, s, slot, spans, vt, em, links,
                    glyphs);
                break;
            }
            case codeSpan:
            {
                auto s = base;
                // Code beside interface-face prose is data at its size (`uiMono`).
                s.fontRole = base.fontRole == FontRole.ui ? FontRole.uiMono : FontRole.code;
                const raw = sliceOf(src, inl.span);
                if (raw.length)
                {
                    import std.algorithm.searching : canFind;
                    const bool hasNl = raw.canFind('\n') || raw.canFind('\r');
                    const(char)[] t;
                    if (hasNl)
                    {
                        char[] norm = new char[](raw.length);
                        size_t len = 0;
                        size_t i = 0;
                        while (i < raw.length)
                        {
                            if (raw[i] == '\r' && i + 1 < raw.length && raw[i + 1] == '\n')
                            {
                                norm[len++] = ' ';
                                i += 2;
                            }
                            else if (raw[i] == '\n' || raw[i] == '\r')
                            {
                                norm[len++] = ' ';
                                ++i;
                            }
                            else
                            {
                                norm[len++] = raw[i];
                                ++i;
                            }
                        }
                        t = norm[0 .. len];
                    }
                    else
                        t = raw;

                    // CommonMark 6.3: If the resulting string begins and ends
                    // with a space, but does not consist entirely of spaces, a
                    // single leading and trailing space are removed.
                    if (t.length >= 2 && t[0] == ' ' && t[$ - 1] == ' ')
                    {
                        bool allSpaces = true;
                        foreach (char c; t)
                            if (c != ' ') { allSpaces = false; break; }
                        if (!allSpaces)
                            t = t[1 .. $ - 1];
                    }

                    const bool hasSpace = t.canFind(' ');
                    spans ~= TextSpan(t, Slot.chip, s,
                        paintBackground: true, noBreak: !hasSpace,
                        fg: vt !is null ? vt.codeFg : RgbColor.init,
                        hasFg: vt !is null,
                        srcStart: inl.span.start, srcEnd: inl.span.end);
                }
                break;
            }
            case link:
            {
                // `MDP8`: the destination's icon first, outside the label —
                // not underlined, not clickable, no source identity.
                if (glyphs !is null)
                    spans ~= TextSpan(glyphs.linkIcon(inl.linkDest) ~ " ",
                        Slot.info, iconStyle(base),
                        fg: vt !is null ? vt.linkFg : RgbColor.init,
                        hasFg: vt !is null);
                auto s = base;
                s.underline = UnderlineStyle.single;
                const before = spans.length;
                inlinesToSpans(inl.children, src, s, Slot.info, spans, vt, em, links,
                    glyphs);
                if (vt !is null)
                    foreach (ref sp; spans[before .. $])
                        if (!sp.hasFg)
                        {
                            sp.fg = vt.linkFg;
                            sp.hasFg = true;
                        }
                // The terminal hyperlink covers the LABEL only: the title that
                // follows annotates the link rather than being part of it, so
                // it must not become clickable text.
                if (links !is null)
                {
                    const id = links.intern(inl.linkDest);
                    foreach (ref sp; spans[before .. $])
                        sp.linkId = id;
                }
                pushLinkTitle(inl.linkTitle, base, spans, vt);
                break;
            }
            case image:
                // `MDP9`: a terminal or a text view cannot show the picture,
                // so it shows what it is: the glyph, the alt text, and where
                // the image lives.
                if (glyphs !is null)
                    spans ~= TextSpan(glyphs.imageIcon ~ " ", slot, base,
                        fg: vt !is null ? vt.linkFg : RgbColor.init,
                        hasFg: vt !is null);
                inlinesToSpans(inl.children, src, base, slot, spans, vt, em, links,
                    glyphs);
                if (glyphs !is null && inl.linkDest.length)
                    pushImageDest(inl.linkDest, base, spans, vt);
                pushLinkTitle(inl.linkTitle, base, spans, vt);
                break;
            case lineBreak:
                spans ~= TextSpan("\n", slot, base); // hard break
                break;
        }
}

/**
A link/image title as a trailing ` (title)` annotation, or nothing when there
is none.

Deliberately NOT underlined and not in the link color: a title annotates the
link, it is not part of it. It renders in the muted `quoteFg` role this view
already uses for secondary text, so it needs no new theme role or glyph, and
it is ordinary wrappable prose so it degrades at narrow widths like any other.

It carries no source identity (`srcStart` stays unset): the parentheses and
spacing are synthetic, and the title bytes may come from a reference
definition somewhere else entirely in the document. Leaving it out of the
identity channel keeps it from widening a link's hover range, joining a
selection, or reaching `DocRow.sourceText`.
*/
/// An image's destination as a trailing ` → dest`, muted like a link title
/// and, like it, outside the source identity: the arrow is synthetic and the
/// destination may come from a reference definition elsewhere.
private void pushImageDest(const(char)[] dest, TextStyle base,
    ref TextSpan[] spans, scope const(MdViewTheme)* vt)
{
    auto s = base;
    s.underline = UnderlineStyle.none;
    s.bold = false;
    spans ~= TextSpan(" → ", Slot.inherit, s,
        fg: vt !is null ? vt.quoteFg : RgbColor.init, hasFg: vt !is null);
    spans ~= TextSpan(dest, Slot.inherit, s,
        fg: vt !is null ? vt.quoteFg : RgbColor.init, hasFg: vt !is null);
}

private void pushLinkTitle(const(char)[] title, TextStyle base,
    ref TextSpan[] spans, scope const(MdViewTheme)* vt)
{
    if (title.length == 0)
        return;
    auto s = base;
    s.underline = UnderlineStyle.none;
    s.bold = false;
    s.italic = true;
    spans ~= TextSpan(" (", Slot.inherit, s,
        fg: vt !is null ? vt.quoteFg : RgbColor.init, hasFg: vt !is null);
    spans ~= TextSpan(title, Slot.inherit, s,
        fg: vt !is null ? vt.quoteFg : RgbColor.init, hasFg: vt !is null);
    spans ~= TextSpan(")", Slot.inherit, s,
        fg: vt !is null ? vt.quoteFg : RgbColor.init, hasFg: vt !is null);
}

/// Prose text as one styled span: whitespace runs (markdown soft wraps, tabs,
/// newlines) collapse to single spaces, edges included — the line breaker then
/// owns every breaking decision. `srcStart` (when given) stamps the source
/// identity the normalized text came from.
void pushProse(const(char)[] text, TextStyle style, Slot slot,
    ref TextSpan[] spans, size_t srcStart = size_t.max,
    scope const(MdEmphasis)* em = null)
{
    import sparkles.base.text.wrap_plan : ProvenanceKind;
    if (!text.length)
        return;
    // `DVN6`: emphasis is decided HERE because this is the one place that
    // still knows both the source offset and the output offset. Whitespace
    // collapsing makes them diverge, so a post-pass over the finished spans
    // could not place a boundary correctly.
    const sourced = srcStart != size_t.max;
    const marking = em !is null && em.spans.length != 0 && sourced;
    char[] norm; // freshly allocated for each span, never mutated after
    norm.reserve(text.length);
    size_t from; // where in `text` it starts
    bool emphasized;

    void flush(size_t end)
    {
        if (norm.length)
            spans ~= TextSpan(norm, emphasized ? em.slot : slot, style,
                srcStart: sourced ? srcStart + from : size_t.max,
                srcEnd: sourced ? srcStart + end : 0,
                sourceRelation: norm == text[from .. end] ? ProvenanceKind.original : ProvenanceKind.replacement);
        norm = null;
        from = end;
    }

    // White space that is one space already is text like any other. The space
    // shown for any other run is a span of its own, so that a letter's span is
    // always a slice of the source and says where each letter is written.
    void space(size_t start, size_t end, bool marked)
    {
        const plain = end - start == 1 && text[start] == ' ';
        if (sourced && (!plain || marked != emphasized))
            flush(start);
        emphasized = marked;
        norm ~= ' ';
        if (sourced && !plain)
            flush(end);
    }

    for (size_t i; i < text.length;)
    {
        size_t end = i;
        bool marked;
        while (end < text.length && (text[end] == ' ' || text[end] == '\t' || text[end] == '\n'))
        {
            marked = marked || marking && covers(em.spans, srcStart + end);
            ++end;
        }
        if (end > i)
        {
            space(i, end, marked);
            i = end;
            continue;
        }
        const now = marking && covers(em.spans, srcStart + i);
        if (now != emphasized)
        {
            flush(i);
            emphasized = now;
        }
        norm ~= text[i++];
    }
    flush(text.length);
}

/// Is `offset` inside any of the (sorted, non-overlapping) ranges?
private bool covers(scope const(Span)[] ranges, size_t offset) @safe pure nothrow @nogc
{
    foreach (r; ranges)
    {
        if (offset < r.start)
            return false; // sorted: nothing later can contain it
        if (offset < r.end)
            return true;
    }
    return false;
}

// ── Callouts (GitHub admonitions) ───────────────────────────────────────────

private struct Callout
{
    string icon;
    RgbColor accent;
    string title;
    size_t markerLen; /// bytes of `[!TYPE]` (incl. leading ws) to strip
}

// Recognize `> [!NOTE]` (and TIP/IMPORTANT/WARNING/CAUTION) on the quote's
// first paragraph. Detection reads the paragraph's RAW SOURCE — `[!NOTE]`
// parses as a *shortcut link*, not text, so the inline tree can't be trusted.
private bool detectCallout(ref const MdBlock b, const(char)[] src,
    MdViewOptions opt, out Callout co)
{
    Span paraSpan;
    bool found;
    foreach (ref const c; b.children)
        if (c.kind == MdBlockKind.paragraph)
        {
            paraSpan = c.span;
            found = true;
            break;
        }
    if (!found)
        return false;

    const txt = sliceOf(src, paraSpan);
    size_t i;
    while (i < txt.length && (txt[i] == ' ' || txt[i] == '\t'))
        ++i;
    if (i + 2 >= txt.length || txt[i] != '[' || txt[i + 1] != '!')
        return false;
    const s = i + 2;
    size_t e = s;
    while (e < txt.length && txt[e] != ']')
        ++e;
    if (e >= txt.length)
        return false;
    switch (upperAscii(txt[s .. e]))
    {
        case "NOTE":
            co = Callout(opt.glyphs.noteIcon, opt.theme.accentBlue, "Note");
            break;
        case "TIP":
            co = Callout(opt.glyphs.tipIcon, opt.theme.accentGreen, "Tip");
            break;
        case "IMPORTANT":
            co = Callout(opt.glyphs.importantIcon, opt.theme.accentPurple,
                "Important");
            break;
        case "WARNING":
            co = Callout(opt.glyphs.warningIcon, opt.theme.accentYellow,
                "Warning");
            break;
        case "CAUTION":
            co = Callout(opt.glyphs.cautionIcon, opt.theme.accentRed, "Caution");
            break;
        default:
            return false;
    }
    co.markerLen = e + 1; // through the closing `]` (incl. leading ws)
    return true;
}

// A titled, iconed admonition: accent bar + icon + Title, then the quoted
// body with the `[!TYPE]` marker dropped from its first paragraph.
private uint calloutPanel(ref Builder b, ref const MdBlock blk,
    const(char)[] src, MdViewOptions opt, Callout co,
    int listDepth, int quoteDepth)
{
    TextStyle bold = opt.baseStyle;
    bold.bold = true;
    auto title = richWidget([
        TextSpan(co.icon ~ " ", opt.proseSlot, bold, fg: co.accent, hasFg: true,
            noBreak: true),
        TextSpan(co.title, opt.proseSlot, bold, fg: co.accent, hasFg: true),
    ], opt);
    auto rows = [b.add(title)];

    bool firstPara = true;
    foreach (ref const c; blk.children)
    {
        if (c.kind == MdBlockKind.paragraph && firstPara)
        {
            firstPara = false;
            TextSpan[] spans;
            inlinesToSpans(trimLeadingBytes(c.inlines,
                    c.span.start + co.markerLen), src,
                opt.baseStyle, opt.proseSlot, spans,
                opt.theme.present ? &opt.theme : null, opt.emph,
                opt.linkTable);
            if (spans.length)
                rows ~= proseRow(b, spans, opt);
            continue;
        }
        rows ~= viewBlock(b, c, src, opt, listDepth, quoteDepth + 1);
    }
    // The title sits tight on the first body block (the old chrome — a
    // callout reads as one unit); further blocks keep the blank-line gap.
    if (rows.length > 1)
        rows = [b.container(WidgetKind.column, rows[0 .. 2])] ~ rows[2 .. $];
    const body_ = b.container(WidgetKind.column, rows, gap: 1);
    // The heavy accent bar (`┃` on cells, a thick stroke on the GPU) over an
    // accent-tinted panel; nesting deepens the tint, so a callout inside a
    // callout reads as a nested card, not a flat continuation.
    Widget panel = Widget(kind: WidgetKind.panel, children: [body_],
        padding: Insets(0, 1, 0, 2), hitId: opt.hitId,
        slot: Slot.surface, paintBackground: true, stretch: true,
        decoration: Decoration(borderWidth: Insets(0, 0, 0, 2),
            borderStyle: BorderStyle.solid, borderSlot: Slot.border),
        borderOverride: co.accent, hasBorderOverride: true);
    if (opt.theme.present)
    {
        panel.bgOverride = mix(opt.theme.pageBg, co.accent,
            0.06f + 0.04f * quoteDepth);
        panel.hasBgOverride = true;
    }
    return b.add(panel);
}

// Drop any inline fully within `[0, cutoff)` (absolute source offset) —
// removes the `[!TYPE]` marker (which parses as a leading link).
private const(MdInline)[] trimLeadingBytes(in MdInline[] inlines, size_t cutoff)
{
    const(MdInline)[] kept;
    foreach (ref const inl; inlines)
        if (inl.span.end > cutoff)
            kept ~= inl;
    return kept;
}

private string upperAscii(const(char)[] s) pure nothrow
{
    auto r = new char[](s.length);
    foreach (i, c; s)
        r[i] = c >= 'a' && c <= 'z' ? cast(char)(c - 32) : c;
    return () @trusted { return cast(string) r; }();
}

/// A devicon glyph for a fenced-code language, else a generic code glyph;
/// empty when the fence has no language. (Glyph data — the theme's channel.)
string langIcon(const(char)[] lang) @safe pure nothrow @nogc
{
    switch (lang)
    {
        case "python": return "\U0000E606";
        case "rust": return "\U0000E7A8";
        case "javascript", "typescript", "jsx", "tsx": return "\U0000E781";
        case "bash", "shell", "sh", "zsh", "fish": return "\U0000E795";
        case "nix": return "\U000F1105";
        case "json": return "\U0000E60B";
        case "markdown", "md": return "\U0000E609";
        case "c", "cpp", "c++": return "\U0000E61E";
        case "html": return "\U0000E736";
        case "css": return "\U0000E749";
        case "go": return "\U0000E627";
        case "d": return "\U0000E7AF";
        case "glsl": return "\U0000E6A2";
        case "": return "";
        default: return genericCodeIcon;
    }
}

/// The fallback glyph for a language without its own devicon. A $(B specific)
/// icon replaces the language name outright (the glyph is the recognizable
/// form); this one carries no information, so the name stays beside it.
enum genericCodeIcon = "\U0000F121"; //

/// The header/tab text for a fence language: the devicon alone when it is
/// specific, `icon name` when only the generic glyph exists, `code` when the
/// fence has no language at all.
private string langTitle(const(char)[] lang) @safe pure nothrow
{
    const icon = langIcon(lang);
    if (icon.length && icon != genericCodeIcon)
        return icon;
    if (!lang.length)
        return "code";
    return icon.length ? icon ~ " " ~ lang.idup : lang.idup;
}

private const(char)[] sliceOf(const(char)[] src, Span s) pure nothrow @nogc
    => s.start <= s.end && s.end <= src.length ? src[s.start .. s.end] : null;

/**
A `fenceRenderer` backed by the injection-aware highlighter — the real nested
pipeline (`XFM3`): the fence body highlights in its info language (unknown or
unbundled → one plain span), colors resolved from `theme` with `pageFg` for
unstyled text. Spans carry $(B resolved) colors — the theme's syntax channel
bypasses the slot vocabulary, exactly the split the unified theme makes.

`cache` and `theme` are borrowed; the returned delegate must not outlive them.
*/
TextSpan[][] delegate(const(char)[], const(char)[]) @safe highlightedFenceRenderer(
    TsConfigCache* cache, const(ResolvedTheme)* theme, RgbColor pageFg)
{
    return delegate TextSpan[][] (const(char)[] lang, const(char)[] body_) @trusted {
        import sparkles.base.buffer : SharedBuffer;

        SharedBuffer!HighlightEvent ev;
        if (highlightInjected(*cache, canonicalLanguage(lang), body_, ev).hasError)
            ev ~= HighlightEvent.sourceSpan(0, body_.length);

        TextSpan[][] lines;
        foreach (ls; byStyledLine(body_, ev[]))
        {
            while (lines.length <= ls.line)
                lines ~= new TextSpan[](0); // empty lines advance the counter
            const spec = (*theme)[ls.span.label];
            lines[ls.line] ~= TextSpan(
                body_[ls.span.start .. ls.span.end], Slot.code,
                TextStyle.init, fg: toRgb(spec.fg, pageFg), hasFg: true,
                srcStart: ls.span.start, srcEnd: ls.span.end); // body-relative
        }
        return lines;
    };
}

// ---------------------------------------------------------------------------
// Tests (hand-built models — no grammar bundle needed)
// ---------------------------------------------------------------------------

version (unittest)
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.base.term_style : TextAttr;
    import sparkles.ui.canvas : OpKind, RecordingCanvas;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.interp.immediate : paint;
    import sparkles.ui.hit_ids : HitKey, HitRegistry;
    import sparkles.ui.layout : layout;
    import sparkles.ui.style : defaultTwoslashPalette;

    private RecordingCanvas renderDoc(const MdDoc doc, MdViewOptions opt = MdViewOptions.init) @safe
    {
        auto tree = viewMarkdown(doc, opt);
        auto ops = buildDisplayList(tree, layout(tree), defaultTwoslashPalette(),
            RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0x1e, 0x1e, 0x1e));
        RecordingCanvas c;
        paint(c, ops);
        return c;
    }
}

@("md.render_widgets.headingParagraphQuote")
@safe unittest
{
    // "# Title\n\nbody **bold**\n\n> quoted"
    const src = "Title body bold quoted";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.heading, level: 1, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 5))]),
        MdBlock(kind: MdBlockKind.paragraph, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(6, 11)),
            MdInline(kind: MdInlineKind.strong, span: Span(11, 15), children: [
                MdInline(kind: MdInlineKind.text, span: Span(11, 15))]),
        ]),
        MdBlock(kind: MdBlockKind.blockQuote, children: [
            MdBlock(kind: MdBlockKind.paragraph, inlines: [
                MdInline(kind: MdInlineKind.text, span: Span(16, 22))]),
        ]),
    ]), src);

    auto c = renderDoc(doc);
    bool sawTitle, sawBold, sawQuoteBar, sawQuoted;
    foreach (ref op; c.ops)
    {
        if (op.kind == OpKind.textRun && op.text == "Title")
            sawTitle = (op.visual.styleBits & TextAttr.bold.bits) != 0;
        if (op.kind == OpKind.textRun && op.text == "bold"
            && (op.visual.styleBits & TextAttr.bold.bits))
            sawBold = true;
        if (op.kind == OpKind.fillRect && op.visual.border.any
            && op.visual.border.width == Insets(0, 0, 0, 2)) // the heavy bar
            sawQuoteBar = true;
        if (op.kind == OpKind.textRun && op.text == "quoted")
            sawQuoted = true;
    }
    assert(sawTitle && sawBold && sawQuoteBar && sawQuoted);
}


@("md.render_widgets.proseRoleSetsTheProseFace")
@safe unittest
{
    // "# Title\n\nbody `code`": with a prose role the heading and the body
    // read in it; the code span keeps the cell font.
    const src = "Title body code";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.heading, level: 1, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 5))]),
        MdBlock(kind: MdBlockKind.paragraph, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(6, 11)),
            MdInline(kind: MdInlineKind.codeSpan, span: Span(11, 15)),
        ]),
    ]), src);
    MdViewOptions opt;
    opt.proseRole = FontRole.ui;
    auto c = renderDoc(doc, opt);
    FontRole title, body, code;
    foreach (ref op; c.ops)
        if (op.kind == OpKind.textRun)
        {
            if (op.text == "Title") title = op.visual.fontRole;
            if (op.text.strip == "body") body = op.visual.fontRole;
            if (op.text == "code") code = op.visual.fontRole;
        }
    assert(title == FontRole.ui && body == FontRole.ui, "prose in the prose face");
    assert(code == FontRole.uiMono, "a code span stays monospace, at the prose's size");
}
/// FXT2: a try block's input fence shows ▶ as a hit target when the host
/// offers its runner, and not otherwise; the host's result goes under it.
@("md.render_widgets.tryBlock")
@safe unittest
{
    import std.algorithm.searching : canFind;

    // ::: try fileset / ```fileset\na\n``` / ```tree\nb\n``` / :::
    const src = "```fileset\na\n```\n```tree\nb\n```";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.tryBlock, infoLang: "fileset", span: Span(0, src.length), children: [
            MdBlock(kind: MdBlockKind.codeFence, infoLang: "fileset", span: Span(0, 16), codeBody: Span(11, 13)),
            MdBlock(kind: MdBlockKind.codeFence, infoLang: "tree", span: Span(17, src.length),
                codeBody: Span(25, 27)),
        ]),
    ]), src);

    bool showsTry(MdViewOptions opt)
    {
        auto b = Builder();
        const tree = b.finish(viewMarkdownInto(b, doc, opt));
        foreach (ref n; tree.nodes)
            foreach (ref s; n.spans)
                if (s.text.canFind("▶"))
                    return n.hitId == opt.tryHits[11];
        return false;
    }

    HitRegistry hits;
    hits.beginFrame();
    MdViewOptions opt;
    opt.tryHits = hits.block(HitKey("md.try"), src.length + 1);
    assert(!showsTry(opt), "no runner offered: no ▶");
    opt.tryRunners = ["fileset"];
    assert(showsTry(opt));
    opt.tryRunners = ["d"];
    assert(!showsTry(opt), "another runner's block");

    opt.tryRunners = ["fileset"];
    size_t asked;
    opt.tryResult = (ref Builder b, size_t at) @safe {
        asked = at;
        return b.add(Widget(kind: WidgetKind.text, text: "RESULT"));
    };
    auto c = renderDoc(doc, opt);
    bool result, expected;
    foreach (ref op; c.ops)
        if (op.kind == OpKind.textRun)
        {
            result |= op.text == "RESULT";
            expected |= op.text == "expected";
        }
    assert(asked == 11 && result && expected);
}

@("md.render_widgets.codeGroup.tabSwitchKeepsHeight")
@safe unittest
{
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.layout : layout;

    // A 1-line and a 3-line fence in one group.
    const src = "```d\nA\n```\n```d\nB1\nB2\nB3\n```";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.codeGroup, span: Span(0, src.length),
            children: [
                MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
                    span: Span(0, 10), codeBody: Span(5, 7)),
                MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
                    span: Span(11, 28), codeBody: Span(16, 25)),
            ]),
    ]), src);

    int heightFor(size_t active) @safe
    {
        MdViewOptions opt = {codeLineNumbers: true,
            activeCodeTabs: [active]};
        auto tree = viewMarkdown(doc, opt);
        auto frames = layout(tree, Constraints(maxW: 40));
        return frames[tree.root].rect.height;
    }
    // MDP22 height stability: the group is as tall as its tallest member,
    // whichever tab shows.
    assert(heightFor(5) == heightFor(16), "tab switch reflowed the group");

    // The short fence's gutter finishes at its REAL line count: exactly
    // one numbered row; the padding rows are blank and unnumbered.
    MdViewOptions opt = {codeLineNumbers: true, activeCodeTabs: [5UL]};
    auto tree = viewMarkdown(doc, opt);
    int ones, others;
    foreach (ref const n; tree.nodes)
        foreach (ref const s; n.spans)
        {
            if (s.text == "1 ")
                ++ones;
            if (s.text == "2 " || s.text == "3 ")
                ++others;
        }
    assert(ones == 1 && others == 0);
}

@("md.render_widgets.codeOverflow.scrollViewportAndWrap")
@safe unittest
{
    import sparkles.ui.wrap : TextWrap;

    // One fence line, wider than any panel this test lays out.
    const src = "0123456789 0123456789 0123456789";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
            span: Span(0, src.length), codeBody: Span(0, src.length)),
    ]), src);

    // Scroll mode (the default): the body is a `clipX` viewport carrying
    // this fence's armed offset — the LAY7 scroll container — beside a
    // pinned number gutter.
    MdViewOptions opt = {codeLineNumbers: true,
        fenceScrolls: [FenceScroll(0, 7)]};
    auto tree = viewMarkdown(doc, opt);
    bool sawViewport;
    foreach (ref const n; tree.nodes)
        if (n.clipX && n.childOffset.x == 7)
            sawViewport = true;
    assert(sawViewport);

    // Wrap mode: no viewport anywhere; the body row wraps greedily, its
    // continuations hanging past the number gutter (numW 1 + a space).
    MdViewOptions wrapOpt = {codeLineNumbers: true,
        codeOverflow: OverflowPolicy(WrapOverflow())};
    auto wt = viewMarkdown(doc, wrapOpt);
    bool sawWrap;
    foreach (ref const n; wt.nodes)
    {
        assert(!n.clipX);
        if (n.wrap == TextWrap.greedy && n.hangIndent == 2)
            sawWrap = true;
    }
    assert(sawWrap);
}

@("md.render_widgets.codeOverflow.wrapAt")
@safe unittest
{
    import sparkles.ui.geometry : Constraints;

    // One long fence line of two 14-cell words. wrap-at:20 wraps the body to
    // the 20-cell box's 16-cell interior (one word per line); in a 40-cell
    // pane the box caps at 20 and no bar appears.
    const src = "01234567890123 01234567890123";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.codeFence,
            span: Span(0, src.length), codeBody: Span(0, src.length)),
    ]), src);

    HitRegistry hits;
    hits.beginFrame();
    const bars = hits.block(HitKey("md.fenceHBar"), src.length + 1);
    MdViewOptions opt = {maxWidth: 40, fenceHBarHits: bars,
        codeOverflow: OverflowPolicy(WrapAtOverflow(20))};
    auto tree = viewMarkdown(doc, opt);
    auto frames = layout(tree, Constraints(maxW: 40));
    bool sawBar;
    int boxW;
    foreach (i, ref const n; tree.nodes)
    {
        if (n.kind == WidgetKind.scrollbar)
            sawBar = true;
        if (n.kind == WidgetKind.panel)
            boxW = frames[i].rect.width;
    }
    assert(!sawBar, "wrap-at within the pane needs no bar");
    assert(boxW == 20, "the box caps at the wrap-at target");

    // The same wrap-at:20 in a 16-cell pane: the box clamps to the pane and
    // the 20-wide wrapped body scrolls behind the bottom-border bar.
    MdViewOptions narrow = {maxWidth: 16, fenceHBarHits: bars,
        codeOverflow: OverflowPolicy(WrapAtOverflow(20))};
    auto nt = viewMarkdown(doc, narrow);
    bool sawNarrowBar, sawViewport;
    foreach (ref const n; nt.nodes)
    {
        if (n.kind == WidgetKind.scrollbar && n.hitId == bars[0])
            sawNarrowBar = true;
        if (n.clipX)
            sawViewport = true;
    }
    assert(sawNarrowBar && sawViewport);
}

@("md.render_widgets.tableOverflow.scrollViewportWrapAndWrapAt")
@safe unittest
{
    import sparkles.ui.geometry : Constraints;

    // | one very long header cell | second column here |  (two wide cells)
    const src = "one very long header cell second column here x y";
    static MdBlock cell(size_t a, size_t b2)
        => MdBlock(kind: MdBlockKind.tableCell, span: Span(a, b2),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(a, b2))]);
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.table, span: Span(0, src.length), children: [
            MdBlock(kind: MdBlockKind.tableRow,
                children: [cell(0, 25), cell(26, 44)]),
            MdBlock(kind: MdBlockKind.tableRow,
                children: [cell(45, 46), cell(47, 48)]),
        ]),
    ]), src);

    // Default scroll in a 30-cell pane: a framed viewport carrying the armed
    // offset; the root spans the pane, not the content.
    MdViewOptions opt = {maxWidth: 30,
        tableScrolls: [TableScroll(0, 4, 0)]};
    auto tree = viewMarkdown(doc, opt);
    auto frames = layout(tree, Constraints(maxW: 30));
    bool sawClip;
    foreach (ref const n; tree.nodes)
        if (n.clipX && n.childOffset.x == 4)
            sawClip = true;
    assert(sawClip);

    // A fraction past the offset rides on the same viewport (`LAY7`).
    MdViewOptions fracOpt = {maxWidth: 30,
        tableScrolls: [TableScroll(0, 4, 0, fx: 0.5f)]};
    auto fracTree = viewMarkdown(doc, fracOpt);
    bool sawFrac;
    foreach (ref const n; fracTree.nodes)
        if (n.clipX && n.childOffset.x == 4 && n.childOffsetFracX == 0.5f)
            sawFrac = true;
    assert(sawFrac, "the table's body slides between cells");

    // Wrap mode: no viewport anywhere; the widest row fits the pane.
    MdViewOptions wrapOpt = {maxWidth: 30,
        tableOverflow: OverflowPolicy(WrapOverflow())};
    auto wt = viewMarkdown(doc, wrapOpt);
    auto wframes = layout(wt, Constraints(maxW: 30));
    foreach (i, ref const n; wt.nodes)
    {
        assert(!n.clipX && n.kind != WidgetKind.scrollbar);
        assert(wframes[i].rect.width <= 30);
    }

    // wrap-at:60 in a 40-cell pane: content wraps to 60, viewport at 40.
    MdViewOptions wa = {maxWidth: 40,
        tableOverflow: OverflowPolicy(WrapAtOverflow(60))};
    auto wat = viewMarkdown(doc, wa);
    bool waClip;
    foreach (ref const n; wat.nodes)
        if (n.clipX)
            waClip = true;
    assert(waClip);

    // wrap-at:20 in a 40-cell pane: fits after wrapping — no viewport.
    MdViewOptions wa2 = {maxWidth: 40,
        tableOverflow: OverflowPolicy(WrapAtOverflow(20))};
    auto wat2 = viewMarkdown(doc, wa2);
    foreach (ref const n; wat2.nodes)
        assert(!n.clipX && n.kind != WidgetKind.scrollbar);
}

@("md.render_widgets.tableOverflow.tableBarsAreSemanticLeaves")
@safe unittest
{
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.state : hoverTargets;

    const src = "a wide wide wide wide header b c d e f g h i j";
    static MdBlock cell(size_t a, size_t b2)
        => MdBlock(kind: MdBlockKind.tableCell, span: Span(a, b2),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(a, b2))]);
    MdBlock[] rows_ = [MdBlock(kind: MdBlockKind.tableRow,
        children: [cell(0, 29), cell(30, 31)])];
    foreach (i; 0 .. 6)
        rows_ ~= MdBlock(kind: MdBlockKind.tableRow,
            children: [cell(32 + 2 * i, 33 + 2 * i),
                cell(33 + 2 * i, 34 + 2 * i)]);
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.table, span: Span(0, src.length),
            children: rows_),
    ]), src);

    HitRegistry hits;
    hits.beginFrame();
    const hBars = hits.block(HitKey("md.tableHBar"), src.length + 1);
    const vBars = hits.block(HitKey("md.tableVBar"), src.length + 1);
    const hBase = hBars[0], vBase = vBars[0];
    MdViewOptions opt = {
        maxWidth: 24,
        tableMaxLines: 5,
        tableHBarHits: hBars,
        tableVBarHits: vBars,
    };
    auto tree = viewMarkdown(doc, opt);
    auto frames = layout(tree, Constraints(maxW: 24));
    auto targets = hoverTargets(tree, frames);

    int bars;
    bool hHit, vHit;
    foreach (i, ref const node; tree.nodes)
    {
        if (node.kind != WidgetKind.scrollbar)
            continue;
        ++bars;
        assert(node.barContent > node.barViewport);
        foreach (ref const t; targets)
            if (t.hitId == node.hitId && t.rect == frames[i].rect)
            {
                if (node.hitId == hBase)
                    hHit = true;
                if (node.hitId == vBase)
                    vHit = true;
            }
    }
    assert(bars == 2);
    assert(hHit && vHit,
        "the painted semantic track and its hit target share one frame");
}

@("md.render_widgets.codeOverflow.fenceBarsAreSemanticLeaves")
@safe unittest
{
    import sparkles.ui.geometry : Constraints, Rect;
    import sparkles.ui.state : hoverTargets;

    const src = "012345678901234567890123456789\n"
        ~ "one\n"
        ~ "two\n"
        ~ "three\n";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.codeFence,
            span: Span(0, src.length), codeBody: Span(0, src.length)),
    ]), src);
    HitRegistry hits;
    hits.beginFrame();
    const hBars = hits.block(HitKey("md.fenceHBar"), src.length + 1);
    const vBars = hits.block(HitKey("md.fenceVBar"), src.length + 1);
    const hBase = hBars[0], vBase = vBars[0];
    MdViewOptions opt = {
        maxWidth: 20,
        codeMaxLines: 2,
        fenceHBarHits: hBars,
        fenceVBarHits: vBars,
    };
    auto tree = viewMarkdown(doc, opt);
    auto frames = layout(tree, Constraints(maxW: 20));
    auto targets = hoverTargets(tree, frames);

    Rect hRect, vRect;
    int bars;
    foreach (i, ref const node; tree.nodes)
    {
        if (node.kind != WidgetKind.scrollbar)
            continue;
        ++bars;
        assert(node.barContent > node.barViewport);
        if (node.barEdge == RuleEdge.centerY)
        {
            hRect = frames[i].rect;
            assert(node.hitId == hBase && hRect.width == 18
                && node.barViewport == 16);
        }
        else
        {
            assert(node.barEdge == RuleEdge.centerX);
            vRect = frames[i].rect;
            assert(node.hitId == vBase && vRect.width == 1
                && vRect.height == 2);
        }
    }
    assert(bars == 2);

    bool hHit, vHit;
    foreach (ref const t; targets)
    {
        if (t.hitId == hBase)
            hHit = t.rect == hRect;
        if (t.hitId == vBase)
            vHit = t.rect == vRect;
    }
    assert(hHit && vHit,
        "the painted semantic track and its hit target share one frame");
}

@("md.render_widgets.fencePanelAndWrapWidth")
@safe unittest
{
    const src = "let x = 1\nlet y = 2\n";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.codeFence, codeBody: Span(0, src.length)),
    ]), src);

    auto c = renderDoc(doc);
    bool sawPanel, sawLine1, sawLine2;
    foreach (ref op; c.ops)
    {
        if (op.kind == OpKind.fillRect && op.visual.hasBg && op.visual.border.any)
            sawPanel = true;
        if (op.text == "let x = 1")
            sawLine1 = true;
        if (op.text == "let y = 2")
            sawLine2 = true;
    }
    assert(sawPanel && sawLine1 && sawLine2);

    // A paragraph under a width maximum wraps in the ENGINE (LAY10).
    const prose = "aaaa bbbb cccc dddd";
    const pdoc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, prose.length))]),
    ]), prose);
    auto tree = viewMarkdown(pdoc, MdViewOptions(maxWidth: 9));
    auto frames = layout(tree);
    assert(frames[tree.root].rect.height > 1); // wrapped into rows
    assert(frames[tree.root].rect.width <= 9);
}

// A character reference shows as what it stands for, and is one place in the
// source: all of it, or none.
@("md.render_widgets.references")
@safe unittest
{
    const src = "a&nbsp;b";
    TextSpan[] spans;
    inlinesToSpans([MdInline(kind: MdInlineKind.text, span: Span(0, 1)),
        MdInline(kind: MdInlineKind.reference, span: Span(1, 7), text: "\u00A0"),
        MdInline(kind: MdInlineKind.text, span: Span(7, 8))], src, TextStyle.init, Slot.inherit, spans);
    assert(spans.length == 3 && spans[1].text == "\u00A0");
    assert(spans[1].srcStart == 1 && spans[1].srcEnd == 7);
}

@("md.render_widgets.reentrantEmbedding")
@safe unittest
{
    // The WGT2 contract: another view embeds a markdown subtree mid-build.
    const src = "hello";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 5))]),
    ]), src);

    auto b = Builder();
    const before = b.add(Widget(kind: WidgetKind.text, text: "before"));
    const md = viewMarkdownInto(b, doc);
    const after = b.add(Widget(kind: WidgetKind.text, text: "after"));
    auto tree = b.finish(b.container(WidgetKind.column, [before, md, after]));

    auto ops = buildDisplayList(tree, layout(tree), defaultTwoslashPalette(),
        RgbColor(0, 0, 0), RgbColor(255, 255, 255));
    bool sawB, sawH, sawA;
    foreach (ref op; ops)
    {
        sawB |= op.text == "before";
        sawH |= op.text == "hello";
        sawA |= op.text == "after";
    }
    assert(sawB && sawH && sawA);
}

@("md.render_widgets.fenceRendererIsTheNestedPipeline")
@safe unittest
{
    // A fake nested pipeline: "highlight" a fence body by styling each line's
    // first word — proving the hook shape without a grammar bundle (XFM3).
    const src = "let x = 1\nlet y = 2\n";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
            codeBody: Span(0, src.length)),
    ]), src);

    TextSpan[][] fakeHighlight(const(char)[] lang, const(char)[] body_) @safe
    {
        TextSpan[][] lines;
        size_t start = 0;
        foreach (i, char c; body_)
            if (c == '\n')
            {
                lines ~= [TextSpan(body_[start .. start + 3], Slot.chromeAccent),
                    TextSpan(body_[start + 3 .. i], Slot.code)];
                start = i + 1;
            }
        return lines;
    }

    auto opt = MdViewOptions(fenceRenderer: &fakeHighlight);
    auto c = renderDoc(doc, opt);
    bool sawKeyword, sawRest;
    foreach (ref op; c.ops)
    {
        // chromeAccent resolves to the accent blue (the paint round-trip
        // keeps resolved visuals, not slots).
        if (op.kind == OpKind.textRun && op.text == "let"
            && op.visual.fg == RgbColor(0x37, 0x72, 0xcf))
            sawKeyword = true;
        if (op.kind == OpKind.textRun && op.text == " y = 2")
            sawRest = true;
    }
    assert(sawKeyword && sawRest);
}

@("md.render_widgets.highlightedFenceRendererFallsBackTotal")
@system unittest
{
    import sparkles.syntax.theme : resolveTheme;
    import sparkles.syntax.label : LabelSet;
    import sparkles.syntax.themes : builtinDark;
    import sparkles.syntax.ts.registry : GrammarRegistry;

    // An unknown language degrades to one plain resolved-color span per line —
    // the totality half of the nested pipeline, testable with no grammars.
    auto registry = GrammarRegistry(); // empty: every language misses
    const labels = LabelSet.standard();
    const theme = resolveTheme(builtinDark, labels);
    auto cache = TsConfigCache.create(&registry, labels);
    const pageFg = RgbColor(0xcc, 0xcc, 0xcc);

    auto render = highlightedFenceRenderer(&cache, &theme, pageFg);
    auto lines = render("no-such-language", "one\ntwo\n");
    assert(lines.length == 2);
    assert(lines[0].length == 1 && lines[0][0].text == "one");
    assert(lines[0][0].hasFg); // resolved color rides the span
    assert(lines[1][0].text == "two");
}

@("md.render_widgets.themedDecorationCells")
@safe unittest
{
    import sparkles.syntax.label : LabelSet;
    import sparkles.syntax.theme : resolveTheme;
    import sparkles.syntax.themes : builtinDark;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.interp.cells : CellGrid;

    const labels = LabelSet.standard();
    const rt = resolveTheme(builtinDark, labels);
    const pageFg = RgbColor(0xcc, 0xcc, 0xcc);
    const pageBg = RgbColor(0x1e, 0x1e, 0x1e);
    const vt = MdViewTheme.derive(rt, pageFg, pageBg);

    // "# Title" + "- [x] done" + a d fence: band, icon, checkbox, header.
    const src = "Title done let x = 1";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.heading, level: 2, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 5))]),
        MdBlock(kind: MdBlockKind.list, children: [
            MdBlock(kind: MdBlockKind.listItem, checkbox: 1, inlines: [
                MdInline(kind: MdInlineKind.text, span: Span(6, 10))]),
        ]),
        MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
            codeBody: Span(11, src.length)),
    ]), src);

    MdViewOptions opt = {theme: vt, maxWidth: 24};
    auto tree = viewMarkdown(doc, opt);
    auto frames = layout(tree, Constraints(maxW: 24));
    const r = frames[tree.root].rect;
    auto grid = CellGrid(r.width, r.height, pageFg, pageBg);
    paint(grid, buildDisplayList(tree, frames, defaultTwoslashPalette(),
        pageFg, pageBg));

    // Consumer-visible cells, not textRun tokenization: the icon's separator
    // can be realized separately without changing any glyph or column.
    assert(grid.cells[0].glyph == '\U000F0CA3');
    assert(grid.cells[0].fg == vt.headingAccents[1]);
    assert(grid.cells[1].glyph == ' ' && grid.cells[2].glyph == 'T');
    assert(grid.cells[2].fg == vt.headingAccents[1]);
    const band = mix(pageBg, vt.headingAccents[1], 0.12);
    foreach (x; 0 .. 24)
        assert(grid.cells[x].hasBg && grid.cells[x].bg == band);

    assert(grid.cells[2 * grid.width].glyph == '\U000F0C52');
    assert(grid.cells[2 * grid.width].fg == vt.accentGreen);
    assert(grid.cells[2 * grid.width + 1].glyph == ' '
        && grid.cells[2 * grid.width + 2].glyph == 'd');

    // The devicon sits inside the top border; the same panel tint reaches
    // the chrome and body, with the body inset clear of the two side walls.
    assert(grid.cells[4 * grid.width].glyph == '╭'
        && grid.cells[4 * grid.width + 23].glyph == '╮');
    assert(grid.cells[4 * grid.width + 3].glyph == '\uE7AF');
    assert(grid.cells[4 * grid.width + 3].fg == vt.codeFg);
    assert(grid.cells[4 * grid.width + 3].hasBg
        && grid.cells[4 * grid.width + 3].bg == vt.codePanelBg);
    assert(grid.cells[5 * grid.width].glyph == '│'
        && grid.cells[5 * grid.width + 23].glyph == '│');
    assert(grid.cells[5 * grid.width + 2].glyph == 'l');
    assert(grid.cells[5 * grid.width + 2].hasBg
        && grid.cells[5 * grid.width + 2].bg == vt.codePanelBg);
    assert(grid.cells[6 * grid.width].glyph == '╰'
        && grid.cells[6 * grid.width + 23].glyph == '╯');

    // Level one must actually paint the theme's heading role, not merely
    // reproduce an intermediate theme record's field assignment.
    const firstHeading = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.heading, level: 1, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 5))]),
    ]), src);
    auto firstTree = viewMarkdown(firstHeading, opt);
    const firstFrames = layout(firstTree, Constraints(maxW: 24));
    const firstRect = firstFrames[firstTree.root].rect;
    auto firstGrid = CellGrid(firstRect.width, firstRect.height, pageFg, pageBg);
    paint(firstGrid, buildDisplayList(firstTree, firstFrames, defaultTwoslashPalette(),
        pageFg, pageBg));
    const headingRole = toRgb(rt[labels.resolve("markup.heading")].fg, pageFg);
    assert(firstGrid.cells[0].fg == headingRole
        && firstGrid.cells[2].glyph == 'T' && firstGrid.cells[2].fg == headingRole);
}

@("md.render_widgets.identityChannel.srcOffsetsAndFenceHit")
@safe unittest
{
    import sparkles.syntax.label : LabelSet;
    import sparkles.syntax.theme : resolveTheme;
    import sparkles.syntax.themes : builtinDark;
    import sparkles.ui.widget : WidgetKind;

    // The identity channel: prose spans carry their source byte offsets, a
    // plain fence line carries body-exact offsets, and with fence hits
    // the (themed) header band's hit id is anchored at the body's source
    // position. Un-themed fences have no header band and so no copy target.
    const src = "hello world x = 1\ny = 2";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 11))]),
        MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
            codeBody: Span(12, src.length)),
    ]), src);

    const labels = LabelSet.standard();
    const vt = MdViewTheme.derive(resolveTheme(builtinDark, labels),
        RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0x1e, 0x1e, 0x1e));
    HitRegistry hits;
    hits.beginFrame();
    const fenceHits = hits.block(HitKey("md.fence"), src.length + 1);
    MdViewOptions opt = {fenceHits: fenceHits, theme: vt};
    auto tree = viewMarkdown(doc, opt);

    bool sawProse, sawFenceLine2, sawHit;
    foreach (ref const n; tree.nodes)
    {
        if (n.kind == WidgetKind.rich)
            foreach (ref const s; n.spans)
            {
                if (s.text == "hello world"
                    && s.srcStart == 0 && s.srcEnd == 11)
                    sawProse = true;
                if (s.text == "y = 2" && s.srcStart == 18
                    && s.srcEnd == src.length)
                    sawFenceLine2 = true;
            }
        if (n.hitId == fenceHits[12])
            sawHit = true;
    }
    assert(sawProse && sawFenceLine2 && sawHit);
}

@("md.render_widgets.identityChannel.tableCellKeys")
@safe unittest
{
    import sparkles.ui.widget : WidgetKind;

    // A 2×2 table: with a tableKeyBase every cell wrapper is stamped with a
    // source-anchored key a backend maps back to the document's cell.
    const src = "a b\nc d";
    static MdBlock cell(size_t a, size_t b)
        => MdBlock(kind: MdBlockKind.tableCell, span: Span(a, b),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(a, b))]);
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.table, span: Span(0, src.length), children: [
            MdBlock(kind: MdBlockKind.tableRow, children: [cell(0, 1), cell(2, 3)]),
            MdBlock(kind: MdBlockKind.tableRow, children: [cell(4, 5), cell(6, 7)]),
        ]),
    ]), src);

    MdViewOptions opt = {tableKeyBase: 1 << 20};
    auto tree = viewMarkdown(doc, opt);

    size_t[] keys;
    foreach (ref const n; tree.nodes)
        if (n.key != 0)
            keys ~= n.key - (1 << 20);
    assert(keys == [0, 2, 4, 6], "one source-anchored key per cell");
}

/// A link's title renders as a trailing ` (title)` annotation that is neither
/// underlined nor part of the link's source identity.
@("md.render_widgets.linkTitleIsAnAnnotation")
@safe unittest
{
    const src = "see here now";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, span: Span(0, src.length), inlines: [
            MdInline(kind: MdInlineKind.link, span: Span(4, 8),
                linkDest: "http://x", linkTitle: "The title", children: [
                    MdInline(kind: MdInlineKind.text, span: Span(4, 8))]),
        ]),
    ]), src);

    TextSpan[] spans;
    inlinesToSpans(doc.root.children[0].inlines, src, TextStyle.init,
        Slot.inherit, spans);

    string all;
    foreach (ref const s; spans)
        all ~= s.text;
    assert(all == "here (The title)", all);

    foreach (ref const s; spans)
        if (s.text == "The title")
        {
            assert(s.textStyle.underline == UnderlineStyle.none,
                "the title annotates the link; it is not part of it");
            assert(s.srcStart == size_t.max,
                "the title carries no source identity");
        }
}

@("md.render_widgets.linkIconAndImageGlyphLeadTheirText")
@safe unittest
{
    // `MDP8`: a link leads with its destination's icon, outside the label.
    // `MDP9`: an image is its glyph, its alt text and where it lives.
    const src = "a gh b ![alt](pic.png)";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, span: Span(0, src.length), inlines: [
            MdInline(kind: MdInlineKind.link, span: Span(2, 4),
                linkDest: "https://github.com/x", children: [
                    MdInline(kind: MdInlineKind.text, span: Span(2, 4))]),
            MdInline(kind: MdInlineKind.image, span: Span(7, src.length),
                linkDest: "pic.png", children: [
                    MdInline(kind: MdInlineKind.text, span: Span(9, 12))]),
        ]),
    ]), src);
    const glyphs = MdViewGlyphs.init;

    TextSpan[] spans;
    inlinesToSpans(doc.root.children[0].inlines, src, TextStyle.init,
        Slot.inherit, spans, glyphs: &glyphs);

    string all;
    foreach (ref const s; spans)
        all ~= s.text;
    assert(all == glyphs.linkGithubIcon ~ " gh" ~ glyphs.imageIcon ~ " alt → pic.png",
        all);

    // The icon is not part of the link: no underline, no source identity.
    assert(spans[0].text == glyphs.linkGithubIcon ~ " ");
    assert(spans[0].textStyle.underline == UnderlineStyle.none);
    assert(spans[0].srcStart == size_t.max);
    assert(spans[1].text == "gh" && spans[1].textStyle.underline != UnderlineStyle.none);

    // Each destination picks its own icon.
    assert(glyphs.linkIcon("mailto:a@b") == glyphs.linkMailIcon);
    assert(glyphs.linkIcon("https://gitlab.example/x") == glyphs.linkGitlabIcon);
    assert(glyphs.linkIcon("https://dlang.org") == glyphs.linkWebIcon);
    assert(glyphs.linkIcon("./README.md") == glyphs.linkFileIcon);

    // Without glyphs (the twoslash popup) both keep their text alone.
    TextSpan[] plain;
    inlinesToSpans(doc.root.children[0].inlines, src, TextStyle.init,
        Slot.inherit, plain);
    string bare;
    foreach (ref const s; plain)
        bare ~= s.text;
    assert(bare == "ghalt", bare);
}

/// With a link table, a link's LABEL spans carry its interned id and the title
/// does not — the annotation must not become clickable text. One id per
/// destination, so a repeated URL is one hyperlink identity.
@("md.render_widgets.linkTableStampsTheLabelOnly")
@safe unittest
{
    const src = "one two";
    static MdInline link(size_t a, size_t b, string dest, string title = "")
        => MdInline(kind: MdInlineKind.link, span: Span(a, b),
            linkDest: dest, linkTitle: title,
            children: [MdInline(kind: MdInlineKind.text, span: Span(a, b))]);

    auto table = MdLinkTable();
    TextSpan[] spans;
    inlinesToSpans([
        link(0, 3, "http://x", "T"),
        link(4, 7, "http://x"), // the same URL again
    ], src, TextStyle.init, Slot.inherit, spans, null, null, &table);

    assert(table.uris == ["http://x"], "one id per destination");

    foreach (ref const s; spans)
        if (s.text == "one" || s.text == "two")
            assert(s.linkId == 1, "both labels share the destination's id");
        else
            assert(s.linkId == 0,
                "the title annotation is not part of the hyperlink");

    // Without a table the channel stays inert.
    TextSpan[] plain;
    inlinesToSpans([link(0, 3, "http://x")], src, TextStyle.init,
        Slot.inherit, plain);
    foreach (ref const s; plain)
        assert(s.linkId == 0);
}

@("md.render_widgets.codeSpanWrappingAndNormalization")
@safe unittest
{
    const src = "The `short` and `long command with multiple words` and `multi\nline\r\ncode` done";
    // single-word: noBreak = true
    MdInline shortInl = {kind: MdInlineKind.codeSpan, span: Span(5, 10)}; // "short"
    // multi-word: noBreak = false (can wrap at spaces)
    MdInline longInl = {kind: MdInlineKind.codeSpan, span: Span(17, 49)}; // "long command with multiple words"
    // multiline: newlines normalized to spaces, noBreak = false
    MdInline mlInl = {kind: MdInlineKind.codeSpan, span: Span(56, 72)}; // "multi\nline\r\ncode"

    TextSpan[] spans;
    inlinesToSpans([shortInl, longInl, mlInl], src, TextStyle.init, Slot.inherit, spans);
    assert(spans.length == 3);
    assert(spans[0].text == "short" && spans[0].noBreak);
    assert(spans[1].text == "long command with multiple words" && !spans[1].noBreak);
    assert(spans[2].text == "multi line code" && !spans[2].noBreak);
}


/**
The hyperlink id survives the WHOLE pipeline, not just the span mapper.

This crosses the display list on purpose. The id has to squeeze through `Ink`,
the compact per-operation payload the command buffer stores instead of a whole
`Visual` — and a field missing there is invisible to any test that stops at
`TextSpan` or starts at a hand-built grid, which is exactly how the terminal
came to emit no hyperlinks at all while every unit test passed.
*/
@("md.render_widgets.linkIdReachesThePaintedCells")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.interp.cells : CellGrid;
    import sparkles.ui.interp.immediate : paint;
    import sparkles.ui.layout : layout;
    import sparkles.ui.style : defaultTwoslashPalette;

    const src = "see here now";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, span: Span(0, src.length), inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 4)),
            MdInline(kind: MdInlineKind.link, span: Span(4, 8),
                linkDest: "http://x", children: [
                    MdInline(kind: MdInlineKind.text, span: Span(4, 8))]),
            MdInline(kind: MdInlineKind.text, span: Span(8, src.length)),
        ]),
    ]), src);

    // Heap-allocated so `opt` does not become `scope` under dip1000 (a
    // pointer to a local would infect it and `viewMarkdown` takes its options
    // by value).
    auto table = new MdLinkTable;
    MdViewOptions opt = {maxWidth: 40, linkTable: table};
    auto tree = viewMarkdown(doc, opt);
    assert(table.uris == ["http://x"]);

    auto frames = layout(tree, Constraints(maxW: 40));
    const r = frames[tree.root].rect;
    const fg = RgbColor(0xcc, 0xcc, 0xcc), bg = RgbColor(0x1e, 0x1e, 0x1e);
    auto grid = CellGrid(r.width, r.height, fg, bg);
    paint(grid, buildDisplayList(tree, frames, defaultTwoslashPalette(), fg, bg));

    // "here" is four cells, and only those four.
    size_t linked;
    foreach (ref const c; grid.cells)
        if (c.linkId != 0)
        {
            assert(c.linkId == 1);
            ++linked;
        }
    assert(linked == 4, "exactly the label's cells carry the hyperlink");
}

/// `mdLinkRanges` reports every link — including one inside a table cell and
/// one nested in emphasis — and skips destination-less inlines.
@("md.render_widgets.mdLinkRanges")
@safe unittest
{
    const src = "abcdefghijklmnop";
    static MdInline link(size_t a, size_t b, string dest, string title = "")
        => MdInline(kind: MdInlineKind.link, span: Span(a, b),
            linkDest: dest, linkTitle: title);

    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, span: Span(0, 8), inlines: [
            link(0, 2, "http://a", "A"),
            // nested inside emphasis — still a link
            MdInline(kind: MdInlineKind.emphasis, span: Span(2, 4),
                children: [link(2, 4, "http://b")]),
            // no destination (a malformed inline link): nothing to point at
            MdInline(kind: MdInlineKind.link, span: Span(4, 6)),
        ]),
        MdBlock(kind: MdBlockKind.table, children: [
            MdBlock(kind: MdBlockKind.tableRow, children: [
                MdBlock(kind: MdBlockKind.tableCell, span: Span(8, 12),
                    inlines: [link(8, 12, "http://cell")]),
            ]),
        ]),
    ]), src);

    const ranges = mdLinkRanges(doc);
    assert(ranges.length == 3, "the destination-less link is skipped");
    assert(ranges[0].dest == "http://a" && ranges[0].title == "A");
    assert(ranges[1].dest == "http://b", "a link nested in emphasis counts");
    assert(ranges[2].dest == "http://cell", "a link in a TABLE CELL counts");

    assert(ranges[0].contains(0) && ranges[0].contains(1));
    assert(!ranges[0].contains(2), "the range is half-open");
    assert(ranges[2].contains(11) && !ranges[2].contains(12));
}

@("md.render_widgets.calloutDetectedFromRawSource")
@safe unittest
{
    import sparkles.syntax.label : LabelSet;
    import std.algorithm.searching : endsWith;
    import sparkles.syntax.theme : resolveTheme;
    import sparkles.syntax.themes : builtinDark;

    // "> [!WARNING]\n> careful" — the marker parses as a shortcut LINK, so
    // detection must read the raw span (the documented trap).
    const src = "[!WARNING] careful";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.blockQuote, span: Span(0, src.length), children: [
            MdBlock(kind: MdBlockKind.paragraph, span: Span(0, src.length), inlines: [
                // the marker as a parsed *link*, then the body text
                MdInline(kind: MdInlineKind.link, span: Span(1, 9), children: [
                    MdInline(kind: MdInlineKind.text, span: Span(1, 9))]),
                MdInline(kind: MdInlineKind.text, span: Span(10, src.length)),
            ]),
        ]),
    ]), src);

    const labels = LabelSet.standard();
    const rt = resolveTheme(builtinDark, labels);
    const vt = MdViewTheme.derive(rt,
        RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0x1e, 0x1e, 0x1e));
    MdViewOptions opt = {theme: vt};
    auto c = renderDoc(doc, opt);

    bool sawTitle, sawBody, sawMarkerLeak;
    foreach (ref op; c.ops)
    {
        if (op.kind == OpKind.textRun && op.text.endsWith("Warning") // after its icon
            && op.visual.fg == vt.accentYellow)
            sawTitle = true;
        if (op.kind == OpKind.textRun && op.text.strip == "careful")
            sawBody = true;
        if (op.kind == OpKind.textRun && op.text == "!WARNING")
            sawMarkerLeak = true; // the stripped marker must NOT render
    }
    assert(sawTitle && sawBody && !sawMarkerLeak);
}

@("md.render_widgets.tableTracksAndAlignment")
@safe unittest
{
    import sparkles.ui.layout : layout;

    // | name | n |   with n right-aligned; "worker" is the widest name.
    const src = "name n worker 10 x 5";
    static MdBlock cell(size_t a, size_t b2)
        => MdBlock(kind: MdBlockKind.tableCell,
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(a, b2))]);
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.table,
            aligns: [ColAlign.left, ColAlign.right], children: [
                MdBlock(kind: MdBlockKind.tableRow, children: [cell(0, 4), cell(5, 6)]),
                MdBlock(kind: MdBlockKind.tableRow, children: [cell(7, 13), cell(14, 16)]),
                MdBlock(kind: MdBlockKind.tableRow, children: [cell(17, 18), cell(19, 20)]),
            ]),
    ]), src);

    auto tree = viewMarkdown(doc);
    auto frames = layout(tree);
    auto ops = buildDisplayList(tree, frames, defaultTwoslashPalette(),
        RgbColor(0xcc, 0xcc, 0xcc), RgbColor(0x1e, 0x1e, 0x1e));

    // Track widths: col0 = "worker" (6), col1 = "10" (2). The right-aligned
    // "5" sits flush right in its 2-cell track; rows share column origins.
    import sparkles.base.term_style : TextAttr;

    int col5x = -1, col10x = -1;
    bool headerBold;
    foreach (ref op; ops)
    {
        if (op.text == "5")
            col5x = op.rect.x;
        if (op.text == "10")
            col10x = op.rect.x;
        if (op.text == "name" && (op.visual.styleBits & TextAttr.bold.bits))
            headerBold = true;
    }
    assert(headerBold);
    assert(col10x >= 0 && col5x == col10x + 1); // "5" right-aligned over "10"
}

@("md.render_widgets.depthBudgetDegradesToPlainText")
@safe unittest
{
    const src = "deep";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.blockQuote, span: Span(0, 4), children: [
            MdBlock(kind: MdBlockKind.paragraph, span: Span(0, 4), inlines: [
                MdInline(kind: MdInlineKind.text, span: Span(0, 4))]),
        ]),
    ]), src);

    // Budget 0: the quote renders as its raw source slice, no recursion.
    auto tree = viewMarkdown(doc, MdViewOptions(depthBudget: 0));
    auto ops = buildDisplayList(tree, layout(tree), defaultTwoslashPalette(),
        RgbColor(0, 0, 0), RgbColor(255, 255, 255));
    assert(ops.length >= 1);
    bool sawRaw;
    foreach (ref op; ops)
        sawRaw |= op.text == "deep";
    assert(sawRaw);
}

@("md.render_widgets.folding.providerAndPlaceholder")
@safe unittest
{
    import sparkles.ui.widget : WidgetKind;

    // "# Title\n\npara\n\n```d\na\nb\n```" — the provider yields the heading
    // SECTION (title through fence) and the fence itself.
    const src = "# Title\n\npara\n\n```d\na\nb\n```";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.heading, level: 1, span: Span(0, 7), inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(2, 7))]),
        MdBlock(kind: MdBlockKind.paragraph, span: Span(9, 13), inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(9, 13))]),
        MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
            span: Span(15, src.length), codeBody: Span(20, 24)),
    ]), src);

    const folds = foldableSpans(doc);
    assert(folds == [Span(0, src.length), Span(15, src.length)]);

    // Folding the fence: its panel is gone; a placeholder row carries the
    // whole region's identity and the unfold hit id.
    HitRegistry hits;
    hits.beginFrame();
    const foldHits = hits.block(HitKey("md.fold"), src.length + 1);
    MdViewOptions opt = {foldedSpans: [15UL], foldHits: foldHits};
    auto tree = viewMarkdown(doc, opt);
    bool sawPlaceholder, sawPanel;
    foreach (ref const n; tree.nodes)
    {
        if (n.kind == WidgetKind.rich && n.hitId == foldHits[15])
            foreach (ref const s; n.spans)
                if (s.srcStart == 15 && s.srcEnd == src.length
                    && s.text == "```d")
                    sawPlaceholder = true;
        if (n.kind == WidgetKind.panel)
            sawPanel = true;
    }
    assert(sawPlaceholder && !sawPanel);

    // Folding the heading folds its whole SECTION: one placeholder row for
    // the sibling run, nothing else.
    MdViewOptions opt2 = {foldedSpans: [0UL]};
    auto t2 = viewMarkdown(doc, opt2);
    size_t rich;
    foreach (ref const n; t2.nodes)
        if (n.kind == WidgetKind.rich)
            ++rich;
    assert(rich == 1, "the folded section renders as exactly one row");
}

@("md.render_widgets.foldedHeadingSectionStopsAtTheNextPeer")
@safe unittest
{
    import std.algorithm.searching : canFind;
    import sparkles.ui.state : documentRows, hoverTargets;
    import sparkles.ui.layout : layout;

    // H2 A, its paragraph, a NESTED H3 with a paragraph, then a peer H2 C:
    // folding A must swallow through the H3 subsection and stop before C —
    // and the placeholder's unfold key must be A's start, not the last
    // consumed block's (the regression: the sibling scan re-read the level
    // and the start from the block it had just consumed).
    const src = "## A\n\nbody a\n\n### B\n\nbody b\n\n## C\n\nbody c\n";
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.heading, level: 2, span: Span(0, 4),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(3, 4))]),
        MdBlock(kind: MdBlockKind.paragraph, span: Span(6, 12),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(6, 12))]),
        MdBlock(kind: MdBlockKind.heading, level: 3, span: Span(14, 19),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(18, 19))]),
        MdBlock(kind: MdBlockKind.paragraph, span: Span(21, 27),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(21, 27))]),
        MdBlock(kind: MdBlockKind.heading, level: 2, span: Span(29, 33),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(32, 33))]),
        MdBlock(kind: MdBlockKind.paragraph, span: Span(35, 41),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(35, 41))]),
    ]), src);

    HitRegistry hits;
    hits.beginFrame();
    const foldHits = hits.block(HitKey("md.fold"), src.length + 1);
    MdViewOptions opt = {foldedSpans: [0UL], foldHits: foldHits};
    auto tree = viewMarkdown(doc, opt);
    auto frames = layout(tree);
    auto rows = documentRows(tree, frames);

    // The placeholder spans A through B's body only; C and its body render.
    bool sawPlaceholder, sawC, sawBodyC, sawBodyA;
    foreach (ref const r; rows)
    {
        if (r.text.canFind("lines") && r.srcStart == 0 && r.srcEnd == 27)
            sawPlaceholder = true;
        if (r.text.canFind("C"))
            sawC = true;
        if (r.text.canFind("body c"))
            sawBodyC = true;
        if (r.text.canFind("body a"))
            sawBodyA = true;
    }
    assert(sawPlaceholder, "the placeholder covers exactly the section");
    assert(sawC && sawBodyC, "the peer section survives");
    assert(!sawBodyA, "the folded body is gone");

    // The unfold key is the FOLDED heading's start.
    bool sawKey;
    foreach (ref const t; hoverTargets(tree, frames))
        if (t.hitId == foldHits[0])
            sawKey = true;
    assert(sawKey, "the placeholder unfolds the folded section");
}

@("md.render_widgets.viewMarkdownWindowInto.rowsAreTheWholeViewsRows")
@safe unittest
{
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : documentRows;

    // Every window of segments, placed by the heights the whole view gives
    // them, shows exactly the whole view's rows — a fold's hidden blocks
    // included in its heading's segment.
    const src = "## A\n\nbody a is long enough to wrap\n\n### B\n\nbody b\n\n## C\n\nbody c\n";
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.heading, level: 2, span: Span(0, 4),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(3, 4))]),
        MdBlock(kind: MdBlockKind.paragraph, span: Span(6, 34),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(6, 34))]),
        MdBlock(kind: MdBlockKind.heading, level: 3, span: Span(36, 41),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(40, 41))]),
        MdBlock(kind: MdBlockKind.paragraph, span: Span(43, 49),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(43, 49))]),
        MdBlock(kind: MdBlockKind.heading, level: 2, span: Span(51, 55),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(54, 55))]),
        MdBlock(kind: MdBlockKind.paragraph, span: Span(57, 63),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(57, 63))]),
    ]), src);
    MdViewOptions opt = {foldedSpans: [36UL], maxWidth: 12};
    const segments = mdSegments(doc.root.children, opt.foldedSpans);
    assert(segments == [MdSegment(0, 1), MdSegment(1, 2), MdSegment(2, 4),
        MdSegment(4, 5), MdSegment(5, 6)]);

    auto whole = Builder();
    const wholeRoot = viewMarkdownInto(whole, doc, opt);
    auto wholeTree = whole.finish(wholeRoot);
    auto wholeFrames = layout(wholeTree, Constraints(maxW: 12));
    const wholeRows = documentRows(wholeTree, wholeFrames);
    int[] tops;
    foreach (child; wholeTree.nodes[wholeRoot].children)
        tops ~= wholeFrames[child].rect.y;
    assert(tops.length == segments.length);
    assert(wholeFrames[wholeTree.nodes[wholeRoot].children[1]].rect.height > 1,
        "the paragraph wraps");

    foreach (first; 0 .. segments.length)
        foreach (end; first + 1 .. segments.length + 1)
        {
            const window = MdSegment(segments[first].first, segments[end - 1].end);
            auto b = Builder();
            const root = viewMarkdownWindowInto(b, doc, opt, window, tops[first]);
            auto tree = b.finish(root);
            auto frames = layout(tree, Constraints(maxW: 12));
            const rows = documentRows(tree, frames);
            const bottom = end < segments.length ? tops[end] - 1 : cast(int) wholeRows.length;
            assert(rows.length == bottom);
            foreach (y; tops[first] .. bottom)
                assert(rows[y].text == wholeRows[y].text
                    && rows[y].srcStart == wholeRows[y].srcStart
                    && rows[y].srcEnd == wholeRows[y].srcEnd);
            foreach (y; 0 .. tops[first])
                assert(rows[y].text.length == 0 && rows[y].srcStart == size_t.max,
                    "the spacer is blank");
        }
}

@("md.render_widgets.codeGroup.oneFenceBehindTabs")
@safe unittest
{
    import sparkles.ui.widget : WidgetKind;

    // Two fences in a group: a labelled one and an unlabelled `ansi`
    // output block — the shape the repo's own docs use.
    const src = "::: code-group\n\n```js [config.js]\nA\n```\n\n```ansi\nB\n```\n\n:::";
    const doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.codeGroup, span: Span(0, src.length),
            children: [
                MdBlock(kind: MdBlockKind.codeFence, infoLang: "js",
                    label: "[config.js]", span: Span(16, 39),
                    codeBody: Span(34, 36)),
                MdBlock(kind: MdBlockKind.codeFence, infoLang: "ansi",
                    span: Span(41, 54), codeBody: Span(49, 51)),
            ]),
    ]), src);

    // No selection: the first fence shows. Titles are the label with its
    // brackets peeled, falling back to the language for the unlabelled one.
    HitRegistry hits;
    hits.beginFrame();
    const tabHits = hits.block(HitKey("md.codeTab"), src.length + 1);
    MdViewOptions opt = {codeTabHits: tabHits};
    auto tree = viewMarkdown(doc, opt);
    const(char)[][] titles;
    size_t[] ids;
    bool sawA, sawB;
    foreach (ref const n; tree.nodes)
    {
        if (n.kind == WidgetKind.text && n.hitId == 0 && n.text.length)
            titles ~= n.text;
        if (tabHits.contains(n.hitId))
            ids ~= n.hitId;
        foreach (ref const s; n.spans)
        {
            if (s.text == "A") sawA = true;
            if (s.text == "B") sawB = true;
        }
    }
    import std.algorithm.searching : canFind;
    // A labelled tab carries its language icon before the label; a
    // language-only tab with no specific devicon ("ansi") keeps the
    // language text beside the generic glyph.
    assert(titles.canFind(langIcon("js") ~ " config.js")
        && titles.canFind(genericCodeIcon ~ " ansi"));
    assert(sawA && !sawB, "only the active fence's body renders");

    // Tab ids are source-anchored to each fence's body, so two groups on a
    // page cannot mint the same id.
    assert(ids.canFind(tabHits[34]) && ids.canFind(tabHits[49]));

    // Selecting the second fence by ITS source offset swaps the body and
    // nothing else — the selection is not an index a re-parse can shift.
    MdViewOptions sel = {codeTabHits: tabHits, activeCodeTabs: [49UL]};
    auto t2 = viewMarkdown(doc, sel);
    bool sawA2, sawB2;
    foreach (ref const n; t2.nodes)
        foreach (ref const s; n.spans)
        {
            if (s.text == "A") sawA2 = true;
            if (s.text == "B") sawB2 = true;
        }
    assert(sawB2 && !sawA2);
}

@("render_widgets.diff.decoratedBlocksCarryTheirVerdict")
@safe unittest
{
    // `DVN6`: the view is told what happened to each block, keyed by span
    // start, and hands the verdict to that block's whole subtree.
    enum src = "kept\n\ngone\n\nfresh\n";
    MdDoc doc = {
        source: src,
        root: MdBlock(kind: MdBlockKind.document, children: [
            MdBlock(kind: MdBlockKind.paragraph, span: Span(0, 4),
                inlines: [MdInline(kind: MdInlineKind.text, span: Span(0, 4))]),
            MdBlock(kind: MdBlockKind.paragraph, span: Span(6, 10),
                inlines: [MdInline(kind: MdInlineKind.text, span: Span(6, 10))]),
            MdBlock(kind: MdBlockKind.paragraph, span: Span(12, 17),
                inlines: [MdInline(kind: MdInlineKind.text, span: Span(12, 17))]),
        ]),
    };

    MdViewOptions opt;
    opt.diffBlocks = [
        MdDecoration(6, MdDiffStatus.removed),
        MdDecoration(12, MdDiffStatus.added),
    ];
    auto tree = viewMarkdown(doc, opt);

    bool sawRemoved, sawAdded, sawPlain;
    foreach (ref n; tree.nodes)
        foreach (sp; n.spans)
        {
            if (sp.text == "gone")
            {
                sawRemoved = sp.slot == Slot.diffRemoved && sp.textStyle.strikethrough;
                // Struck, not merely tinted: a deletion must not read as text
                // that is still there.
            }
            else if (sp.text == "fresh")
                sawAdded = sp.slot == Slot.diffAdded;
            else if (sp.text == "kept")
                sawPlain = sp.slot != Slot.diffAdded && sp.slot != Slot.diffRemoved;
        }
    assert(sawRemoved, "a removed block renders struck through and tinted");
    assert(sawAdded, "an added block renders tinted");
    assert(sawPlain, "an undecorated block is untouched");
}

@("render_widgets.diff.changedWordsSplitTheirSpan")
@safe unittest
{
    // A changed block tints only the words that differ — and the split has to
    // land on the right bytes even though prose collapses whitespace on the
    // way to a span.
    enum src = "alpha beta gamma";
    MdDoc doc = {
        source: src,
        root: MdBlock(kind: MdBlockKind.document, children: [
            MdBlock(kind: MdBlockKind.paragraph, span: Span(0, src.length),
                inlines: [MdInline(kind: MdInlineKind.text,
                    span: Span(0, src.length))]),
        ]),
    };

    MdViewOptions opt;
    opt.diffBlocks = [MdDecoration(0, MdDiffStatus.changed, [Span(6, 10)])];
    auto tree = viewMarkdown(doc, opt);

    const(char)[] marked;
    const(char)[] plain;
    foreach (ref n; tree.nodes)
        foreach (sp; n.spans)
            if (sp.slot == Slot.diffEmphAdded)
                marked ~= sp.text;
            else
                plain ~= sp.text;
    assert(marked == "beta", "exactly the changed word is marked");
    assert(plain == "alpha  gamma" || plain == "alpha gamma",
        "the rest of the paragraph is untouched");
}

@("render_widgets.diff.anAddedTableRowIsVisible")
@safe unittest
{
    // `DVN6`: a table has TWO levels a verdict can land on, and neither
    // reaches `viewBlock` — a whole row added or removed, and a cell edited
    // inside a surviving row. Resolving only the cell loses the added row
    // entirely, which is exactly what a re-wrapped table with one new row
    // produces: the pass reports one decoration and nothing renders.
    enum src = "| a | b |\n| - | - |\n| old | one |\n| new | two |\n";
    static MdBlock cell(size_t s, size_t e)
        => MdBlock(kind: MdBlockKind.tableCell, span: Span(s, e),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(s, e))]);

    // Rows: header, then a surviving row, then an ADDED one.
    auto header = MdBlock(kind: MdBlockKind.tableRow, span: Span(0, 9),
        children: [cell(2, 3), cell(6, 7)]);
    auto kept = MdBlock(kind: MdBlockKind.tableRow, span: Span(20, 33),
        children: [cell(22, 25), cell(28, 31)]);
    auto added = MdBlock(kind: MdBlockKind.tableRow, span: Span(34, 47),
        children: [cell(36, 39), cell(42, 45)]);

    MdDoc doc = {
        source: src,
        root: MdBlock(kind: MdBlockKind.document, children: [
            MdBlock(kind: MdBlockKind.table, span: Span(0, src.length),
                aligns: [ColAlign.none, ColAlign.none],
                children: [header, kept, added]),
        ]),
    };

    MdViewOptions opt;
    opt.diffBlocks = [MdDecoration(34, MdDiffStatus.added)];
    auto tree = viewMarkdown(doc, opt);

    const(char)[] tinted, plain;
    foreach (ref n; tree.nodes)
        foreach (sp; n.spans)
            if (sp.slot == Slot.diffAdded)
                tinted ~= sp.text;
            else
                plain ~= sp.text;

    import std.algorithm.searching : canFind;

    assert(tinted.canFind("new") && tinted.canFind("two"),
        "the added row's cells carry the row's verdict");
    assert(!tinted.canFind("old"), "the row that survived is untouched");
}

@("markdown.prose.sameLengthTransformKeepsRawSourceRelationship")
unittest
{
    import sparkles.base.text.wrap_plan : ProvenanceKind, WrapAffinity;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : sourceOffsetAt;
    import sparkles.ui.geometry : Point;
    TextSpan[] spans;
    pushProse("a\nb", TextStyle.init, Slot.code, spans, 40);
    auto b = Builder();
    const tree = b.finish(b.add(Widget(kind: WidgetKind.rich, spans: spans)));
    const frames = layout(tree);
    // The normalized space is not the original newline, despite equal byte
    // lengths, and the letters beside it are where they are written.
    assert(sourceOffsetAt(tree, frames, Point(1, 0), WrapAffinity.before) == 41);
    assert(sourceOffsetAt(tree, frames, Point(1, 0), WrapAffinity.after) == 42);
    assert(sourceOffsetAt(tree, frames, Point(2, 0), WrapAffinity.before) == 42);
    assert(spans[1].sourceRelation == ProvenanceKind.replacement);
}

@("markdown.prose.everyLetterIsASliceOfItsSource")
unittest
{
    import sparkles.base.text.wrap_plan : ProvenanceKind;

    // White space of every kind, under every emphasis: one space for each run,
    // the ranges tile the source, and letters map to themselves.
    static immutable texts = ["a  b", "  a b\t", "a\nb  c d", "a", "   ", "ab  \n cd"];
    foreach (text; texts)
        foreach (lo; 0 .. text.length)
            foreach (hi; lo .. text.length + 1)
            {
                TextSpan[] spans;
                const em = MdEmphasis([Span(100 + lo, 100 + hi)], Slot.code);
                pushProse(text, TextStyle.init, Slot.inherit, spans, 100, hi > lo ? &em : null);
                size_t at = 100;
                string shown;
                foreach (ref const s; spans)
                {
                    assert(s.srcStart == at && s.srcEnd > at);
                    at = s.srcEnd;
                    shown ~= s.text;
                    if (s.sourceRelation == ProvenanceKind.original)
                        assert(s.text == text[s.srcStart - 100 .. s.srcEnd - 100]);
                    else
                        assert(s.text == " ");
                }
                assert(at == 100 + text.length);
                TextSpan[] plain;
                pushProse(text, TextStyle.init, Slot.inherit, plain);
                assert(plain.length == 1 && shown == plain[0].text);
            }
}
