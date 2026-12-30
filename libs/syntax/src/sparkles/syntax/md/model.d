/**
A structural markdown document model, parsed straight from the bundled
tree-sitter `markdown` + `markdown-inline` grammars.

The highlight event stream (`sparkles.syntax.event`) is deliberately lossy: it
flattens the parse to `(byteRange, LabelId)` runs and discards node kinds,
heading levels, fence languages, and emphasis nesting. A *preview* renderer
(headings sized by level, fenced code panels labelled by language, list bullets,
quote gutters, tables) needs that structure back. Rather than reconstruct it from
labels — which the bundled markdown queries don't even emit (`@text.*` capture
names the `markup.*` vocabulary doesn't map) — this module walks the grammar tree
directly and yields a small block/inline model.

$(B Grammar shape) (MDeiml split grammar, extensions observed in the bundle):
`document → section* → blocks`; sections nest one level per heading and are
walked transparently. Tables (`pipe_table`) and task-list markers are enabled;
definition lists are not (a `term`/`: def` pair parses as a plain paragraph), and
footnote definitions collapse to `link_reference_definition` (not rendered).
Fenced code carries its language in `info_string → language`; inline emphasis /
strong / strikethrough / code spans embed their delimiters as named children with
the visible text in the gaps between them.

Structure only — no colors, no layout. A backend (`hue --gui`'s preview path)
consumes $(LREF MdDoc), highlights each code fence with its own grammar (or the
ANSI renderer for a ` ```ansi ` fence), and paints the result.
*/
module sparkles.syntax.md.model;

import sparkles.base.text.html : characterReference;
import sparkles.base.text.utf : encodeScalar;
import sparkles.syntax.ts.registry : GrammarRegistry, canonicalLanguage;
import sparkles.tree_sitter.errors : TsError;
import sparkles.tree_sitter.tree_sitter_c : TSNode;
import sparkles.tree_sitter.wrappers : TsParser, TsTree, nodeType, nodeStartByte,
    nodeEndByte, nodeNamedChild, nodeNamedChildCount;

/// A byte range `[start, end)` into the document source.
struct Span
{
    size_t start; /// inclusive start byte
    size_t end;   /// exclusive end byte
}

/// The kind of a $(LREF MdBlock). `tableRow`/`tableCell` appear only as the
/// children of a `table`/`tableRow`; `listItem` only under a `list`.
enum MdBlockKind
{
    document,      /// the root; `children` are the document's blocks in order
    heading,       /// `level` 1..6; `inlines` are the heading text
    paragraph,     /// `inlines` are the paragraph text
    codeFence,     /// `infoLang`/`label` + `codeBody` (a source slice)
    blockQuote,    /// `children` are the quoted blocks
    list,          /// `ordered`; `children` are `listItem`s
    listItem,      /// `ordered`/`checkbox`; `children` are the item's blocks
    thematicBreak, /// a horizontal rule
    table,         /// `children` are `tableRow`s (first row is the header)
    tableRow,      /// `children` are `tableCell`s
    tableCell,     /// `inlines` are the cell text
    htmlBlock,     /// raw HTML; `span` covers the verbatim bytes
    codeGroup,     /// `::: code-group` — `children` are `codeFence`s, one shown
    /// `::: try <runner> {attrs}` (fileset explorer `FXT1`): `infoLang` names
    /// the runner, `label` holds the raw `{…}` attributes, and `children` are
    /// the input fence and, when there is one, the expected result's.
    tryBlock,
}

/// A table column's text alignment, from the delimiter row (`:---`/`:--:`/`---:`).
/// `none` is an unspecified column (`---`), rendered left by convention.
enum ColAlign : ubyte
{
    none,   /// `---` — unspecified (renders left)
    left,   /// `:---`
    center, /// `:--:`
    right,  /// `---:`
}

/// A block-level markdown construct. A tree: `list ▸ listItem ▸ paragraph`,
/// `blockQuote ▸ …`, `table ▸ tableRow ▸ tableCell` all nest through `children`.
struct MdBlock
{
    MdBlockKind kind;
    ubyte level;            /// heading level 1..6 (0 otherwise)
    bool ordered;           /// list / listItem: ordered (`1.`) vs bulleted (`-`)
    byte checkbox = -1;     /// listItem task state: -1 none, 0 unchecked, 1 checked
    const(char)[] infoLang; /// codeFence: the info-string language tag (raw), else ""
    const(char)[] label;    /// codeFence: info-string remainder (e.g. "[file.d]"), else ""
    Span codeBody;          /// codeFence: the `code_fence_content` byte extent
    /// codeFence: `block_continuation` ranges inside `codeBody`, ascending —
    /// the `> ` prefixes a quoted fence's body lines carry (blanked to
    /// spaces in `MdDoc.source`). $(LREF fenceBody) drops them, so the body
    /// renders and copies as CODE, not as prefix-indented lines.
    Span[] codeOmit;
    ColAlign[] aligns;      /// table: per-column alignment (from the delimiter row), else null
    MdInline[] inlines;     /// heading / paragraph / tableCell: resolved inline spans
    MdBlock[] children;     /// nested blocks (see the per-kind notes above)
    Span span;              /// the whole block's byte extent
}

/// The kind of an $(LREF MdInline) span.
enum MdInlineKind
{
    text,          /// literal text (a source slice)
    emphasis,      /// `*em*` — `children` are the inner spans
    strong,        /// `**strong**` — `children` are the inner spans
    strikethrough, /// `~~del~~` — `children` are the inner spans
    codeSpan,      /// `` `code` `` — literal; render `span` verbatim
    link,          /// `[text](dest)` — `children` are the label; `linkDest` the URL
    image,         /// `![alt](src)` — `children` are the alt text; `linkDest` the src
    lineBreak,     /// a hard line break
    reference,     /// a character reference, `&nbsp;` — `text` is what it stands for
}

/// An inline (span-level) markdown construct. Nested styling (a bold link, a
/// strong-inside-emphasis) recurses through `children`; a leaf `text`/`codeSpan`
/// has none and is rendered from `span`, a `reference` from `text`.
struct MdInline
{
    MdInlineKind kind;
    Span span;              /// the styled content extent (delimiters excluded)
    MdInline[] children;    /// nested spans (emphasis/strong/strikethrough/link/image)
    const(char)[] linkDest; /// link/image destination (raw), else ""
    /// link/image title — the optional `"…"` after the destination, from either
    /// an inline `[a](url "t")` or the reference definition the label resolved
    /// against. Empty when there is none.
    const(char)[] linkTitle;
    /// What a `reference` stands for, whose `span` is how it is written.
    string text;
}

/// One link reference definition: `[label]: dest "title"`.
///
/// Definitions render nothing, but every reference-style link
/// (`[text][label]`, `[label][]`, `[label]`) resolves against them. They are
/// collected into $(LREF MdDoc.linkDefs) during the block walk and applied to
/// the inline trees afterwards, because a definition may appear $(I after) the
/// paragraph that references it.
struct MdLinkDef
{
    const(char)[] label; /// the raw label bytes (compare via `linkLabelEquals`)
    const(char)[] dest;  /// the destination
    const(char)[] title; /// the optional title, else ""
}

/// `DVN6`: what a rendered-preview diff found for one block.
enum MdDiffStatus : ubyte
{
    unchanged, /// present and identical on both sides
    added,     /// only on the new side
    removed,   /// only on the old side — rendered in place, struck through
    changed,   /// matched to a differing block; `emphasis` says where
}

/// One block's verdict, keyed by its `MdBlock.span.start`.
///
/// Source-anchored identity rather than a tree path — the same convention
/// folds, code tabs and table cells already use, and the reason a decoration
/// survives a rebuild. The producer is hue's `md_diff`; the consumer is
/// $(MREF sparkles,source_view,markdown), which is why the vocabulary
/// lives here with the model rather than in either of them.
struct MdDecoration
{
    size_t spanStart;
    MdDiffStatus status;
    /// `changed` only: byte ranges into the document source marking the words
    /// that differ. Empty means "changed, but not localized".
    Span[] emphasis;
}

/// A parsed markdown document: the block tree plus the source it indexes into.
struct MdDoc
{
    MdBlock root;         /// a `document` block
    const(char)[] source; /// the bytes every `Span` slices
    /// Every `[label]: dest "title"` in the document, in reading order. Kept
    /// after resolution so a consumer can report an unresolved label, and
    /// because `source` is the only owner of the bytes they slice.
    MdLinkDef[] linkDefs;
}

/**
CommonMark link-label equivalence: Unicode case-fold (ASCII here — the labels
this model sees are compared byte-wise beyond ASCII) after stripping the outer
whitespace and collapsing every internal whitespace run to one space.

Normalizes $(I while) comparing so no normalized key is ever allocated, which
is what lets resolution stay allocation-free over a document's whole
definition table.
*/
bool linkLabelEquals(scope const(char)[] a, scope const(char)[] b)
    @safe pure nothrow @nogc
{
    static bool isWs(char c) => c == ' ' || c == '\t' || c == '\n' || c == '\r';
    static char fold(char c) => c >= 'A' && c <= 'Z' ? cast(char)(c + 32) : c;

    size_t i, j;
    while (i < a.length && isWs(a[i])) ++i;
    while (j < b.length && isWs(b[j])) ++j;
    size_t ae = a.length, be = b.length;
    while (ae > i && isWs(a[ae - 1])) --ae;
    while (be > j && isWs(b[be - 1])) --be;

    while (i < ae && j < be)
    {
        if (isWs(a[i]) || isWs(b[j]))
        {
            // Both sides must have a run here; each collapses to one space.
            if (!isWs(a[i]) || !isWs(b[j]))
                return false;
            while (i < ae && isWs(a[i])) ++i;
            while (j < be && isWs(b[j])) ++j;
            continue;
        }
        if (fold(a[i]) != fold(b[j]))
            return false;
        ++i;
        ++j;
    }
    return i == ae && j == be;
}

@("md.model.linkLabelEquals")
@safe pure nothrow @nogc
unittest
{
    assert(linkLabelEquals("ref", "ref"));
    assert(linkLabelEquals("Ref-Link", "ref-link"));   // ASCII case-fold
    assert(linkLabelEquals("  ref  ", "ref"));         // outer whitespace
    assert(linkLabelEquals("a \n b", "a b"));          // internal run collapses
    assert(!linkLabelEquals("ab", "a b"));             // a run is not nothing
    assert(!linkLabelEquals("ref", "refs"));
    assert(!linkLabelEquals("ref", ""));
    assert(linkLabelEquals("", "   "));
}

/**
Parses `source` as markdown and returns its structural model. Grammars come from
`registry` (the bundled `markdown` + `markdown-inline`); a missing grammar or a
failed parse yields a `document` with no children (the caller falls back to the
raw view). GC-allocating and `@system` — run once at file load, never per frame.
*/
MdDoc extractMarkdown(ref GrammarRegistry registry, scope const(char)[] source) @system
{
    MdDoc doc;
    doc.source = source;
    doc.root.kind = MdBlockKind.document;
    doc.root.span = Span(0, source.length);

    auto block = registry.grammar("markdown");
    auto inline = registry.grammar("markdown-inline");
    if (block.hasError || inline.hasError)
        return doc;

    auto blockParser = TsParser.create();
    if (blockParser.setLanguage(block.value.language).hasError)
        return doc;

    auto inlineParser = TsParser.create();
    if (inlineParser.setLanguage(inline.value.language).hasError)
        return doc;

    TsError err;
    auto tree = blockParser.parse(source, err);
    if (!tree.valid)
        return doc;

    // Blank the block grammar's `block_continuation` markers (the lazy `> ` on a
    // wrapped quote/list line) in a length-preserving working copy: they live
    // inside a paragraph's inline node, but the inline grammar we re-parse with
    // treats `>` as literal text, so they'd otherwise leak into the rendered
    // prose. Blanking keeps every byte offset valid for both buffers.
    auto cleaned = source.dup;
    blankContinuations(tree.rootNode, cleaned);
    doc.source = cleaned;

    auto ex = Extractor(cleaned, &inlineParser);
    // Definitions first: a reference-style link may sit above the definition
    // it resolves against, so the table must be complete before any inline is
    // parsed.
    ex.collectLinkDefs(tree.rootNode);
    doc.root.children = foldCodeGroups(ex.walkBlocks(tree.rootNode), cleaned);
    doc.linkDefs = ex.linkDefs;
    return doc;
}

/**
Folds VitePress `::: code-group` fences into $(LREF MdBlockKind.codeGroup)
blocks.

The block grammar has no notion of the `:::` container, so it yields the
opener and closer as ordinary paragraphs with the fences loose between
them. Recognising that shape afterwards — rather than teaching the
grammar — keeps this a property of the DOCUMENT MODEL, where the byte
spans are already resolved and every renderer sees the same structure.

Only fences are taken into a group: prose accidentally caught inside one
stays a sibling, so a malformed container degrades to the blocks it was
made of rather than swallowing them. An unclosed opener does the same.
*/
private MdBlock[] foldCodeGroups(MdBlock[] blocks, scope const(char)[] src)
    @safe nothrow
{
    static bool isMarker(in MdBlock b, scope const(char)[] src,
        scope const(char)[] want) @trusted nothrow
    {
        if (b.kind != MdBlockKind.paragraph
            || b.span.end > src.length || b.span.start >= b.span.end)
            return false;
        return strip(src[b.span.start .. b.span.end]) == want;
    }

    // `::: try <runner> {attrs}`: the runner's name and the raw attributes.
    static bool tryMarker(in MdBlock b, scope const(char)[] src, out const(char)[] runner,
        out const(char)[] attrs) @trusted nothrow
    {
        if (b.kind != MdBlockKind.paragraph || b.span.end > src.length || b.span.start >= b.span.end)
            return false;
        auto s = strip(src[b.span.start .. b.span.end]);
        if (s.length < 6 || s[0 .. 3] != ":::")
            return false;
        s = strip(s[3 .. $]);
        if (s.length < 4 || s[0 .. 3] != "try" || (s[3] != ' ' && s[3] != '\t'))
            return false;
        s = strip(s[4 .. $]);
        size_t n;
        while (n < s.length && s[n] != ' ' && s[n] != '\t' && s[n] != '{')
            ++n;
        if (n == 0 || s.length - n > 0 && strip(s[n .. $]).length && strip(s[n .. $])[0] != '{')
            return false;
        runner = s[0 .. n];
        attrs = strip(s[n .. $]);
        return true;
    }

    MdBlock[] outv;
    for (size_t i = 0; i < blocks.length; ++i)
    {
        const(char)[] runner, attrs;
        if (tryMarker(blocks[i], src, runner, attrs))
        {
            // Fences up to the closer: the input, then the expected result.
            MdBlock tb = {kind: MdBlockKind.tryBlock, infoLang: runner, label: attrs};
            size_t j = i + 1;
            bool closed;
            for (; j < blocks.length; ++j)
            {
                if (isMarker(blocks[j], src, ":::"))
                {
                    closed = true;
                    break;
                }
                if (blocks[j].kind != MdBlockKind.codeFence)
                    break;
                tb.children ~= blocks[j];
            }
            if (!closed || !tb.children.length || tb.children.length > 2)
            {
                outv ~= blocks[i]; // not a try block: the blocks stay as they were
                continue;
            }
            tb.span = Span(blocks[i].span.start, blocks[j].span.end);
            outv ~= tb;
            i = j;
            continue;
        }
        if (!isMarker(blocks[i], src, ":::code-group")
            && !isMarker(blocks[i], src, "::: code-group"))
        {
            // Containers may nest inside quotes and list items.
            if (blocks[i].children.length)
                blocks[i].children = foldCodeGroups(blocks[i].children, src);
            outv ~= blocks[i];
            continue;
        }

        // Scan to the closer, collecting fences.
        MdBlock grp = {kind: MdBlockKind.codeGroup, span: blocks[i].span};
        size_t j = i + 1;
        bool closed;
        MdBlock[] strays;
        for (; j < blocks.length; ++j)
        {
            if (isMarker(blocks[j], src, ":::"))
            {
                closed = true;
                break;
            }
            if (blocks[j].kind == MdBlockKind.codeFence)
                grp.children ~= blocks[j];
            else
                strays ~= blocks[j];
        }
        if (!closed || !grp.children.length)
        {
            // Not a container after all: emit what was scanned, unchanged.
            outv ~= blocks[i .. j < blocks.length ? j : blocks.length];
            i = j < blocks.length ? j - 1 : blocks.length;
            continue;
        }
        grp.span = Span(blocks[i].span.start, blocks[j].span.end);
        outv ~= grp;
        outv ~= strays;
        i = j;
    }
    return outv;
}

/**
A fence's body as $(B code): the `codeOmit` continuation prefixes dropped.
`text` borrows the source when nothing is omitted (the common, unquoted
fence); `srcAt` maps a text offset back to its absolute source offset, so
the identity channel stays exact even across dropped ranges.
*/
struct FenceBody
{
    const(char)[] text;
    private const(Span)[] omit;
    private size_t bodyStart;

    /// The absolute source offset of `text[textOff]`.
    size_t srcAt(size_t textOff) const @safe pure nothrow @nogc
    {
        size_t src = bodyStart;
        size_t rem = textOff;
        foreach (o; omit)
        {
            const seg = o.start - src;
            if (rem < seg)
                return src + rem;
            rem -= seg;
            src = o.end;
        }
        return src + rem;
    }
}

/// ditto
/// (`ref const`, not `in`: the result borrows `codeOmit`, which `-preview=in`'s
/// `scope` would reject.)
FenceBody fenceBody(ref const MdBlock fence, const(char)[] source)
    @safe pure nothrow
{
    const lo = fence.codeBody.start;
    const hi = fence.codeBody.end <= source.length
        ? fence.codeBody.end : source.length;
    if (lo >= hi)
        return FenceBody(null, null, lo);
    if (!fence.codeOmit.length)
        return FenceBody(source[lo .. hi], null, lo);
    char[] t;
    size_t at = lo;
    foreach (o; fence.codeOmit)
    {
        if (o.start > at && o.start <= hi)
            t ~= source[at .. o.start];
        at = o.end;
    }
    if (at < hi)
        t ~= source[at .. hi];
    return FenceBody(t, fence.codeOmit, lo);
}

/// The line count of a fence body under $(B the) convention every consumer
/// shares (the row builders, plain and styled alike): a trailing newline
/// closes the last line, it does not open one. Counting it as a line makes
/// heights, group padding, and vertical-scroll clamps disagree by one.
int codeLineCount(scope const(char)[] text) @safe pure nothrow @nogc
{
    int n;
    foreach (char c; text)
        if (c == '\n')
            ++n;
    if (text.length && text[$ - 1] != '\n')
        ++n;
    return n;
}

@("md.model.codeLineCount")
@safe pure nothrow @nogc
unittest
{
    assert(codeLineCount("") == 0);
    assert(codeLineCount("a") == 1);
    assert(codeLineCount("a\n") == 1);
    assert(codeLineCount("a\nb") == 2);
    assert(codeLineCount("a\nb\n") == 2);
}

// `[label]` → `label`. The grammar's `link_label` node includes its brackets.
private const(char)[] trimLabel(return scope const(char)[] s)
    @safe pure nothrow @nogc
    => s.length >= 2 && s[0] == '[' && s[$ - 1] == ']' ? s[1 .. $ - 1] : s;

// The character reference `s` starts with: its bytes, 0 for none, and what it
// says. White space other than a no-break space is a space, and a control
// character, which no text should hand a terminal, is U+FFFD.
private struct Reference { size_t length; string text; }
/// ditto
private Reference referenceText(scope const(char)[] s) @safe pure nothrow
{
    const r = characterReference(s);
    if (!r.length)
        return Reference.init;
    char[8] said;
    size_t n;
    foreach (dchar c; r.chars[0 .. r.count])
        n += encodeScalar(c == '\t' || c == '\n' || c == '\r' ? ' ' : c < ' ' || c >= 0x7F && c < 0xA0 ? '\uFFFD' : c,
            said[n .. $]).written;
    return Reference(r.length, said[0 .. n].idup);
}

// `s` with its character references read: `s` itself when it has none.
private const(char)[] unreferenced(return scope const(char)[] s) @safe pure nothrow
{
    char[] out_;
    size_t from;
    for (size_t i; i < s.length;)
    {
        const r = s[i] == '&' ? referenceText(s[i .. $]) : Reference.init;
        if (!r.length)
        {
            ++i;
            continue;
        }
        out_ ~= s[from .. i];
        out_ ~= r.text;
        from = i += r.length;
    }
    return from ? out_ ~ s[from .. $] : s;
}

@("md.model.unreferenced")
@safe pure nothrow
unittest
{
    static immutable plain = "a & b";
    assert(unreferenced(plain) is plain);
    assert(unreferenced("?a=1&amp;b=2&#38;c") == "?a=1&b=2&c");
    assert(unreferenced("x&#27;[31m&#10;y&nbsp;z") == "x\uFFFD[31m y\u00A0z");
}

// `"title"` / `'title'` / `(title)` → `title`. The grammar keeps the quotes.
private const(char)[] trimTitle(return scope const(char)[] s)
    @safe pure nothrow @nogc
{
    if (s.length < 2)
        return s;
    const a = s[0], b = s[$ - 1];
    if ((a == '"' && b == '"') || (a == '\'' && b == '\'')
        || (a == '(' && b == ')'))
        return s[1 .. $ - 1];
    return s;
}

@("md.model.trimLabelAndTitle")
@safe pure nothrow @nogc
unittest
{
    assert(trimLabel("[ref]") == "ref");
    assert(trimLabel("ref") == "ref");
    assert(trimLabel("[]") == "");
    assert(trimTitle(`"a title"`) == "a title");
    assert(trimTitle("'a'") == "a");
    assert(trimTitle("(a)") == "a");
    assert(trimTitle("bare") == "bare");
}

private void blankContinuations(TSNode n, char[] buf) @trusted nothrow
{
    if (nodeType(n) == "block_continuation")
        foreach (k; nodeStartByte(n) .. nodeEndByte(n))
            if (k < buf.length)
                buf[k] = ' ';
    foreach (i; 0 .. nodeNamedChildCount(n))
        blankContinuations(nodeNamedChild(n, i), buf);
}

// ─────────────────────────────────────────────────────────────────────────────

private struct Extractor
{
    const(char)[] source;
    TsParser* inlineParser;
    /// Filled by the block walk (`link_reference_definition`), consumed by the
    /// resolution pass `extractMarkdown` runs afterwards.
    MdLinkDef[] linkDefs;

    const(char)[] textOf(TSNode n) @trusted nothrow
        => source[nodeStartByte(n) .. nodeEndByte(n)];

    // The first named child of `n` whose type is `type`, or a sentinel `found`
    // flag = false. (`TSNode` is a POD with no null we can test portably, so the
    // caller checks `found`.)
    bool firstChild(TSNode n, string type, out TSNode child) @trusted nothrow
    {
        foreach (i; 0 .. nodeNamedChildCount(n))
        {
            auto c = nodeNamedChild(n, i);
            if (nodeType(c) == type)
            {
                child = c;
                return true;
            }
        }
        return false;
    }

    // Walk block-level children of `parent`, splicing `section` wrappers away so
    // the result is the document's blocks in reading order.
    MdBlock[] walkBlocks(TSNode parent) @trusted nothrow
    {
        MdBlock[] blocks;
        foreach (i; 0 .. nodeNamedChildCount(parent))
        {
            auto ch = nodeNamedChild(parent, i);
            const t = nodeType(ch);
            switch (t)
            {
            case "section":
                blocks ~= walkBlocks(ch); // transparent — sections just nest headings
                break;
            case "atx_heading":
            case "setext_heading":
                blocks ~= heading(ch, t == "setext_heading");
                break;
            case "paragraph":
                blocks ~= para(ch);
                break;
            case "fenced_code_block":
            case "indented_code_block":
                blocks ~= codeFence(ch);
                break;
            case "block_quote":
                blocks ~= quote(ch);
                break;
            case "list":
                blocks ~= list(ch);
                break;
            case "thematic_break":
                blocks ~= MdBlock(kind: MdBlockKind.thematicBreak, span: extent(ch));
                break;
            case "pipe_table":
                blocks ~= table(ch);
                break;
            case "html_block":
                blocks ~= MdBlock(kind: MdBlockKind.htmlBlock, span: extent(ch));
                break;
            // link_reference_definition (incl. footnote defs) render nothing —
            // reference definitions are invisible in a rendered preview. Their
            // label/dest/title was already harvested by `collectLinkDefs`
            // before this walk, which is what lets a reference-style link
            // resolve against a definition written BELOW it.
            default:
                break;
            }
        }
        return blocks;
    }

    Span extent(TSNode n) @trusted nothrow
        => Span(nodeStartByte(n), nodeEndByte(n));

    /**
    Harvest every `[label]: dest "title"` in the tree, depth-first.

    Runs BEFORE the block walk, because a reference-style link may be written
    above the definition it resolves against — so by the time any inline is
    parsed, the whole table must already be known. Recursive because
    definitions nest inside quotes and list items, not just at top level.

    A definition missing a label or a destination is not one; it is skipped
    rather than recorded as a label resolving to nothing.
    */
    void collectLinkDefs(TSNode n) @trusted nothrow
    {
        if (nodeType(n) == "link_reference_definition")
        {
            TSNode label, dest;
            if (firstChild(n, "link_label", label)
                && firstChild(n, "link_destination", dest))
            {
                MdLinkDef d = {
                    label: trimLabel(textOf(label)),
                    dest: unreferenced(textOf(dest)),
                };
                TSNode title;
                if (firstChild(n, "link_title", title))
                    d.title = unreferenced(trimTitle(textOf(title)));
                linkDefs ~= d;
            }
            return; // nothing inside a definition is a definition
        }
        foreach (i; 0 .. nodeNamedChildCount(n))
            collectLinkDefs(nodeNamedChild(n, i));
    }

    // The first definition matching `label`, or null. First wins, which is
    // CommonMark's rule for a repeated label.
    const(MdLinkDef)* lookupDef(scope const(char)[] label) @trusted nothrow
    {
        foreach (ref const d; linkDefs)
            if (linkLabelEquals(d.label, label))
                return &d;
        return null;
    }

    MdBlock heading(TSNode n, bool setext) @trusted nothrow
    {
        MdBlock b = {kind: MdBlockKind.heading, span: extent(n)};
        // Level: an atx_hN_marker child, or a setext_hN_underline (h1/h2 only).
        foreach (i; 0 .. nodeNamedChildCount(n))
        {
            const ct = nodeType(nodeNamedChild(n, i)); // e.g. "atx_h3_marker"
            if (ct.length == 13 && ct[0 .. 5] == "atx_h" && ct[6] == '_' && ct[7 .. $] == "marker")
            {
                b.level = cast(ubyte)(ct[5] - '0');
                break;
            }
            if (ct == "setext_h1_underline")
                b.level = 1;
            else if (ct == "setext_h2_underline")
                b.level = 2;
        }
        if (b.level == 0)
            b.level = 1;
        // Content: the `inline` child (atx) or the paragraph's inline (setext).
        TSNode host = n, inl;
        if (setext && firstChild(n, "paragraph", host)) {}
        if (firstChild(host, "inline", inl))
            b.inlines = parseInline(nodeStartByte(inl), nodeEndByte(inl));
        return b;
    }

    MdBlock para(TSNode n) @trusted nothrow
    {
        MdBlock b = {kind: MdBlockKind.paragraph, span: extent(n)};
        TSNode inl;
        if (firstChild(n, "inline", inl))
            b.inlines = parseInline(nodeStartByte(inl), nodeEndByte(inl));
        return b;
    }

    MdBlock codeFence(TSNode n) @trusted nothrow
    {
        MdBlock b = {kind: MdBlockKind.codeFence, span: extent(n)};
        TSNode info, lang, body;
        if (firstChild(n, "info_string", info))
        {
            if (firstChild(info, "language", lang))
            {
                b.infoLang = textOf(lang);
                // The info-string remainder after the language (e.g. "[file.d]").
                const rest = source[nodeEndByte(lang) .. nodeEndByte(info)];
                b.label = strip(rest);
            }
            else
                b.infoLang = strip(textOf(info));
        }
        if (firstChild(n, "code_fence_content", body))
            b.codeBody = extent(body);
        else if (nodeType(n) == "indented_code_block")
            // An `indented_code_block` has no `code_fence_content` child — its
            // content is the block itself. Without this it rendered as an empty
            // box with the text dropped on the floor.
            b.codeBody = b.span;
        else
            // An EMPTY fenced block also has no content child; the indented
            // fallback would render the raw fence markers inside the panel.
            // A zero-length span at the block keeps a stable, unique anchor
            // (copy hit ids, code-group tabs key on `codeBody.start`).
            b.codeBody = Span(b.span.start, b.span.start);

        // A QUOTED fence's body lines carry `block_continuation` prefixes
        // (`> `, blanked to spaces in the working copy); record their exact
        // ranges so `fenceBody` can drop them.
        void continuations(TSNode m) @trusted nothrow
        {
            if (nodeType(m) == "block_continuation")
            {
                const s = nodeStartByte(m), e = nodeEndByte(m);
                if (s >= b.codeBody.start && e <= b.codeBody.end)
                    b.codeOmit ~= Span(s, e);
            }
            foreach (i; 0 .. nodeNamedChildCount(m))
                continuations(nodeNamedChild(m, i));
        }

        continuations(n);
        return b;
    }

    MdBlock quote(TSNode n) @trusted nothrow
    {
        MdBlock b = {kind: MdBlockKind.blockQuote, span: extent(n)};
        b.children = walkBlocks(n);
        return b;
    }

    MdBlock list(TSNode n) @trusted nothrow
    {
        MdBlock b = {kind: MdBlockKind.list, span: extent(n)};
        foreach (i; 0 .. nodeNamedChildCount(n))
        {
            auto ch = nodeNamedChild(n, i);
            if (nodeType(ch) == "list_item")
                b.children ~= listItem(ch);
        }
        if (b.children.length)
            b.ordered = b.children[0].ordered;
        return b;
    }

    MdBlock listItem(TSNode n) @trusted nothrow
    {
        MdBlock b = {kind: MdBlockKind.listItem, span: extent(n)};
        foreach (i; 0 .. nodeNamedChildCount(n))
        {
            auto ch = nodeNamedChild(n, i);
            switch (nodeType(ch))
            {
            case "list_marker_dot":
            case "list_marker_parenthesis":
                b.ordered = true;
                break;
            case "list_marker_minus":
            case "list_marker_plus":
            case "list_marker_star":
                b.ordered = false;
                break;
            case "task_list_marker_checked":
                b.checkbox = 1;
                break;
            case "task_list_marker_unchecked":
                b.checkbox = 0;
                break;
            default:
                break;
            }
        }
        b.children = walkBlocks(n); // markers are skipped by walkBlocks
        return b;
    }

    MdBlock table(TSNode n) @trusted nothrow
    {
        MdBlock b = {kind: MdBlockKind.table, span: extent(n)};
        foreach (i; 0 .. nodeNamedChildCount(n))
        {
            auto row = nodeNamedChild(n, i);
            const rt = nodeType(row);
            if (rt == "pipe_table_header" || rt == "pipe_table_row")
                b.children ~= tableRow(row);
            else if (rt == "pipe_table_delimiter_row")
                // The `|---|:--:|---:|` row carries no content, but its cells'
                // leading/trailing `:` encode per-column alignment.
                b.aligns = parseAligns(textOf(row));
        }
        return b;
    }

    MdBlock tableRow(TSNode n) @trusted nothrow
    {
        MdBlock b = {kind: MdBlockKind.tableRow, span: extent(n)};
        foreach (i; 0 .. nodeNamedChildCount(n))
        {
            auto cell = nodeNamedChild(n, i);
            if (nodeType(cell) == "pipe_table_cell")
            {
                MdBlock c = {kind: MdBlockKind.tableCell, span: extent(cell)};
                c.inlines = unescapePipes(parseInline(nodeStartByte(cell), nodeEndByte(cell)));
                b.children ~= c;
            }
        }
        return b;
    }

    /*
    In a table cell `\|` is a pipe, inside a code span too (GFM §4.10): the
    cell is split on unescaped pipes before its inlines are parsed, and a code
    span does not process escapes. The spans are source slices, so a code span
    is cut around each such backslash; the escape outside one is the parser's
    `backslash_escape`, dropped by `walkInline`.
    */
    MdInline[] unescapePipes(MdInline[] inls) @safe nothrow
    {
        MdInline[] out_;
        foreach (inl; inls)
        {
            if (inl.kind != MdInlineKind.codeSpan)
            {
                inl.children = unescapePipes(inl.children);
                out_ ~= inl;
                continue;
            }
            size_t from = inl.span.start;
            foreach (i; inl.span.start .. inl.span.end)
                if (source[i] == '\\' && i + 1 < inl.span.end && source[i + 1] == '|')
                {
                    if (i > from)
                        out_ ~= MdInline(kind: MdInlineKind.codeSpan, span: Span(from, i));
                    from = i + 1;
                }
            out_ ~= MdInline(kind: MdInlineKind.codeSpan, span: Span(from, inl.span.end));
        }
        return out_;
    }

    // Parse the source slice `[lo, hi)` with markdown-inline and return the
    // resolved inline spans in absolute (document) byte coordinates.
    MdInline[] parseInline(size_t lo, size_t hi) @trusted nothrow
    {
        if (hi <= lo)
            return null;
        TsError err;
        auto tree = inlineParser.parse(source[lo .. hi], err);
        if (!tree.valid)
            return [MdInline(kind: MdInlineKind.text, span: Span(lo, hi))];
        MdInline[] out_;
        walkInline(tree.rootNode, lo, 0, hi - lo, out_);
        return out_;
    }

    // Walk the inline container `n` (an `inline` node, or an emphasis/link inner
    // range), covering `[clo, chi)` (slice-relative) with text gaps between named
    // children. `base` is the document offset added to every emitted span.
    void walkInline(TSNode n, size_t base, size_t clo, size_t chi, ref MdInline[] out_) @trusted nothrow
    {
        size_t cur = clo;
        void gap(size_t upto)
        {
            if (upto > cur)
            {
                out_ ~= MdInline(kind: MdInlineKind.text, span: Span(base + cur, base + upto));
                cur = upto;
            }
        }

        foreach (i; 0 .. nodeNamedChildCount(n))
        {
            auto ch = nodeNamedChild(n, i);
            const cs = nodeStartByte(ch), ce = nodeEndByte(ch), t = nodeType(ch);
            if (cs < clo || ce > chi || ce <= cur) // delimiter outside content, or already covered
                continue;
            gap(cs);
            switch (t)
            {
            case "emphasis":
                out_ ~= styled(ch, MdInlineKind.emphasis, base);
                cur = ce;
                break;
            case "strong_emphasis":
                out_ ~= styled(ch, MdInlineKind.strong, base);
                cur = ce;
                break;
            case "strikethrough":
                out_ ~= styled(ch, MdInlineKind.strikethrough, base);
                cur = ce;
                break;
            case "code_span":
                out_ ~= codeSpan(ch, base);
                cur = ce;
                break;
            case "inline_link":
                out_ ~= link(ch, base);
                cur = ce;
                break;
            // The three reference forms. Each carries no destination of its
            // own: `linkRef` records the label it must resolve against, and
            // the pass in `extractMarkdown` fills `linkDest` once every
            // definition is known (a definition may follow its use). One that
            // never resolves is rewritten back to literal text there.
            case "full_reference_link":
            case "collapsed_reference_link":
            case "shortcut_link":
                out_ ~= linkRef(ch, base);
                cur = ce;
                break;
            case "image":
                out_ ~= image(ch, base);
                cur = ce;
                break;
            case "uri_autolink":
                // `<https://x>` — strip the angle brackets; the visible text is
                // the URL itself (a `text` child), the destination the same URL.
                const inner = Span(base + cs + 1, base + ce - 1);
                MdInline al = {kind: MdInlineKind.link, span: inner,
                    linkDest: source[base + cs + 1 .. base + ce - 1]};
                al.children ~= MdInline(kind: MdInlineKind.text, span: inner);
                out_ ~= al;
                cur = ce;
                break;
            case "hard_line_break":
                out_ ~= MdInline(kind: MdInlineKind.lineBreak, span: Span(base + cs, base + ce));
                cur = ce;
                break;
            case "block_continuation":
                cur = ce; // a quote/list continuation marker — render nothing
                break;
            case "backslash_escape":
                // `\*` is a literal `*` (CommonMark §2.4): the backslash goes.
                cur = cs + 1;
                gap(ce);
                break;
            case "entity_reference":
            case "numeric_character_reference":
                out_ ~= withReferences(Span(base + cs, base + ce));
                cur = ce;
                break;
            // html_tag, unknown → render their bytes literally.
            default:
                gap(ce);
                break;
            }
        }
        gap(chi);
    }

    // `span` as text and the character references in it.
    MdInline[] withReferences(Span span) @safe nothrow
    {
        MdInline[] out_;
        size_t from = span.start;
        void upTo(size_t end)
        {
            if (from < end)
                out_ ~= MdInline(kind: MdInlineKind.text, span: Span(from, end));
        }
        for (size_t i = span.start; i < span.end;)
        {
            const said = referenceText(source[i .. span.end]);
            if (!said.length)
            {
                ++i;
                continue;
            }
            upTo(i);
            out_ ~= MdInline(kind: MdInlineKind.reference, span: Span(i, i + said.length), text: said.text);
            from = i += said.length;
        }
        upTo(span.end);
        return out_;
    }

    // A delimited container (emphasis/strong/strikethrough): the content lies
    // between the leading and trailing `*_delimiter` children.
    MdInline styled(TSNode n, MdInlineKind kind, size_t base) @trusted nothrow
    {
        const inner = trimDelims(n);
        MdInline s = {kind: kind, span: Span(base + inner.start, base + inner.end)};
        walkInline(n, base, inner.start, inner.end, s.children);
        return s;
    }

    MdInline codeSpan(TSNode n, size_t base) @trusted nothrow
    {
        const inner = trimDelims(n);
        return MdInline(kind: MdInlineKind.codeSpan,
            span: Span(base + inner.start, base + inner.end));
    }

    MdInline link(TSNode n, size_t base) @trusted nothrow
    {
        MdInline s = {kind: MdInlineKind.link, span: Span(base + nodeStartByte(n),
                base + nodeEndByte(n))};
        TSNode dest;
        if (firstChild(n, "link_destination", dest))
            s.linkDest = unreferenced(source[base + nodeStartByte(dest) .. base + nodeEndByte(dest)]);
        TSNode txt;
        if (firstChild(n, "link_text", txt))
            walkInline(txt, base, nodeStartByte(txt), nodeEndByte(txt), s.children);
        TSNode title;
        if (firstChild(n, "link_title", title))
            s.linkTitle = unreferenced(trimTitle(source[base + nodeStartByte(title)
                .. base + nodeEndByte(title)]));
        return s;
    }

    /**
    A reference-style link — `[text][label]`, `[label][]`, or `[label]` —
    resolved against the definitions harvested up front.

    The lookup label is the explicit `link_label` when the form has one, else
    the link text itself (the collapsed and shortcut forms name themselves).
    The visible label is always `link_text`, walked recursively, so nested
    emphasis/code inside it renders exactly as it does in an inline link.

    An UNRESOLVED label is not a link: CommonMark renders it as the literal
    text that was typed, brackets included, and so does this. That is also why
    a GitHub callout marker survives — `[!NOTE]` parses as a shortcut link, has
    no definition, and comes back out as the text `[!NOTE]`.
    */
    MdInline linkRef(TSNode n, size_t base) @trusted nothrow
    {
        const whole = Span(base + nodeStartByte(n), base + nodeEndByte(n));
        TSNode txt;
        const haveText = firstChild(n, "link_text", txt);

        TSNode labelNode;
        const(char)[] label = firstChild(n, "link_label", labelNode)
            ? trimLabel(source[base + nodeStartByte(labelNode)
                .. base + nodeEndByte(labelNode)])
            : haveText
                ? source[base + nodeStartByte(txt) .. base + nodeEndByte(txt)]
                : "";

        auto def = lookupDef(label);
        if (def is null)
            return MdInline(kind: MdInlineKind.text, span: whole);

        MdInline s = {kind: MdInlineKind.link, span: whole,
            linkDest: def.dest, linkTitle: def.title};
        if (haveText)
            walkInline(txt, base, nodeStartByte(txt), nodeEndByte(txt), s.children);
        return s;
    }

    MdInline image(TSNode n, size_t base) @trusted nothrow
    {
        MdInline s = {kind: MdInlineKind.image, span: Span(base + nodeStartByte(n),
                base + nodeEndByte(n))};
        TSNode dest;
        if (firstChild(n, "link_destination", dest))
        {
            s.linkDest = unreferenced(source[base + nodeStartByte(dest) .. base + nodeEndByte(dest)]);
            TSNode title;
            if (firstChild(n, "link_title", title))
                s.linkTitle = unreferenced(trimTitle(source[base + nodeStartByte(title)
                    .. base + nodeEndByte(title)]));
        }
        TSNode alt;
        const haveAlt = firstChild(n, "image_description", alt);
        if (haveAlt)
            s.children ~= withReferences(Span(base + nodeStartByte(alt), base + nodeEndByte(alt)));
        // A REFERENCE image (`![alt][label]`, `![label][]`, `![label]`) has no
        // destination of its own — the grammar folds those forms into hidden
        // rules under this same `image` node, so they arrive here with a
        // `link_label` (or none, for the shortcut form) instead. Resolve them
        // against the same table the links use. Unlike a link, an unresolved
        // image still renders its alt text rather than degrading to literal
        // source: the alt IS the fallback an image is supposed to have.
        if (s.linkDest.length == 0)
        {
            TSNode labelNode;
            const(char)[] label = firstChild(n, "link_label", labelNode)
                ? trimLabel(source[base + nodeStartByte(labelNode)
                    .. base + nodeEndByte(labelNode)])
                : haveAlt
                    ? source[base + nodeStartByte(alt) .. base + nodeEndByte(alt)]
                    : "";
            if (auto def = lookupDef(label))
            {
                s.linkDest = def.dest;
                s.linkTitle = def.title;
            }
        }
        return s;
    }

    // The content extent of a delimited node: its byte range minus the leading
    // and trailing `*_delimiter` children. Slice-relative when `base` handling is
    // done by the caller; here we return absolute-to-the-node coordinates.
    Span trimDelims(TSNode n) @trusted nothrow
    {
        size_t lo = nodeStartByte(n), hi = nodeEndByte(n);
        const cnt = nodeNamedChildCount(n);
        foreach (i; 0 .. cnt) // leading
        {
            auto ch = nodeNamedChild(n, i);
            if (isDelim(nodeType(ch)) && nodeStartByte(ch) == lo)
                lo = nodeEndByte(ch);
            else
                break;
        }
        foreach_reverse (i; 0 .. cnt) // trailing
        {
            auto ch = nodeNamedChild(n, i);
            if (isDelim(nodeType(ch)) && nodeEndByte(ch) == hi)
                hi = nodeStartByte(ch);
            else
                break;
        }
        return hi >= lo ? Span(lo, hi) : Span(lo, lo);
    }
}

// Parse a `pipe_table_delimiter_row`'s raw text (`|:---|:--:|---:|`) into one
// `ColAlign` per column: split on `|`, drop the empty edges from the outer pipes,
// then read each segment's leading/trailing `:`.
private ColAlign[] parseAligns(const(char)[] row) @safe pure nothrow
{
    ColAlign[] aligns;
    size_t i;
    while (i <= row.length)
    {
        // Next segment [s, e) up to the following `|` (or end of row).
        const s = i;
        while (i < row.length && row[i] != '|')
            ++i;
        const seg = strip(row[s .. i]);
        // Skip the empty edges produced by leading/trailing pipes.
        if (seg.length)
        {
            const lead = seg[0] == ':';
            const trail = seg[$ - 1] == ':';
            aligns ~= lead && trail ? ColAlign.center
                : lead ? ColAlign.left
                : trail ? ColAlign.right
                : ColAlign.none;
        }
        if (i == row.length)
            break;
        ++i; // step past the `|`
    }
    return aligns;
}

private bool isDelim(const(char)[] t) @safe pure nothrow @nogc
{
    // "emphasis_delimiter", "code_span_delimiter", …
    return t.length > 10 && t[$ - 10 .. $] == "_delimiter";
}

private const(char)[] strip(const(char)[] s) @safe pure nothrow @nogc
{
    size_t a, b = s.length;
    while (a < b && (s[a] == ' ' || s[a] == '\t')) ++a;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\n')) --b;
    return s[a .. b];
}

// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    // Parse `src` and return its document blocks (grammar-bundle gated).
    private MdDoc extractForTest(string src) @system
    {
        import std.process : environment;
        import sparkles.test_runner.skip : skipTest;

        if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
            skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");
        auto registry = GrammarRegistry.fromEnvironment();
        return extractMarkdown(registry, src);
    }

    // Text of a block's inline spans concatenated (leaf text/codeSpan only).
    private string inlineText(in MdDoc d, in MdBlock b) @safe
    {
        string s;
        foreach (inl; b.inlines)
            s ~= d.source[inl.span.start .. inl.span.end];
        return s;
    }
}

@("md.model.headings")
@system
unittest
{
    auto d = extractForTest("# One\n\n## Two\n\n### Three\n");
    auto h = d.root.children;
    assert(h.length == 3);
    assert(h[0].kind == MdBlockKind.heading && h[0].level == 1);
    assert(h[1].level == 2 && h[2].level == 3);
    assert(inlineText(d, h[0]) == "One");
    assert(inlineText(d, h[2]) == "Three");
}

@("md.model.inline.emphasisStrongCode")
@system
unittest
{
    auto d = extractForTest("a **b** _c_ `x` ~~y~~\n");
    auto p = d.root.children[0];
    assert(p.kind == MdBlockKind.paragraph);
    MdInlineKind[] kinds;
    foreach (inl; p.inlines)
        kinds ~= inl.kind;
    import std.algorithm.searching : canFind;
    assert(kinds.canFind(MdInlineKind.strong));
    assert(kinds.canFind(MdInlineKind.emphasis));
    assert(kinds.canFind(MdInlineKind.codeSpan));
    assert(kinds.canFind(MdInlineKind.strikethrough));
    // strong content excludes the ** delimiters
    foreach (inl; p.inlines)
        if (inl.kind == MdInlineKind.strong)
            assert(d.source[inl.span.start .. inl.span.end] == "b");
}

@("md.model.codeFence.langAndBody")
@system
unittest
{
    auto d = extractForTest("```d [file.d]\nvoid main() {}\n```\n\n```ansi\nx\n```\n");
    auto blocks = d.root.children;
    assert(blocks.length == 2);
    assert(blocks[0].kind == MdBlockKind.codeFence);
    assert(blocks[0].infoLang == "d");
    assert(blocks[0].label == "[file.d]");
    assert(d.source[blocks[0].codeBody.start .. blocks[0].codeBody.end] == "void main() {}\n");
    assert(blocks[1].infoLang == "ansi");
}

@("md.model.codeGroup.foldsFencesAndKeepsLabels")
@system
unittest
{
    // VitePress's code group: an opener, labelled fences, a closer. The
    // grammar sees three paragraphs and two fences; the model sees one
    // group whose children are the fences, labels intact for the tabs.
    auto d = extractForTest(
        "::: code-group\n\n```js [config.js]\nexport default {}\n```\n\n"
        ~ "```ts [config.ts]\nexport default {}\n```\n\n:::\n\nafter\n");
    auto blocks = d.root.children;
    assert(blocks[0].kind == MdBlockKind.codeGroup);
    assert(blocks[0].children.length == 2);
    assert(blocks[0].children[0].infoLang == "js");
    assert(blocks[0].children[0].label == "[config.js]");
    assert(blocks[0].children[1].label == "[config.ts]");
    // The group's span covers opener through closer, so a fold or a hit id
    // can address the whole container.
    assert(d.source[blocks[0].span.start .. blocks[0].span.start + 3] == ":::");
    // What follows the container is untouched.
    assert(blocks[1].kind == MdBlockKind.paragraph);
    assert(blocks.length == 2, "the markers are consumed, not emitted");
}

/// FXT1: `::: try <runner> {attrs}` folds its input fence and its expected
/// result into one block; a malformed one stays the blocks it was made of.
@("md.model.tryBlock")
@system
unittest
{
    import std.algorithm.searching : any;

    auto d = extractForTest("intro\n\n::: try fileset {tree=tutorial}\n\n```fileset\nsrc/** # all\n```\n\n"
        ~ "```tree\nsrc/\n```\n\n:::\n\nafter\n");
    const blocks = d.root.children;
    assert(blocks.length == 3, "intro, the block, after");
    const tb = blocks[1];
    assert(tb.kind == MdBlockKind.tryBlock && tb.infoLang == "fileset" && tb.label == "{tree=tutorial}");
    assert(tb.children.length == 2 && tb.children[0].infoLang == "fileset" && tb.children[1].infoLang == "tree");
    assert(d.source[tb.span.start .. tb.span.start + 3] == ":::");

    auto plain = extractForTest("::: try d\n\n```d\nvoid main() {}\n```\n\n:::\n");
    assert(plain.root.children.length == 1 && plain.root.children[0].label == "");

    // No runner, prose inside, or no closer: not a try block.
    foreach (src; ["::: try\n\n```d\nx\n```\n\n:::\n", "::: try d\n\nprose\n\n```d\nx\n```\n\n:::\n",
        "::: try d\n\n```d\nx\n```\n"])
        assert(!extractForTest(src).root.children.any!(b => b.kind == MdBlockKind.tryBlock), src);
}

@("md.model.codeGroup.degradesRatherThanSwallows")
@system
unittest
{
    import std.algorithm.searching : any;

    // An unclosed opener is not a container: every block stays where it
    // was, so a typo cannot make the rest of the document disappear.
    auto open = extractForTest("::: code-group\n\n```d\nx\n```\n\ntail\n");
    assert(open.root.children.length == 3);
    assert(!open.root.children.any!(b => b.kind == MdBlockKind.codeGroup));

    // A closed container with no fences is likewise left alone.
    auto empty = extractForTest("::: code-group\n\njust prose\n\n:::\n");
    assert(!empty.root.children.any!(b => b.kind == MdBlockKind.codeGroup));

    // Prose caught between fences stays a sibling rather than being
    // swallowed into the group.
    auto mixed = extractForTest(
        "::: code-group\n\n```d\nx\n```\n\nstray\n\n```c\ny\n```\n\n:::\n");
    auto grp = mixed.root.children[0];
    assert(grp.kind == MdBlockKind.codeGroup && grp.children.length == 2);
    assert(mixed.root.children[1].kind == MdBlockKind.paragraph);
}

@("md.model.lists.nestedAndTasks")
@system
unittest
{
    auto d = extractForTest("- a\n- b\n  - c\n\n1. one\n2. two\n\n- [ ] todo\n- [x] done\n");
    auto blocks = d.root.children;
    // bulleted list, ordered list, task list
    auto ul = blocks[0];
    assert(ul.kind == MdBlockKind.list && !ul.ordered);
    assert(ul.children.length == 2);
    // second item nests a sub-list
    import std.algorithm.searching : any;
    assert(ul.children[1].children.any!(c => c.kind == MdBlockKind.list));

    auto ol = blocks[1];
    assert(ol.kind == MdBlockKind.list && ol.ordered);

    auto tl = blocks[2];
    assert(tl.children[0].checkbox == 0);
    assert(tl.children[1].checkbox == 1);
}

@("md.model.quoteAndRule")
@system
unittest
{
    auto d = extractForTest("> quoted\n> more\n\n---\n");
    auto blocks = d.root.children;
    assert(blocks[0].kind == MdBlockKind.blockQuote);
    assert(blocks[0].children.length >= 1);
    assert(blocks[1].kind == MdBlockKind.thematicBreak);
}

@("md.model.table")
@system
unittest
{
    auto d = extractForTest("| a | b |\n|---|---|\n| 1 | 2 |\n");
    auto t = d.root.children[0];
    assert(t.kind == MdBlockKind.table);
    assert(t.children.length == 2);        // header + one body row (delimiter row skipped)
    assert(t.children[0].kind == MdBlockKind.tableRow);
    assert(t.children[0].children.length == 2); // two cells
    import std.string : strip;
    assert(inlineText(d, t.children[0].children[0]).strip == "a");
}

/// A cell's `\|` is a pipe, in a code span and in text alike; a backslash
/// escape elsewhere drops its backslash.
@("md.model.table.escapedPipe")
@system
unittest
{
    import std.string : strip;

    auto d = extractForTest("| a | b |\n|---|---|\n| `p \\|\\| q` | x \\| y |\n\n\\*not em\\*\n");
    auto row = d.root.children[0].children[1];
    assert(inlineText(d, row.children[0]).strip == "p || q", inlineText(d, row.children[0]));
    foreach (inl; row.children[0].inlines)
        if (inl.span.end > inl.span.start && d.source[inl.span.start] != ' ')
            assert(inl.kind == MdInlineKind.codeSpan);
    assert(inlineText(d, row.children[1]).strip == "x | y", inlineText(d, row.children[1]));
    assert(inlineText(d, d.root.children[1]) == "*not em*", inlineText(d, d.root.children[1]));
}

@("md.model.table.alignment")
@system
unittest
{
    auto d = extractForTest("| a | b | c | d |\n|:--|:-:|--:|---|\n| 1 | 2 | 3 | 4 |\n");
    auto t = d.root.children[0];
    assert(t.kind == MdBlockKind.table);
    assert(t.aligns == [ColAlign.left, ColAlign.center, ColAlign.right, ColAlign.none]);
}

@("md.model.references")
@system
unittest
{
    enum source = "Last&nbsp;words, &nosuch; and `&amp;`, *a&lt;b*, [t](x?a&amp;b \"q&quot;\"), ![a&gt;b](i.png), \\&amp;\n";
    auto d = extractForTest(source);
    auto p = d.root.children[0].inlines;
    assert(p[0].kind == MdInlineKind.text && d.source[p[0].span.start .. p[0].span.end] == "Last");
    assert(p[1].kind == MdInlineKind.reference && p[1].text == "\u00A0");
    assert(d.source[p[1].span.start .. p[1].span.end] == "&nbsp;");
    size_t references;
    void walk(in MdInline[] list)
    {
        foreach (ref const i; list)
        {
            references += i.kind == MdInlineKind.reference;
            if (i.kind == MdInlineKind.link)
                assert(i.linkDest == "x?a&b" && i.linkTitle == "q\"");
            walk(i.children);
        }
    }
    walk(p);
    // Not the unknown one, the one in code, nor the escaped one.
    assert(references == 3);
}

@("md.model.linkAndImage")
@system
unittest
{
    auto d = extractForTest("see [text](http://x) and ![alt](img.png)\n");
    auto p = d.root.children[0];
    MdInline* linkP, imgP;
    foreach (ref inl; p.inlines)
    {
        if (inl.kind == MdInlineKind.link) linkP = &inl;
        if (inl.kind == MdInlineKind.image) imgP = &inl;
    }
    assert(linkP !is null && linkP.linkDest == "http://x");
    assert(imgP !is null && imgP.linkDest == "img.png");
}

@("md.model.autolink")
@system
unittest
{
    // `<url>` autolink: brackets stripped, dest == visible text (the URL).
    auto d = extractForTest("see <http://example.com/x> now\n");
    auto p = d.root.children[0];
    MdInline* a;
    foreach (ref inl; p.inlines)
        if (inl.kind == MdInlineKind.link) a = &inl;
    assert(a !is null);
    assert(a.linkDest == "http://example.com/x", a.linkDest);
    assert(a.children.length == 1 && a.children[0].kind == MdInlineKind.text);
    assert(d.source[a.children[0].span.start .. a.children[0].span.end] == "http://example.com/x");
}

@("md.model.linkTitle")
@system
unittest
{
    auto d = extractForTest(`see [text](http://x "The title") now` ~ "\n");
    auto p = d.root.children[0];
    MdInline* a;
    foreach (ref inl; p.inlines)
        if (inl.kind == MdInlineKind.link) a = &inl;
    assert(a !is null);
    assert(a.linkDest == "http://x", a.linkDest);
    assert(a.linkTitle == "The title", a.linkTitle);
}

version (unittest)
{
    // The first link inline in the document's first paragraph, or null.
    private const(MdInline)* firstLink(in MdDoc d) @safe
    {
        foreach (ref inl; d.root.children[0].inlines)
            if (inl.kind == MdInlineKind.link)
                return &inl;
        return null;
    }
}

/// The three reference forms all resolve against the definition table, and the
/// definition may be written BELOW the paragraph that uses it.
@("md.model.referenceLink.forms")
@system
unittest
{
    auto d = extractForTest(
        "a [full reference][ref], a [collapsed][], and a [shortcut].\n"
        ~ "\n"
        ~ "[ref]: http://example.com/ref\n"
        ~ "[collapsed]: http://example.com/collapsed\n"
        ~ "[shortcut]: http://example.com/shortcut\n");

    assert(d.linkDefs.length == 3, "every definition is collected");

    const(MdInline)*[] links;
    foreach (ref inl; d.root.children[0].inlines)
        if (inl.kind == MdInlineKind.link)
            links ~= &inl;
    assert(links.length == 3, "all three forms became links");
    assert(links[0].linkDest == "http://example.com/ref", links[0].linkDest);
    assert(links[1].linkDest == "http://example.com/collapsed", links[1].linkDest);
    assert(links[2].linkDest == "http://example.com/shortcut", links[2].linkDest);

    // The visible label is the link TEXT, not the lookup label.
    assert(d.source[links[0].children[0].span.start
        .. links[0].children[0].span.end] == "full reference");
}

/// A definition's title travels with the destination, and label matching is
/// CommonMark-normalized (case-insensitive, whitespace-collapsing).
@("md.model.referenceLink.titleAndLabelFolding")
@system
unittest
{
    auto d = extractForTest(
        "see [text][Ref  Link] now\n\n"
        ~ `[ref link]: http://x "Ref title"` ~ "\n");
    auto a = firstLink(d);
    assert(a !is null, "the label matched despite case and spacing");
    assert(a.linkDest == "http://x", a.linkDest);
    assert(a.linkTitle == "Ref title", a.linkTitle);
}

/// Nested inline formatting inside a reference label survives, exactly as it
/// does inside an inline link's text.
@("md.model.referenceLink.formattedLabel")
@system
unittest
{
    auto d = extractForTest(
        "see [**bold** `code` *note*][ref] now\n\n[ref]: http://x\n");
    auto a = firstLink(d);
    assert(a !is null);
    MdInlineKind[] kinds;
    foreach (ref c; a.children)
        if (c.kind != MdInlineKind.text)
            kinds ~= c.kind;
    assert(kinds == [MdInlineKind.strong, MdInlineKind.codeSpan,
        MdInlineKind.emphasis], "the label keeps its nested spans");
}

/// An unresolved label is NOT a link: CommonMark renders the literal source,
/// brackets included. This is also what keeps a `[!NOTE]` callout marker —
/// which parses as a shortcut link — from becoming a bogus empty-href link.
@("md.model.referenceLink.undefinedDegradesToText")
@system
unittest
{
    auto d = extractForTest("see [not defined][missing] and [!NOTE] now\n");
    foreach (ref inl; d.root.children[0].inlines)
        assert(inl.kind != MdInlineKind.link,
            "an undefined label must not become a link");

    // The bytes survive verbatim, brackets and all.
    string s;
    foreach (ref inl; d.root.children[0].inlines)
        s ~= d.source[inl.span.start .. inl.span.end];
    import std.algorithm.searching : canFind;
    assert(s.canFind("[not defined][missing]"), s);
    assert(s.canFind("[!NOTE]"), s);
}

/// Reference images resolve through the same table. An unresolved one keeps
/// its alt text rather than degrading to literal source — the alt IS an
/// image's fallback.
@("md.model.referenceImage")
@system
unittest
{
    auto d = extractForTest(
        "![diagram][img] and ![absent][nope]\n\n"
        ~ `[img]: diagram.png "A diagram"` ~ "\n");
    const(MdInline)*[] imgs;
    foreach (ref inl; d.root.children[0].inlines)
        if (inl.kind == MdInlineKind.image)
            imgs ~= &inl;
    assert(imgs.length == 2, "both stayed images");
    assert(imgs[0].linkDest == "diagram.png", imgs[0].linkDest);
    assert(imgs[0].linkTitle == "A diagram", imgs[0].linkTitle);
    assert(imgs[1].linkDest.length == 0, "the unresolved one has no dest");
}

@("md.model.htmlBlock")
@system
unittest
{
    auto d = extractForTest("<div>raw</div>\n");
    assert(d.root.children[0].kind == MdBlockKind.htmlBlock);
}
