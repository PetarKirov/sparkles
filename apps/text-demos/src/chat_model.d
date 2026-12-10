/**
The Markdown chat's model (pretext `pages/demos/markdown-chat.model.ts`):
messages parsed and prepared once, every message's height and top from
line counts alone at a chat width, the visible range and the scroll anchor
by binary search, and lines materialized only for the messages on screen.

Each block of a message is one prepared paragraph: rich inline text
(paragraphs, headings, list items) through `prepareInline`, one item per
run of same-styled text; code fences, tables and HTML blocks through
`prepare` in `pre-wrap`. A hard break starts a new block. A block's height
is its line count times its line height; a message's is its blocks' plus
their margins and the bubble's padding. A block that does not prepare as
parsed (more inline pieces than a paragraph indexes) is prepared as plain
text and marked `degraded`, rather than stopping the chat.

Nothing here draws: `MessageLayout` says where every line, marker, box and
rail goes, and the page paints it.
*/
module chat_model;

import std.algorithm : max, min;
import std.math : floor;
import std.string : strip;
import std.parallelism : TaskPool;
import std.utf : decode;

import sparkles.base.text.bidi : BidiDirection;
import sparkles.base.text.unicode_tables : BidiClass, bidiClass;
import sparkles.text_layout;
import sparkles.test_runner.attributes : serial;

import chat_data : ChatSpec, Role;
import chat_markdown;

// Geometry, in CSS pixels (model.ts:22-79).
enum double maxChatWidth = 860; ///
enum double occlusionBannerHeight = 61; ///
enum double pageMargin = 28; ///
enum double messageSidePadding = 22; ///
enum double compactOcclusionBannerHeight = 43; ///
enum double compactOcclusionViewportHeight = 460; ///
enum double chatTopPaddingOffset = 14; ///
enum double chatBottomPaddingOffset = 10; ///
enum double messageGap = 12; ///
enum double bubbleMaxRatio = 0.78; ///
enum double bubblePaddingX = 16; ///
enum double bubblePaddingY = 10; ///
enum double bodyLineHeight = 22; ///
enum double headingOneLineHeight = 28; ///
enum double headingTwoLineHeight = 25; ///
enum double hardBreakGap = 4; ///
enum double blockGap = 12; ///
enum double richBlockGap = 2; ///
enum double listItemGap = 4; ///
enum double listNestingIndent = 18; ///
enum double blockquoteIndent = 18; ///
enum double listMarkerGap = 10; ///
enum double codeLineHeight = 18; ///
enum double codeBlockPaddingX = 12; ///
enum double codeBlockPaddingY = 8; ///
enum double ruleHeight = 18; ///
enum double railOffset = 5; ///
enum double markerFontSize = 11; ///
enum double inlineCodePaddingX = 6; ///
enum double imagePaddingX = 7; ///
enum double headingLetterSpacingEm = -0.01; ///

/// A paragraph's typographic variant.
enum Variant : ubyte { body, heading1, heading2 }

/// What a block is.
enum BlockKind : ubyte { inline, code, rule }

/// What an inline item is drawn as.
enum PieceKind : ubyte { text, code, chip }

/**
An inline item's style, in one byte: pretext's style index (bold 8, italic
4, strike 2, link 1), the variant, and the piece kind.
*/
struct ItemStyle
{
    ubyte bits;

    @safe pure nothrow @nogc:

    ///
    static ItemStyle text(Variant v, bool bold, bool italic, bool strike, bool link)
        => ItemStyle(cast(ubyte) ((bold ? 8 : 0) | (italic ? 4 : 0) | (strike ? 2 : 0) | (link ? 1 : 0) | (v << 4)));
    ///
    static ItemStyle code() => ItemStyle(cast(ubyte) (PieceKind.code << 6));
    ///
    static ItemStyle chip() => ItemStyle(cast(ubyte) (PieceKind.chip << 6));

    bool bold() const => (bits & 8) != 0; ///
    bool italic() const => (bits & 4) != 0; ///
    bool strike() const => (bits & 2) != 0; ///
    bool link() const => (bits & 1) != 0; ///
    Variant variant() const => cast(Variant) ((bits >> 4) & 3); ///
    PieceKind kind() const => cast(PieceKind) (bits >> 6); ///
}

/// The fonts the model prepares with, one per style; the page builds them.
struct ChatFonts
{
    /// Text, by `[variant][bold * 2 + italic]`.
    Font[4][3] text;
    /// Inline code (600 12px mono), image chips (700 11px sans), code blocks (500 12px mono), markers (600 11px mono).
    Font code, chip, codeBlock, marker;

    /// The font an item of `style` was prepared in.
    ref const(Font) of(ItemStyle style) const return @safe pure nothrow @nogc
    {
        final switch (style.kind)
        {
        case PieceKind.text:
            return text[style.variant][(style.bold ? 2 : 0) + (style.italic ? 1 : 0)];
        case PieceKind.code:
            return code;
        case PieceKind.chip:
            return chip;
        }
    }
}

/// One prepared block of a message.
struct ChatBlock
{
    /// Inline text, or a code block's text.
    Prepared prepared;
    /// Per item of an inline block, its style.
    const(ItemStyle)[] styles;
    /// The enclosing quotes (ids into `ChatThread.quoteRails`), outermost first.
    const(uint)[] quotes;
    /// The list marker this block paints, or null.
    string marker;
    /// The indent from the content's start side, the margin above, and the marker's indent.
    float contentLeft = 0, marginTop = 0, markerLeft = 0;
    BlockKind kind;
    Variant variant;
    /// 0 left-to-right, 1 right-to-left (a message without a paragraph is left-to-right).
    ubyte rtl;
    /// The block could not be prepared as parsed (more inline pieces than a
    /// prepared paragraph indexes, say): it holds its text plain, in one
    /// item, or nothing when even that failed.
    bool degraded;

    @disable this(this);

    /// The line height of an inline block.
    double lineHeight() const @safe pure nothrow @nogc
        => variant == Variant.heading1 ? headingOneLineHeight
            : variant == Variant.heading2 ? headingTwoLineHeight : bodyLineHeight;
}

/// A message: its role and its blocks (`ChatThread.block(first + k)`).
struct ChatMessage
{
    /// The first block and how many there are, as wide as the thread's
    /// block storage: no message's count is cut short.
    size_t first;
    size_t count; /// ditto
    Role role; ///
}

/// Every message's height and top at one chat width (tops leave out the banners).
struct ConversationLayout
{
    double chatWidth = -1;
    double[] heights, tops;
    double totalHeight = 0;
}

/// A message and how far its top sits below the top banner's edge.
struct ScrollAnchor
{
    size_t index;
    double offset = 0;
}

/// A message's widths at a chat width (model.ts:849-864).
struct MessageWidths
{
    double contentInsetX = 0, contentWidth = 0, maxBubbleWidth = 0;
}

/// The chat's width for a viewport width.
double maxChatWidthFor(double viewportWidth) @safe pure nothrow @nogc
    => max(240.0, min(maxChatWidth, viewportWidth - pageMargin * 2));

/// The banners' height for a viewport height.
double occlusionBannerHeightFor(double viewportHeight) @safe pure nothrow @nogc
    => viewportHeight <= compactOcclusionViewportHeight ? compactOcclusionBannerHeight : occlusionBannerHeight;

/// An assistant message spans the lane; a user bubble is at most 78% of the chat.
MessageWidths messageWidths(Role role, double chatWidth) @safe pure nothrow @nogc
{
    const lane = max(120.0, chatWidth - messageSidePadding * 2);
    const maxBubble = role == Role.assistant ? lane : min(lane, max(240.0, floor(chatWidth * bubbleMaxRatio)));
    const inset = role == Role.assistant ? 0 : bubblePaddingX;
    return MessageWidths(inset, max(120.0, maxBubble - inset * 2), maxBubble);
}

/// The width a block's lines wrap at: past its indent and, for code, inside its box's padding.
double blockLineWidth(ref const ChatBlock b, double contentWidth) @safe pure nothrow @nogc
{
    const w = max(1.0, contentWidth - b.contentLeft);
    return b.kind == BlockKind.inline ? w : max(1.0, w - codeBlockPaddingX * 2);
}

/// A block's height with `lineCount` lines.
double blockHeight(ref const ChatBlock b, size_t lineCount) @safe pure nothrow @nogc
{
    final switch (b.kind)
    {
    case BlockKind.inline:
        return lineCount * b.lineHeight;
    case BlockKind.code:
        return lineCount * codeLineHeight + codeBlockPaddingY * 2;
    case BlockKind.rule:
        return ruleHeight;
    }
}

/**
The messages showing between the banners at `scrollTop` (model.ts:275-311):
two binary searches over `tops`.
*/
size_t[2] findVisibleRange(in ConversationLayout c, double scrollTop, double viewportHeight, double banner)
    @safe pure nothrow @nogc
{
    const maxY = max(scrollTop, scrollTop + viewportHeight - banner * 2);
    size_t low = 0, high = c.tops.length;
    while (low < high)
    {
        const mid = (low + high) >> 1;
        if (c.tops[mid] + c.heights[mid] > scrollTop)
            high = mid;
        else
            low = mid + 1;
    }
    const start = low;
    high = c.tops.length;
    while (low < high)
    {
        const mid = (low + high) >> 1;
        if (c.tops[mid] >= maxY)
            high = mid;
        else
            low = mid + 1;
    }
    return [start, low];
}

/**
The first message whose top shows between the banners at `scrollTop`; if
none does, the last whose top is above (model.ts:313-336).
*/
ScrollAnchor findScrollAnchor(in ConversationLayout c, double scrollTop, double viewportHeight, double banner)
    @safe pure nothrow @nogc
{
    size_t low = 0, high = c.tops.length;
    while (low < high)
    {
        const mid = (low + high) >> 1;
        if (c.tops[mid] >= scrollTop)
            high = mid;
        else
            low = mid + 1;
    }
    const maxY = scrollTop + viewportHeight - banner * 2;
    const index = low < c.tops.length && c.tops[low] < maxY ? low : (low ? low - 1 : 0);
    return ScrollAnchor(index, c.tops[index] - scrollTop);
}

/// A block placed in its message: its top from the bubble's top, and its lines.
struct BlockLayout
{
    size_t block;
    double top = 0, height = 0;
    /// A code block's box width.
    double width = 0;
    LineRange[] lines;
}

/// A quote's rail beside a run of its blocks on one side.
struct QuoteRail
{
    uint quote;
    bool rtl;
    double left = 0, top = 0, height = 0;
}

/// What a visible message paints with (model.ts:905-980).
struct MessageLayout
{
    BlockLayout[] blocks;
    QuoteRail[] rails;
    double contentInsetX = 0, left = 0, width = 0;
}

/// The thread: every message prepared, and the conversation's layout.
final class ChatThread
{
    private TextEngine* engine_;
    private ChatFonts fonts_;
    ChatMessage[] messages;
    /// Each quote's rail indent from its blocks' start side.
    float[] quoteRails;
    private enum chunkBits = 12;
    private ChatBlock[][] chunks_;
    private size_t blockCount_;
    private float[string] markerWidths_;
    private TaskPool pool_;
    version (unittest)
    {
        // Tests' window into `add`: called after each group is handed to a
        // worker, and the groups the workers finished.
        void delegate() afterGroupPut;
        shared size_t groupsPrepared;
    }

    ///
    this(TextEngine* engine, ChatFonts fonts)
    {
        engine_ = engine;
        fonts_ = fonts;
    }

    /**
    Stops the workers `add` started, once they have finished what they
    were given: their threads end (they are daemons, left to the process's
    end otherwise; an Android activity started again is not a new
    process). The thread stays usable, on its calling thread alone until
    an `add` with more than one thread starts workers again.
    */
    void close()
    {
        if (pool_ is null)
            return;
        auto pool = pool_;
        pool_ = null;
        pool.finish(true);
    }

    /// The fonts the thread prepared with.
    ref const(ChatFonts) fonts() const return => fonts_;

    /// Block `i` of the thread.
    ref inout(ChatBlock) block(size_t i) inout return => chunks_[i >> chunkBits][i & ((1 << chunkBits) - 1)];

    /// Blocks held.
    size_t blockCount() const => blockCount_;

    /**
    Time spent by the last `add`, in milliseconds: parsing, on the calling
    thread, and preparing beyond it (on several threads, preparing runs
    beside the parsing, and this is only what the parsing did not hide).
    */
    double parseMs = 0, prepareMs = 0;

    /**
    Parses and prepares `specs`, appending them to the thread. Parsing runs
    on this thread. With `threads` other than 1 (0: one per core), that many
    workers prepare what it has parsed while it parses on, each with its own
    engine over the same faces (`openFacesOf`). Messages go in batches, at
    most a few in flight, so the parsed trees of a batch are garbage soon
    after it is prepared.

    Should parsing or preparing throw, every worker is joined before the
    exception leaves, and the thread keeps the batches prepared before the
    failing one: their messages, blocks and quotes, and nothing of the rest.
    */
    void add(in ChatSpec[] specs, uint threads = 1)
    {
        import core.time : MonoTime;
        import std.parallelism : task, totalCPUs;

        const n = threads ? threads : totalCPUs;
        if (n > 1 && pool_ is null)
        {
            pool_ = new TaskPool(n);
            pool_.isDaemon = true; // kept for layoutConversation
        }
        auto pool = pool_;
        // Each worker opens its engine's faces when it first prepares (about
        // 30 ms, all of them at once, beside the parsing). Only worker `w`
        // touches `engines[w]`; 0 is this thread, should it run a group
        // itself while it waits: the thread's own engine.
        auto engines = new TextEngine*[](pool is null ? 1 : pool.size + 1);
        engines[0] = engine_;
        // Released last, once no worker can use them (scope guards run in reverse).
        scope (exit)
            foreach (e; engines[1 .. $])
                if (e !is null)
                    destroy(*e);
        void prepareGroup(Pending[][] group)
        {
            auto e = &engines[pool.workerIndex];
            if (*e is null)
                *e = cloneEngine(engine_);
            foreach (blocks; group)
                foreach (ref p; blocks)
                    prepareBlock(**e, *p.target, p);
            version (unittest)
            {
                import core.atomic : atomicOp;
                atomicOp!"+="(groupsPrepared, 1);
            }
        }
        alias Group = typeof(task(&prepareGroup, (Pending[][]).init));
        enum inFlight = 3;
        Group[][inFlight] batches; // ring: batch k's groups at k % inFlight

        // Where each batch's messages, blocks and quotes start, and how many
        // batches are prepared (`done`) and handed to the workers (`submitted`).
        static struct Mark
        {
            size_t messages, blocks, rails;
        }
        Mark[] marks;
        size_t done, submitted;
        // Waits for batch `k`'s groups; false if one failed or was never handed
        // over. Throws nothing while another exception unwinds: `rethrow` only
        // on the way out.
        bool join(size_t k, bool rethrow)
        {
            bool ok = true;
            foreach (t; batches[k % inFlight])
            {
                if (t is null)
                {
                    ok = false; // never handed to a worker: the batch is not prepared
                    continue;
                }
                if (rethrow)
                    t.yieldForce;
                else
                    try
                        t.yieldForce;
                    catch (Throwable)
                        ok = false;
            }
            return ok;
        }
        scope (failure)
        {
            // No worker outlives `add`: join every batch in flight, then keep
            // only the prefix of batches that prepared.
            bool ok = true;
            foreach (k; done .. submitted)
            {
                const joined = join(k, false);
                if (ok && joined)
                    done = k + 1;
                ok &= joined;
            }
            if (done < marks.length)
            {
                const m = marks[done];
                foreach (i; m.blocks .. blockCount_)
                    destroy(block(i));
                blockCount_ = m.blocks;
                messages.length = m.messages;
                quoteRails.length = m.rails;
            }
        }

        const start = MonoTime.currTime;
        parseMs = prepareMs = 0;
        messages.reserve(messages.length + specs.length);
        Builder b;
        b.thread = this;
        enum batch = 1024, group = 32;
        for (size_t from = 0, k = 0; from < specs.length; from += batch, ++k)
        {
            marks ~= Mark(messages.length, blockCount_, quoteRails.length);
            const part = specs[from .. min(specs.length, from + batch)];
            const t0 = MonoTime.currTime;
            auto pending = new Pending[][](part.length);
            foreach (i, ref s; part)
            {
                pending[i] = b.parseBlocks(parseMarkdown(s.markdown), Ctx.init);
                messages ~= ChatMessage(blockCount_, pending[i].length, s.role);
                // Where each block goes, so the workers read nothing this thread grows.
                foreach (ref p; pending[i])
                    p.target = &newBlock();
            }
            parseMs += (MonoTime.currTime - t0).total!"usecs" / 1000.0;
            if (pool is null)
            {
                foreach (blocks; pending)
                    foreach (ref p; blocks)
                        prepareBlock(*engine_, *p.target, p);
                done = submitted = k + 1;
                continue;
            }
            // The ring's slot for this batch: the batch `inFlight` before it.
            if (k >= inFlight)
            {
                join(k - inFlight, true);
                done = k - inFlight + 1;
            }
            // The slot holds every group the workers were handed, and the
            // batch counts as submitted before the first: a throw between
            // two groups leaves none a worker runs unjoined, and the batch,
            // its groups never handed over unprepared, is not kept.
            auto slot = &batches[k % inFlight];
            *slot = new Group[]((pending.length + group - 1) / group);
            submitted = k + 1;
            foreach (g, ref t; *slot)
            {
                auto put = task(&prepareGroup, pending[g * group .. min(pending.length, (g + 1) * group)]);
                pool.put(put);
                t = put;
                version (unittest)
                    if (afterGroupPut !is null)
                        afterGroupPut();
            }
        }
        foreach (k; done .. submitted)
        {
            join(k, true);
            done = k + 1;
        }
        prepareMs = (MonoTime.currTime - start).total!"usecs" / 1000.0 - parseMs;
    }

    // An engine with `e`'s faces, opened in the same order: the same ids.
    private static TextEngine* cloneEngine(const(TextEngine)* e)
    {
        auto c = new TextEngine;
        const r = c.openFacesOf(*e);
        assert(r.hasValue, "cloning a text engine failed");
        return c;
    }

    private ref ChatBlock newBlock()
    {
        const i = blockCount_++;
        if ((i >> chunkBits) == chunks_.length)
            chunks_ ~= new ChatBlock[](1 << chunkBits);
        return block(i);
    }

    private void prepareBlock(ref TextEngine engine, ref ChatBlock b, ref Pending p)
    {
        b.kind = p.kind;
        b.variant = p.variant;
        b.rtl = p.direction == 1;
        b.contentLeft = cast(float) p.contentLeft;
        b.marginTop = cast(float) p.marginTop;
        b.marker = p.marker;
        b.markerLeft = cast(float) p.markerLeft;
        b.quotes = p.quotes;
        b.styles = p.styles;
        final switch (p.kind)
        {
        case BlockKind.inline:
            {
                InlineItem[64] small;
                InlineItem[] items = p.pieces.length <= small.length ? small[0 .. p.pieces.length]
                    : p.items;
                foreach (k, ref piece; p.pieces)
                {
                    const st = piece.style;
                    items[k] = InlineItem.of(piece.text, fonts_.of(st), st.kind == PieceKind.chip,
                        st.kind == PieceKind.code ? inlineCodePaddingX * 2
                        : st.kind == PieceKind.chip ? imagePaddingX * 2 : 0);
                }
                PrepareOptions o = { direction: b.rtl ? BidiDirection.rtl : BidiDirection.ltr };
                if (prepareInline(engine, b.prepared, items, o).hasError)
                {
                    // More pieces than a paragraph indexes (65,535), or a
                    // piece that will not prepare: the chat keeps going, the
                    // block's text plain in the paragraph's font.
                    b.degraded = true;
                    const plain = ItemStyle.text(p.variant, false, false, false, false);
                    b.styles = [plain];
                    size_t length;
                    foreach (ref piece; p.pieces)
                        length += piece.text.length;
                    auto text = new char[](length);
                    length = 0;
                    foreach (ref piece; p.pieces)
                    {
                        text[length .. length + piece.text.length] = piece.text;
                        length += piece.text.length;
                    }
                    if (prepare(engine, b.prepared, text, fonts_.of(plain), o).hasError)
                        prepareNothing(engine, b);
                }
                break;
            }
        case BlockKind.code:
            {
                PrepareOptions o = { whiteSpace: WhiteSpace.preWrap, direction: BidiDirection.ltr };
                const text = p.code.length && p.code[$ - 1] == '\n' ? p.code[0 .. $ - 1] : p.code;
                if (prepare(engine, b.prepared, text, fonts_.codeBlock, o).hasError)
                {
                    b.degraded = true;
                    prepareNothing(engine, b);
                }
                break;
            }
        case BlockKind.rule:
            break;
        }
        // The thread keeps every block for its whole life: hold no growth slack.
        // (`compact` is `@system`: nothing holds a view into the block yet.)
        b.prepared.compact();
    }

    // An empty paragraph, for a block whose text would not prepare at all.
    private void prepareNothing(ref TextEngine engine, ref ChatBlock b)
    {
        b.degraded = true;
        b.styles = [ItemStyle.text(b.variant, false, false, false, false)];
        const r = prepare(engine, b.prepared, "", fonts_.of(b.styles[0]));
        assert(r.hasValue, "preparing an empty paragraph failed"); // no input reaches this
    }

    private double markerWidth(string text)
    {
        if (auto w = text in markerWidths_)
            return *w;
        const w = engine_.width(fonts_.marker, text);
        markerWidths_[text] = w;
        return w;
    }

    /// A message's height from line counts alone (model.ts:866-883).
    double measureMessageHeight(size_t index, double contentWidth) const
    {
        const m = messages[index];
        double y = bubblePaddingY;
        foreach (i; m.first .. m.first + m.count)
        {
            const b = &block(i);
            y += b.marginTop;
            const lines = b.kind == BlockKind.rule ? 0 : countLines(b.prepared, cast(float) blockLineWidth(*b, contentWidth));
            y += blockHeight(*b, lines);
        }
        return y + bubblePaddingY;
    }

    /**
    Every message's height and top at `chatWidth` into `c`, reusing its
    arrays (model.ts:236-264).
    */
    void layoutConversation(ref ConversationLayout c, double chatWidth)
    {
        import std.range : iota;

        c.heights.length = messages.length;
        c.tops.length = messages.length;
        const assistant = messageWidths(Role.assistant, chatWidth).contentWidth;
        const user = messageWidths(Role.user, chatWidth).contentWidth;
        // Heights are independent: with the preparing threads, they are counted in parallel.
        auto heights = c.heights;
        if (pool_ !is null)
            foreach (i; pool_.parallel(iota(messages.length), 1024))
                heights[i] = measureMessageHeight(i, messages[i].role == Role.assistant ? assistant : user);
        else
            foreach (i, ref m; messages)
                heights[i] = measureMessageHeight(i, m.role == Role.assistant ? assistant : user);
        double y = chatTopPaddingOffset;
        foreach (i, h; heights)
        {
            c.tops[i] = y;
            y += h + messageGap;
        }
        c.totalHeight = y - messageGap + chatBottomPaddingOffset;
        c.chatWidth = chatWidth;
    }

    /**
    The blocks, rails and bubble placement message `index` paints with at
    `chatWidth`, from one walk over each block's lines (model.ts:905-980).
    */
    MessageLayout layoutMessage(size_t index, double chatWidth) const
    {
        const m = messages[index];
        const w = messageWidths(m.role, chatWidth);
        MessageLayout out_;
        out_.blocks = new BlockLayout[](m.count);
        double y = bubblePaddingY, used = 0;
        // The rail each quote last opened, by position in out_.rails.
        size_t[uint] lastRail;
        foreach (k; 0 .. m.count)
        {
            const bi = m.first + k;
            const b = &block(bi);
            y += b.marginTop;
            auto bl = &out_.blocks[k];
            bl.block = bi;
            bl.top = y;
            final switch (b.kind)
            {
            case BlockKind.inline:
            case BlockKind.code:
                {
                    const lw = cast(float) blockLineWidth(*b, w.contentWidth);
                    double widest = 0;
                    LineRange line;
                    for (Cursor at; nextLine(b.prepared, lw, at, line); at = line.end)
                    {
                        bl.lines ~= line;
                        widest = max(widest, cast(double) line.width);
                    }
                    if (b.kind == BlockKind.code)
                    {
                        bl.width = widest + codeBlockPaddingX * 2;
                        used = max(used, b.contentLeft + bl.width);
                    }
                    else
                        used = max(used, b.contentLeft + widest);
                    bl.height = blockHeight(*b, bl.lines.length);
                    break;
                }
            case BlockKind.rule:
                // A rule stretches across the final bubble: only its indent counts.
                used = max(used, cast(double) b.contentLeft);
                bl.height = ruleHeight;
                break;
            }
            foreach (q; b.quotes)
            {
                auto open = q in lastRail;
                if (open is null || out_.rails[*open].rtl != (b.rtl != 0))
                {
                    lastRail[q] = out_.rails.length;
                    out_.rails ~= QuoteRail(q, b.rtl != 0, quoteRails[q], y, bl.height);
                }
                else
                    out_.rails[*open].height = y + bl.height - out_.rails[*open].top;
            }
            y += bl.height;
        }
        out_.contentInsetX = w.contentInsetX;
        out_.width = m.role == Role.assistant ? w.maxBubbleWidth
            : min(w.maxBubbleWidth, w.contentInsetX * 2 + max(1.0, used));
        out_.left = m.role == Role.assistant ? messageSidePadding : chatWidth - messageSidePadding - out_.width;
        return out_;
    }

    /// Bytes the thread holds: prepared blocks, their styles and quote lists, and the tables.
    size_t bytes() const
    {
        size_t n = chunks_.length * (1 << chunkBits) * ChatBlock.sizeof + messages.capacity * ChatMessage.sizeof
            + quoteRails.length * float.sizeof;
        foreach (i; 0 .. blockCount_)
            n += block(i).prepared.bytes + block(i).styles.length;
        return n;
    }
}

// ---------------------------------------------------------------------------
// From the Markdown tree to blocks (model.ts:338-847)

private struct Piece
{
    string text;
    ItemStyle style;
    string href;
}

private struct Pending
{
    BlockKind kind;
    Variant variant;
    byte direction = -1; // -1 none yet (code, rule), 0 ltr, 1 rtl
    double contentLeft = 0, marginTop = 0, markerLeft = 0;
    string marker;
    const(uint)[] quotes;
    Piece[] pieces;
    // Allocated while parsing, on one thread: the styles the block keeps, and
    // room for its items when there are many.
    ItemStyle[] styles;
    InlineItem[] items;
    string code;
    // The block it becomes, set once parsed.
    ChatBlock* target;
}

private struct Ctx
{
    double contentLeft = 0;
    int listDepth;
    const(uint)[] quotes;
}

// An http(s) link with something past its scheme (pretext: what `new URL`
// parses as http: or https:). The scheme is ASCII: its bytes are compared,
// case folded, and the rest is not read.
private bool httpHref(string href)
{
    import std.ascii : toLower;
    const h = href.strip;
    bool scheme(string s)
    {
        if (h.length <= s.length)
            return false;
        foreach (i, c; s)
            if (toLower(h[i]) != c)
                return false;
        return true;
    }
    return scheme("http://") || scheme("https://");
}

private struct Builder
{
    ChatThread thread;
    Pending[] pending;

    Pending[] parseBlocks(const MdBlock[] tokens, Ctx ctx)
    {
        Pending[] blocks;
        foreach (ref t; tokens)
        {
            final switch (t.kind)
            {
            case MdKind.paragraph:
                appendGroup(blocks, inlineBlocks(t.inlines, Variant.body, ctx), blockGap);
                break;
            case MdKind.heading:
                appendGroup(blocks, inlineBlocks(t.inlines, t.level <= 1 ? Variant.heading1
                    : t.level == 2 ? Variant.heading2 : Variant.body, ctx), blockGap + 4);
                break;
            case MdKind.code:
                appendGroup(blocks, [codeBlock(t.text, ctx)], richBlockGap);
                break;
            case MdKind.list:
                // A nested list continues its parent item's rhythm.
                appendGroup(blocks, listBlocks(t, ctx), ctx.listDepth == 0 ? blockGap : listItemGap);
                break;
            case MdKind.quote:
                {
                    const id = cast(uint) thread.quoteRails.length;
                    thread.quoteRails ~= cast(float) (ctx.contentLeft + railOffset);
                    Ctx inner = Ctx(ctx.contentLeft + blockquoteIndent, ctx.listDepth, ctx.quotes ~ id);
                    appendGroup(blocks, parseBlocks(t.children, inner), richBlockGap);
                    break;
                }
            case MdKind.rule:
                appendGroup(blocks, [base(BlockKind.rule, ctx)], blockGap + 2);
                break;
            case MdKind.table:
                appendGroup(blocks, [codeBlock(formatTable(t.rows), ctx)], richBlockGap);
                break;
            case MdKind.html:
                appendGroup(blocks, [codeBlock(t.text, ctx)], richBlockGap);
                break;
            }
        }
        inheritDirection(blocks);
        return blocks;
    }

    private Pending[] listBlocks(ref const MdBlock list, Ctx ctx)
    {
        Pending[] blocks;
        // Top-level lists stay flush; a nested list steps in from its item's content.
        const markerLeft = ctx.contentLeft + (ctx.listDepth == 0 ? 0 : listNestingIndent);
        foreach (index, ref item; list.items)
        {
            import std.conv : to;
            const marker = item.task ? (item.checked ? "☑" : "☐")
                : list.ordered ? (list.start + cast(int) index).to!string ~ "." : "•";
            Ctx inner = Ctx(markerLeft + thread.markerWidth(marker) + listMarkerGap, ctx.listDepth + 1, ctx.quotes);
            auto itemBlocks = parseBlocks(item.blocks, inner);
            if (!itemBlocks.length)
                continue;
            itemBlocks[0].marker = marker;
            itemBlocks[0].markerLeft = markerLeft;
            appendGroup(blocks, itemBlocks, listItemGap);
        }
        inheritDirection(blocks);
        return blocks;
    }

    private static Pending base(BlockKind kind, in Ctx ctx)
    {
        Pending p;
        p.kind = kind;
        p.contentLeft = ctx.contentLeft;
        p.quotes = ctx.quotes;
        return p;
    }

    private static Pending codeBlock(string text, in Ctx ctx)
    {
        auto p = base(BlockKind.code, ctx);
        p.code = text;
        return p;
    }

    private static Pending[] inlineBlocks(const MdInline[] inlines, Variant variant, in Ctx ctx)
    {
        auto lines = pieceLines(inlines, variant);
        Pending[] blocks;
        // Hard breaks split a paragraph into blocks, but the paragraph has one direction.
        const dir = resolveDirection(lines);
        foreach (line; lines)
        {
            if (!line.length)
                continue;
            auto p = base(BlockKind.inline, ctx);
            p.variant = variant;
            p.direction = dir;
            p.pieces = line;
            p.styles = new ItemStyle[](line.length);
            foreach (k, ref piece; line)
                p.styles[k] = piece.style;
            if (line.length > 64)
                p.items = new InlineItem[](line.length);
            p.marginTop = blocks.length ? hardBreakGap : 0;
            blocks ~= p;
        }
        return blocks;
    }
}

private void appendGroup(ref Pending[] target, Pending[] group, double firstMargin)
{
    if (!group.length)
        return;
    group[0].marginTop = target.length ? firstMargin : 0;
    target ~= group;
}

// A code block or rule takes the direction of the first paragraph in its
// list item, list or quote, else in the enclosing one, out to the message.
private void inheritDirection(Pending[] blocks)
{
    byte dir = -1;
    foreach (ref b; blocks)
        if (b.direction >= 0)
        {
            dir = b.direction;
            break;
        }
    if (dir < 0)
        return;
    foreach (ref b; blocks)
        if (b.direction < 0)
            b.direction = dir;
}

/**
A paragraph's direction, from its first strong character (HTML's
`dir=auto`): pretext approximates bidi classes by script; the bidi class
itself decides here.
*/
private byte resolveDirection(const Piece[][] lines)
{
    foreach (line; lines)
        foreach (ref p; line)
        {
            size_t i;
            while (i < p.text.length)
            {
                const c = decode(p.text, i);
                const k = bidiClass(c);
                if (k == BidiClass.L)
                    return 0;
                if (k == BidiClass.R || k == BidiClass.AL)
                    return 1;
            }
        }
    return 0;
}

// The inline runs as lines of pieces, split at hard breaks (model.ts:579-676).
private Piece[][] pieceLines(const MdInline[] inlines, Variant variant)
{
    Piece[][] lines = [[]];
    void push(Piece p)
    {
        if (!p.text.length)
            return;
        auto line = &lines[$ - 1];
        if (line.length && (*line)[$ - 1].style == p.style && (*line)[$ - 1].href == p.href)
            (*line)[$ - 1].text ~= p.text;
        else
            *line ~= p;
    }
    foreach (ref r; inlines)
    {
        final switch (r.kind)
        {
        case InlineKind.text:
            {
                const href = r.href !is null && httpHref(r.href) ? r.href : null;
                push(Piece(r.text, ItemStyle.text(variant, (r.marks & Mark.bold) != 0, (r.marks & Mark.italic) != 0,
                    (r.marks & Mark.strike) != 0, href !is null), href));
                break;
            }
        case InlineKind.code:
            push(Piece(r.text, ItemStyle.code));
            break;
        case InlineKind.image:
            push(Piece(r.text.length ? r.text : "image", ItemStyle.chip));
            break;
        case InlineKind.lineBreak:
            lines ~= cast(Piece[]) [];
            break;
        }
    }
    while (lines.length && !lines[$ - 1].length)
        lines = lines[0 .. $ - 1];
    return lines;
}

private string formatTable(const string[][] rows)
{
    import std.array : join;
    string[] out_;
    foreach (r, row; rows)
    {
        string[] cells;
        foreach (c; row)
            cells ~= inlinePlainText(c);
        out_ ~= cells.join(" | ");
        if (r == 0)
        {
            string[] dashes;
            foreach (_; row)
                dashes ~= "---";
            out_ ~= dashes.join(" | ");
        }
    }
    return out_.join("\n");
}

version (unittest)
{
    import chat_data : createChatSpecs;

    // A thread over one fixed-advance face: every scalar 0.5 em, CJK and emoji 1 em.
    ChatThread testThread(ref TextEngine e)
    {
        const id = e.fixedFace(500).value;
        ChatFonts f;
        Font base;
        base.stack = FontStack(id);
        foreach (v; 0 .. 3)
            foreach (k; 0 .. 4)
            {
                f.text[v][k] = base;
                f.text[v][k].size = v == 0 ? 14 : v == 1 ? 20 : 17;
            }
        f.code = f.codeBlock = f.chip = f.marker = base;
        f.code.size = f.codeBlock.size = 12;
        f.chip.size = f.marker.size = 11;
        return new ChatThread(() @trusted { return &e; }(), f);
    }
}

///
@("chatModel.blocks.paragraphListQuoteCode")
@system unittest
{
    TextEngine e;
    auto t = testThread(e);
    t.add([ChatSpec(Role.assistant, "Lead:\n\n- one\n- two  \nbreak\n\n> quote\n\n```\ncode\n```\n\n---")]);
    assert(t.messages.length == 1 && t.messages[0].count == 7);
    const b0 = &t.block(0), b1 = &t.block(1), b2 = &t.block(2), b3 = &t.block(3);
    assert(b0.kind == BlockKind.inline && b0.marginTop == 0 && b0.marker is null);
    // List items: marker at the flush left, content past the marker and its gap.
    assert(b1.marker == "•" && b1.marginTop == blockGap && b1.markerLeft == 0);
    assert(b1.contentLeft == 5.5f + listMarkerGap); // one 0.5 em scalar at 11 px
    assert(b2.marker == "•" && b2.marginTop == listItemGap);
    assert(b3.marker is null && b3.marginTop == hardBreakGap); // the hard break's second half
    const q = &t.block(4);
    assert(q.quotes.length == 1 && q.contentLeft == blockquoteIndent && t.quoteRails[q.quotes[0]] == railOffset);
    assert(q.marginTop == richBlockGap); // quotes and code tuck close to what precedes them
    assert(t.block(5).kind == BlockKind.code && t.block(5).marginTop == richBlockGap);
    assert(t.block(6).kind == BlockKind.rule && t.block(6).marginTop == blockGap + 2);
}

@("chatModel.blocks.moreThanAUshortOfBlocks")
@system unittest
{
    // 65,536 thematic breaks are 65,536 blocks: a count narrowed to
    // `ushort` stored zero, and the message measured and drew none of them.
    import std.array : replicate;

    TextEngine e;
    auto t = testThread(e);
    enum n = 1 << 16;
    t.add([ChatSpec(Role.assistant, "---\n\n".replicate(n))]);
    assert(t.blockCount == n);
    assert(t.messages.length == 1 && t.messages[0].count == n);
}

@("chatModel.blocks.moreThanAUshortOfPieces")
@system unittest
{
    // A paragraph of 65,536 alternating code and text pieces is more inline
    // items than a prepared paragraph indexes: the block is prepared as
    // plain text, every character kept, instead of aborting the chat; on
    // the thread or on workers alike.
    import std.array : replicate;

    enum n = 1 << 15;
    foreach (threads; [1, 2])
    {
        TextEngine e;
        auto t = testThread(e);
        t.add([ChatSpec(Role.assistant, "`a`b".replicate(n)), ChatSpec(Role.user, "`x` y")], threads);
        assert(t.messages.length == 2 && t.blockCount == 2);
        const b = &t.block(0);
        assert(b.degraded && b.styles.length == 1 && b.styles[0].kind == PieceKind.text);
        assert(b.prepared.text == "ab".replicate(n));
        assert(countLines(b.prepared, 300) > 0);
        // The next message is prepared as usual.
        assert(!t.block(1).degraded && t.block(1).styles.length == 2);
    }
}

@("chatModel.blocks.styles")
@system unittest
{
    TextEngine e;
    auto t = testThread(e);
    t.add([ChatSpec(Role.user, "## **Bold** `x` ![chip](u) [l](ftp://no) [y](https://ok)")]);
    const b = &t.block(0);
    assert(b.variant == Variant.heading2);
    assert(b.styles.length == 7);
    assert(b.styles[0].bold && b.styles[2].kind == PieceKind.code && b.styles[4].kind == PieceKind.chip);
    assert(!b.styles[5].link); // " l " merged: an ftp link is no link
    assert(b.styles[6].link);
}

@("chatModel.blocks.linkToANonAsciiHost")
@system unittest
{
    // A link has something past its scheme, a host of one letter too: the
    // first eight bytes of `http://a` are all of it, and "more than eight
    // bytes" took it for none. A host whose first scalar straddles byte 8
    // is a link; only the scheme's bytes are read.
    TextEngine e;
    auto t = testThread(e);
    t.add([ChatSpec(Role.user, "[a](http://é.com) [b](http://مرحبا.com) [c](日本語テスト) [d](http://a)")]);
    const b = &t.block(0);
    size_t links;
    foreach (st; b.styles)
        links += st.link;
    assert(links == 3);
    assert(httpHref("HTTPS://x.org") && !httpHref("http://") && !httpHref("https://"));
}

@("chatModel.direction.rtlAndInherited")
@system unittest
{
    TextEngine e;
    auto t = testThread(e);
    t.add([ChatSpec(Role.assistant, "Pretext يحسب\n\n```\nx\n```"), ChatSpec(Role.assistant, "مرحبا\n\n```\nx\n```")]);
    assert(!t.block(0).rtl && !t.block(1).rtl);
    assert(t.block(2).rtl && t.block(3).rtl); // the code block inherits its message's direction
}

@("chatModel.layout.heightsMatchLayout")
@system unittest
{
    TextEngine e;
    auto t = testThread(e);
    t.add(createChatSpecs(300));
    ConversationLayout c;
    foreach (width; [240.0, 520, 860])
    {
        t.layoutConversation(c, width);
        assert(c.tops[0] == chatTopPaddingOffset);
        foreach (i; 0 .. t.messages.length)
        {
            // The painted layout ends exactly where the counted height says.
            const m = t.layoutMessage(i, width);
            const last = m.blocks[$ - 1];
            assert(last.top + last.height + bubblePaddingY == c.heights[i]);
            if (i)
                assert(c.tops[i] == c.tops[i - 1] + c.heights[i - 1] + messageGap);
            // A user bubble is shrinkwrapped, within its maximum.
            assert(m.width <= messageWidths(t.messages[i].role, width).maxBubbleWidth);
        }
    }
}

@("chatModel.add.threadsPrepareAlike")
@system unittest
{
    // Workers preparing beside the parsing, each with its own engine, give
    // every block what one thread gives it.
    const specs = createChatSpecs(2500);
    TextEngine e1, e3;
    auto one = testThread(e1), three = testThread(e3);
    one.add(specs);
    three.add(specs, 3);
    assert(one.blockCount == three.blockCount && one.messages == three.messages);
    ConversationLayout c1, c3;
    foreach (width; [240.0, 860])
    {
        one.layoutConversation(c1, width);
        three.layoutConversation(c3, width);
        assert(c1.heights == c3.heights && c1.totalHeight == c3.totalHeight);
    }
    foreach (i; 0 .. one.blockCount)
        assert(one.block(i).prepared.widths == three.block(i).prepared.widths);
}

@("chatModel.add.failureJoinsAndKeepsPrepared")
@system unittest
{
    import std.exception : assertThrown;

    // A full batch prepares on the workers while the next one fails to
    // parse (malformed UTF-8 after an emphasis run): `add` returns only
    // once the workers are done, keeping that batch and nothing after it.
    const good = createChatSpecs(1024);
    auto specs = good ~ ChatSpec(Role.user, "fine") ~ ChatSpec(Role.user, "x*\xFF*");
    TextEngine e1, e3;
    auto one = testThread(e1), three = testThread(e3);
    one.add(good);
    assertThrown(three.add(specs, 3));
    assert(three.messages == one.messages && three.blockCount == one.blockCount);
    assert(three.quoteRails == one.quoteRails);
    foreach (i; 0 .. one.blockCount)
        assert(one.block(i).prepared.widths == three.block(i).prepared.widths);
    // The thread carries on: what it holds lays out, and more adds to it.
    ConversationLayout c1, c3;
    one.layoutConversation(c1, 520);
    three.layoutConversation(c3, 520);
    assert(c1.heights == c3.heights);
    three.add([ChatSpec(Role.user, "after")], 3);
    assert(three.messages.length == good.length + 1);

    // On one thread too: the batch that failed leaves nothing behind.
    TextEngine e;
    auto t = testThread(e);
    assertThrown(t.add([ChatSpec(Role.user, "fine"), ChatSpec(Role.user, "x*\xFF*")]));
    assert(t.messages.length == 0 && t.blockCount == 0 && t.quoteRails.length == 0);
}

@("chatModel.add.failureBetweenGroupsJoinsWhatWasPut")
@system unittest
{
    import core.atomic : atomicLoad;
    import std.exception : assertThrown;

    // A throw after a batch's first group went to a worker and before its
    // second: `add` returns only once that group is done, and keeps none of
    // the batch.
    TextEngine e;
    auto t = testThread(e);
    t.afterGroupPut = () { throw new Exception("after the first group"); };
    assertThrown(t.add(createChatSpecs(64), 2)); // two groups of 32
    assert(atomicLoad(t.groupsPrepared) == 1);
    assert(t.messages.length == 0 && t.blockCount == 0);
    t.afterGroupPut = null;
    t.add(createChatSpecs(64), 2);
    assert(t.messages.length == 64);
}

@("chatModel.close.endsTheWorkers")
@serial // counts the process's threads
@system unittest
{
    import core.thread : Thread;

    // Each thread that prepared on workers ends them on `close`: a page
    // made again (an activity's relaunch) does not add three threads more.
    const before = Thread.getAll.length;
    foreach (round; 0 .. 2)
    {
        TextEngine e;
        auto t = testThread(e);
        t.add(createChatSpecs(100), 3);
        assert(Thread.getAll.length == before + 3);
        t.close();
        assert(Thread.getAll.length == before);
        // Still usable, on the calling thread.
        ConversationLayout c;
        t.layoutConversation(c, 520);
        assert(c.heights.length == 100);
    }
}

@("chatModel.visibleRangeAndAnchor")
@safe unittest
{
    ConversationLayout c;
    c.heights = [100, 100, 100, 100];
    c.tops = [14, 126, 238, 350];
    // Room below the top banner from 120 to 120 + 300 - 2 * 61 = 298.
    assert(findVisibleRange(c, 120, 300, 61) == [1, 3]);
    assert(findScrollAnchor(c, 120, 300, 61) == ScrollAnchor(1, 6));
    // One message taller than the room: the one covering the top edge.
    c.heights = [1000];
    c.tops = [14];
    assert(findScrollAnchor(c, 300, 300, 61) == ScrollAnchor(0, -286));
}
