/**
Markdown Chat (pretext `pages/demos/markdown-chat.ts`): a virtualized
rich-text chat of 10,000 Markdown messages (`--chat-messages N` for more),
opening on the latest one.

Every message is parsed and prepared once (`chat_model`); a width change
recomputes every height from line counts alone; two binary searches find
the messages between the banners, and only those get lines. Scrolling
anchors the first message showing below the top banner, so a resize keeps
it where it was; until the first scroll the chat stays on its last message.

Mixed-direction lines are ordered by `lineRuns` (UAX #9), which pretext
leaves to the browser. The header shows what it costs: the time to the
first frame, the memory the prepared thread holds, this frame's layout,
and the worst resize frame. Keys: `w` sweeps the chat's width back and
forth (a resize stress test), `m` toggles the virtualization mask, Home and
End jump, Page Up/Down page.
*/
module pages.markdown_chat;

import core.thread : Thread;
import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.math : cos, floor, isNaN, PI;
import std.parallelism : totalCPUs;
import std.stdio : stdout, writefln;

import sparkles.input : Event, Key, KeyAction, KeyEvent, match, PointerAction, PointerEvent, WheelEvent;
import sparkles.shaders : vec4;
import sparkles.text_layout;

import chat_data : createChatSpecs, Role;
import chat_model;
import kit;

/// Messages in the thread (`--chat-messages`).
__gshared size_t chatMessageCount = 10_000;
/// Start the width sweep at once and report it (`--chat-stress`).
__gshared bool chatStress;
/**
Threads preparing the thread (`--chat-threads`), beside the one parsing. 0
picks: each opens its own copy of the faces (about 30 ms, all at once, while
the first messages are parsed), so one per 2,500 messages, up to 8 and the
cores.
*/
__gshared uint chatThreads = 0;
/// Open with this message under the top banner instead of at the end (`--chat-at`).
__gshared size_t chatAt = size_t.max;
/// When `main` started: the first frame's time is counted from here.
__gshared MonoTime chatAppStart;

// Colours (markdown-chat.html :root).
private enum page = 0x333740, ink = 0xd5d9e1, muted = 0x9ea6b2, accent = 0xb7c0cf, userBubble = 0x394048,
    assistantCode = 0x313840, userCode = 0x323840, ruleColour = 0x5f646d;

private double micros(MonoTime t0) => (MonoTime.currTime - t0).total!"nsecs" / 1000.0;

/**
The chat's scroll position between frames, and what the reader asked of it
since the last one. Input in one frame resolves in order: a scroll after
End leaves the end, End after a scroll returns to it. Either order gives
the view a frame between the two events would.
*/
package struct ChatScroll
{
    /// The view's top, and the top that shows the end, in canvas pixels.
    double top = 0, endTop = 0;
    /// The view stays at the end as the content grows or reflows.
    bool anchorEnd = true;
    private bool scrolled_, jumpEnd_;

    /// A wheel, drag or key moved the view to `to`: the next frame anchors
    /// to what then shows.
    void scrollTo(double to) @safe pure nothrow @nogc
    {
        top = max(0.0, min(endTop, to));
        scrolled_ = true;
        jumpEnd_ = false;
    }

    /// End: the view is at the end now, so a scroll after it in the same
    /// frame moves from there; the next frame shows the end as it then
    /// is, and stays there, whatever scrolled before it.
    void toEnd() @safe pure nothrow @nogc
    {
        top = max(0.0, endTop);
        anchorEnd = true;
        jumpEnd_ = true;
        scrolled_ = false;
    }

    /// Whether the view was scrolled since the last frame; consumed.
    bool takeScrolled() @safe pure nothrow @nogc
    {
        const s = scrolled_;
        scrolled_ = false;
        return s;
    }

    /**
    Ends a frame's scroll: the end now shows at `newEndTop`, and a scroll
    anchor that moved puts the top at `anchorTop` (NaN: it did not move).
    */
    void settle(double newEndTop, double anchorTop) @safe pure nothrow @nogc
    {
        double adjusted = top;
        if (anchorEnd)
        {
            if (newEndTop != endTop || jumpEnd_)
                adjusted = newEndTop;
        }
        else if (!isNaN(anchorTop))
            adjusted = anchorTop;
        jumpEnd_ = false;
        endTop = newEndTop;
        top = max(0.0, min(max(0.0, newEndTop), adjusted));
    }
}

final class MarkdownChat : Page
{
    private ChatThread thread_;
    private ConversationLayout conv_;
    private MessageLayout[size_t] rows_;
    private ChatScroll scroll_;
    private ScrollAnchor anchor_;
    private bool mask_;
    private HitBox button_;
    // The scrollbar, for dragging.
    private double trackX_ = 0, trackY_ = 0, trackH_ = 0, thumbH_ = 0;
    private bool dragging_;
    private double dragFrom_ = 0, dragScroll_ = 0;
    // The width sweep.
    private bool sweeping_;
    private double sweepStart_ = -1;
    private int sweepFrames_;
    // What it costs.
    private double fontsMs_ = 0, generateMs_ = 0, textWorkMs_ = 0, firstFrameMs_ = 0, layoutUs_ = 0;
    // When the thread was built and the shell first needed the kit, after start.
    private double builtAtMs_ = 0, paintAtMs_ = 0;
    // Building on a worker while the window comes up (`preload`).
    private Thread loader_;
    private bool ready_, preloaded_;
    private double worstResizeLayoutUs_ = 0, worstResizeFrameUs_ = 0;
    private size_t resizeFrames_;
    private size_t bytes_, cacheBytes_, rssBytes_;
    private bool reported_;
    private uint threadsUsed_ = 1;

    string name() => "Markdown Chat";
    string blurb() => "10,000 virtualized Markdown messages: exact heights, anchored resizes, bidi lines.";
    string credit() => "Pretext demo by Cheng Lou";

    private static Style body(Variant v, bool bold, bool italic)
    {
        final switch (v)
        {
        case Variant.body:
            return Style(Family.sans, 14, bold ? 700 : 400, italic);
        case Variant.heading1:
            return Style(Family.serif, 20, 700, italic, 20 * headingLetterSpacingEm);
        case Variant.heading2:
            return Style(Family.serif, 17, 700, italic, 17 * headingLetterSpacingEm);
        }
    }

    private static immutable Style codeStyle = Style(Family.mono, 12, 600);
    private static immutable Style chipStyle = Style(Family.sans, 11, 700);
    private static immutable Style codeBlockStyle = Style(Family.mono, 12, 500);
    private static immutable Style markerStyle = Style(Family.mono, 11, 600);

    /**
    Starts building the thread on a worker, while the window and the GPU
    come up on this one. The worker opens faces in `kit` and grows its
    caches, so nothing else may use `kit` until `settle` has joined it: the
    shell calls `settle` before any paint or event, whichever page is
    current by then.
    */
    void preload(Kit kit)
    {
        assert(thread_ is null && loader_ is null);
        preloaded_ = true;
        loader_ = new Thread({ build(kit); });
        loader_.start();
    }

    /// Waits for the build `preload` started, if it is still running;
    /// rethrows what it threw. The kit is this thread's again after it.
    void settle()
    {
        if (loader_ is null)
            return;
        paintAtMs_ = (MonoTime.currTime - chatAppStart).total!"usecs" / 1000.0;
        auto loader = loader_;
        loader_ = null;
        loader.join(); // rethrows what the build threw
        ready_ = true;
    }

    /**
    Ends the page: joins a build still running, keeping what it threw to
    itself (the app is ending), and stops the thread's workers.
    */
    void close()
    {
        if (loader_ !is null)
        {
            auto loader = loader_;
            loader_ = null;
            cast(void) loader.join(false);
        }
        if (thread_ !is null)
            thread_.close();
    }

    private void build(Kit kit)
    {
        import chat_data : ChatSpec;

        const t0 = MonoTime.currTime;
        // The messages are generated beside the opening of the faces.
        const(ChatSpec)[] specs;
        auto generator = new Thread({
            const g0 = MonoTime.currTime;
            specs = createChatSpecs(max(chatMessageCount, 3));
            generateMs_ = micros(g0) / 1000;
        });
        generator.start();
        // Joined however the build ends: it writes `specs` and this page.
        bool joined;
        scope (failure)
            if (!joined)
                cast(void) generator.join(false);
        ChatFonts fonts;
        foreach (v; 0 .. 3)
            foreach (k; 0 .. 4)
                fonts.text[v][k] = kit.font(body(cast(Variant) v, (k & 2) != 0, (k & 1) != 0));
        fonts.code = kit.font(codeStyle);
        fonts.chip = kit.font(chipStyle);
        fonts.codeBlock = kit.font(codeBlockStyle);
        fonts.marker = kit.font(markerStyle);
        fontsMs_ = micros(t0) / 1000;
        auto thread = new ChatThread(kit.engine, fonts);
        scope (failure)
            thread.close();
        joined = true;
        generator.join();
        threadsUsed_ = chatThreads ? chatThreads : cast(uint) max(1, min(totalCPUs, 8, specs.length / 2_500));
        thread.add(specs, threadsUsed_);
        thread_ = thread;
        textWorkMs_ = micros(t0) / 1000;
        bytes_ = thread_.bytes;
        foreach (i; 0 .. kit.engine.faceCount)
            cacheBytes_ += kit.engine.face(FaceId(cast(ubyte) i)).cacheBytes;
        rssBytes_ = rss();
        if (chatAt < thread_.messages.length)
        {
            scroll_.anchorEnd = false;
            anchor_ = ScrollAnchor(chatAt, 0);
        }
        if (chatStress)
            startSweep();
        builtAtMs_ = (MonoTime.currTime - chatAppStart).total!"usecs" / 1000.0;
    }

    private static size_t rss()
    {
        import std.file : readText;
        import std.array : split;
        import std.conv : to;
        try
            return readText("/proc/self/statm").split[1].to!size_t * 4096;
        catch (Exception)
            return 0;
    }

    private void startSweep()
    {
        sweeping_ = true;
        sweepStart_ = -1;
        sweepFrames_ = 0;
        worstResizeLayoutUs_ = worstResizeFrameUs_ = 0;
        resizeFrames_ = 0;
    }

    void paint(ref Frame f)
    {
        const frame0 = MonoTime.currTime;
        auto kit = f.kit;
        if (!ready_)
        {
            assert(loader_ is null, "the shell settles a preload before it paints");
            paintAtMs_ = (frame0 - chatAppStart).total!"usecs" / 1000.0;
            build(kit);
            ready_ = true;
        }

        // The viewport: the page, or during the sweep a narrower one.
        double vw = f.width;
        if (sweeping_)
        {
            if (sweepStart_ < 0)
                sweepStart_ = f.time;
            const t = (f.time - sweepStart_) / 3.0;
            vw = 300 + (f.width - 300) * (0.5 + 0.5 * cos(2 * PI * t));
            f.animating = true;
            ++sweepFrames_;
        }
        const vh = f.height;
        const banner = occlusionBannerHeightFor(vh);
        const chatWidth = maxChatWidthFor(vw);

        // Read, compute, then scroll (markdown-chat.ts:106-183).
        const t0 = MonoTime.currTime;
        const relayout = conv_.chatWidth != chatWidth;
        if (scroll_.takeScrolled() && conv_.tops.length)
        {
            anchor_ = findScrollAnchor(conv_, scroll_.top, vh, banner);
            scroll_.anchorEnd = false;
        }
        const anchoredTop = scroll_.anchorEnd || !conv_.tops.length ? double.nan : conv_.tops[anchor_.index];
        if (relayout)
        {
            thread_.layoutConversation(conv_, chatWidth);
            rows_.clear();
        }
        const canvasHeight = conv_.totalHeight + banner * 2;
        const endScrollTop = canvasHeight - vh;
        scroll_.settle(endScrollTop, !scroll_.anchorEnd && conv_.tops[anchor_.index] != anchoredTop
            ? conv_.tops[anchor_.index] - anchor_.offset : double.nan);
        const range = findVisibleRange(conv_, scroll_.top, vh, banner);
        foreach (i; rows_.keys)
            if (i < range[0] || i >= range[1])
                rows_.remove(i);
        foreach (i; range[0] .. range[1])
            if (i !in rows_)
                rows_[i] = thread_.layoutMessage(i, chatWidth);
        layoutUs_ = micros(t0);
        f.layoutMicros += layoutUs_;

        // Paint.
        kit.fill(f.x, f.y, f.width, f.height, rgb(page));
        const chatLeft = f.x + (f.width - chatWidth) / 2;
        foreach (i; range[0] .. range[1])
            paintMessage(kit, i, rows_[i], chatLeft, f.y + banner + conv_.tops[i] - scroll_.top);
        paintBanners(kit, f, banner, chatWidth);
        paintScrollbar(kit, f, canvasHeight);
        if (button_.contains(f.pointerX, f.pointerY))
            f.cursor = Affordance.activate;

        const frameUs = micros(frame0);
        if (relayout && conv_.chatWidth >= 0 && firstFrameMs_ > 0)
        {
            ++resizeFrames_;
            worstResizeLayoutUs_ = max(worstResizeLayoutUs_, layoutUs_);
            worstResizeFrameUs_ = max(worstResizeFrameUs_, frameUs);
        }
        if (firstFrameMs_ == 0)
            firstFrameMs_ = (MonoTime.currTime - chatAppStart).total!"usecs" / 1000.0;
        report();
    }

    private void report()
    {
        if (!reported_)
        {
            reported_ = true;
            // The text work (fonts, generating, parsing, preparing) and,
            // when it ran beside the window's start, where it ended against
            // the first paint: the first frame waits for the later of the two.
            writefln("markdown-chat: %s messages, %s blocks · fonts %.0f ms (generated %.0f ms beside) · parsed %.0f ms"
                ~ " + prepared %.0f ms more (%s threads) · text work %.0f ms%s · kit first needed %.0f ms after start,"
                ~ " thread built %.0f ms · first frame %.0f ms after start · prepared %.1f MB + width caches %.1f MB"
                ~ " · RSS %.0f MB", thread_.messages.length, thread_.blockCount, fontsMs_, generateMs_,
                thread_.parseMs, thread_.prepareMs, threadsUsed_, textWorkMs_,
                preloaded_ ? ", beside the window's start" : "",
                paintAtMs_, builtAtMs_, firstFrameMs_, bytes_ / 1e6, cacheBytes_ / 1e6, rssBytes_ / 1e6);
            stdout.flush();
        }
        if (sweeping_ && sweepFrames_ % 10 == 0)
        {
            writefln("markdown-chat: width sweep, %s relayout frames · worst layout %.2f ms · worst frame (CPU) %.2f ms",
                resizeFrames_, worstResizeLayoutUs_ / 1000, worstResizeFrameUs_ / 1000);
            stdout.flush();
        }
    }

    // The bubble and its blocks (markdown-chat.ts:225-394).
    private void paintMessage(Kit kit, size_t index, ref const MessageLayout m, double chatLeft, double top)
    {
        const role = thread_.messages[index].role;
        const left = chatLeft + m.left, height = conv_.heights[index];
        if (role == Role.user)
        {
            kit.shadow(left, top, m.width, height, 16, 14, 0, rgb(0x000000, 0.09), 0, 6);
            kit.rounded(left, top, m.width, height, 16, mix(rgb(userBubble), rgb(0xffffff), 0.04f));
            kit.rounded(left + 1, top + 1, m.width - 2, height - 2, 15, rgb(userBubble));
        }
        const inset = m.contentInsetX, contentWidth = m.width - inset * 2;
        // From the block's starting side: the left, or for right-to-left the right.
        double startX(bool rtl, double offset, double width)
            => rtl ? left + m.width - offset - width : left + offset;
        foreach (ref rail; m.rails)
            kit.rounded(startX(rail.rtl, inset + rail.left, 3), top + rail.top, 3, rail.height, 1.5,
                rgb(0x9ea6b2, 0.18));
        foreach (ref bl; m.blocks)
        {
            const b = &thread_.block(bl.block);
            const rtl = b.rtl != 0;
            const y = top + bl.top;
            if (b.marker !is null)
            {
                const markerTop = b.kind == BlockKind.inline ? (b.lineHeight - markerFontSize) / 2
                    : b.kind == BlockKind.code ? codeBlockPaddingY + (codeLineHeight - markerFontSize) / 2
                    : (bl.height - markerFontSize) / 2;
                const w = kit.width(b.marker, markerStyle);
                kit.text(b.marker, markerStyle, cast(float) startX(rtl, inset + b.markerLeft, w),
                    kit.baselineIn(y + markerTop, markerFontSize, markerStyle), rgb(muted));
            }
            final switch (b.kind)
            {
            case BlockKind.inline:
                paintInline(kit, *b, bl, role, rtl ? left + m.width - inset - b.contentLeft : left + inset + b.contentLeft,
                    rtl, y);
                break;
            case BlockKind.code:
                {
                    const bx = startX(rtl, inset + b.contentLeft, bl.width);
                    const box = rgb(role == Role.user ? userCode : assistantCode);
                    kit.rounded(bx, y, bl.width, bl.height, 10, mix(box, rgb(0xffffff), 0.035f));
                    kit.rounded(bx + 1, y + 1, bl.width - 2, bl.height - 2, 9, box);
                    // Code reads left to right inside its box, whichever side the box starts from.
                    foreach (k, ref line; bl.lines)
                        kit.drawLine(b.prepared, line, cast(float) (bx + codeBlockPaddingX),
                            kit.baselineIn(y + codeBlockPaddingY + k * codeLineHeight, codeLineHeight, codeBlockStyle),
                            rgb(ink));
                    break;
                }
            case BlockKind.rule:
                {
                    const w = max(1.0, contentWidth - b.contentLeft);
                    kit.fill(startX(rtl, inset + b.contentLeft, w), y + floor(bl.height / 2), w, 1, rgb(ruleColour));
                    break;
                }
            }
        }
    }

    // One line box per line; runs in visual order from lineRuns, pills and
    // decorations first, then the glyphs.
    private void paintInline(Kit kit, ref const ChatBlock b, ref const BlockLayout bl, Role role, double edge, bool rtl,
        double top)
    {
        const lh = b.lineHeight;
        const para = body(b.variant, false, false);
        const pill = rgb(role == Role.user ? assistantCode : userBubble);
        const codeAsc = kit.ascent(codeStyle), codeDesc = kit.descent(codeStyle);
        const chipAsc = kit.ascent(chipStyle), chipDesc = kit.descent(chipStyle);
        foreach (k, ref line; bl.lines)
        {
            const x = rtl ? edge - line.width : edge;
            const baseline = kit.baselineIn(top + k * lh, lh, para);
            // Pills, and the decoration span of each linked or struck item.
            LineDecorations deco;
            deco.onPill = (double from, double to, bool chip) {
                const a = chip ? chipAsc : codeAsc, d = chip ? chipDesc : codeDesc;
                const t = baseline - a - (chip ? 3 : 2), h = a + d + (chip ? 6 : 5);
                kit.rounded(from, t, to - from, h, chip ? h / 2 : 8, pill);
            };
            deco.onSpan = (size_t item, double from, double to) {
                const st = b.styles[item];
                const size = b.prepared.itemInfo[item].font.size;
                if (st.link)
                    kit.fill(from, baseline + 0.14 * size + 0.5, to - from, 1, rgb(accent));
                if (st.strike)
                    kit.fill(from, baseline - 0.3 * size, to - from, 1, st.link ? rgb(accent) : rgb(ink));
            };
            lineRuns!((LineRun r) => deco.run(r, x + r.x, b.styles[r.item], b.styles[r.paddedItem]))(b.prepared, line);
            deco.finish(); // an item the line wraps inside
            kit.drawLine(b.prepared, line, cast(float) x, baseline, rgb(ink), PaintOptions.init, (size_t item) {
                const st = b.styles[item];
                return st.link || st.kind == PieceKind.chip ? rgb(accent) : rgb(ink);
            });
        }
    }

    private void paintBanners(Kit kit, ref Frame f, double banner, double chatWidth)
    {
        const bw = min(f.width, chatWidth), bx = f.x + (f.width - bw) / 2;
        foreach (bottom; [false, true])
        {
            const y0 = bottom ? f.y + f.height - banner : f.y;
            if (mask_)
            {
                kit.shadow(bx, y0, bw, banner, 0, 18, 0, rgb(0x000000, 0.12), 0, 8);
                kit.fill(bx, y0, bw, banner, rgb(page, 0.58));
                continue;
            }
            // The CSS gradient: solid to 68%, then 0.92 at 82%, 0.62 at 92%, 0 at 100%.
            foreach (row; 0 .. cast(int) banner)
            {
                const t = (row + 0.5) / banner;
                const a = t <= 0.68 ? 1.0 : t <= 0.82 ? 1 - 0.08 * (t - 0.68) / 0.14
                    : t <= 0.92 ? 0.92 - 0.30 * (t - 0.82) / 0.10 : 0.62 * (1 - (t - 0.92) / 0.08);
                kit.fill(bx, bottom ? y0 + banner - row - 1 : y0 + row, bw, 1, rgb(page, cast(float) a));
            }
        }
        // The toggle, centred in the top banner.
        const compact = banner < occlusionBannerHeight;
        const size = compact ? 11.0 : 12.0;
        const st = Style(Family.mono, size, 600, false, size * 0.01);
        const label = mask_ ? "Hide virtualization mask" : "Show virtualization mask";
        const padX = compact ? 12.0 : 14.0, padY = compact ? 8.0 : 10.0;
        const w = kit.width(label, st) + padX * 2 + 2, h = size + padY * 2 + 2;
        const x = f.x + (f.width - w) / 2, y = f.y + (banner - h) / 2;
        button_ = HitBox(x, y, w, h);
        kit.shadow(x, y, w, h, h / 2, 18, 0, rgb(0x000000, 0.14), 0, 8);
        kit.rounded(x, y, w, h, h / 2, mix(rgb(0x394048), rgb(0xffffff), 0.06f));
        kit.rounded(x + 1, y + 1, w - 2, h - 2, h / 2 - 1, rgb(0x394048, mask_ ? 0.98 : 0.92));
        kit.text(label, st, cast(float) (x + padX + 1), kit.baselineIn(y + 1 + padY, size, st), rgb(accent));

        // What it costs, beside the toggle, or in the bottom banner when narrow.
        const sst = Style(Family.mono, 10, 400);
        const l1 = format!"%,d msgs · first frame %.0f ms · %.1f MB"(thread_.messages.length, firstFrameMs_,
            (bytes_ + cacheBytes_) / 1e6);
        const l2 = resizeFrames_ ? format!"layout %.0f µs · worst resize %.2f ms"(layoutUs_,
            worstResizeLayoutUs_ / 1000) : format!"layout %.0f µs · press w to sweep the width"(layoutUs_);
        const room = (bw - w) / 2 - 20;
        if (room >= kit.width(l2, sst) + 8 && room >= kit.width(l1, sst) + 8)
        {
            kit.text(l1, sst, cast(float) (bx + 16), cast(float) (f.y + banner / 2 - 4), rgb(muted, 0.85));
            kit.text(l2, sst, cast(float) (bx + 16), cast(float) (f.y + banner / 2 + 9), rgb(muted, 0.85));
        }
        else
        {
            const yb = f.y + f.height - banner;
            kit.textCentred(l1, sst, f.x + f.width / 2, cast(float) (yb + banner / 2 - 2), rgb(muted, 0.85));
            kit.textCentred(l2, sst, f.x + f.width / 2, cast(float) (yb + banner / 2 + 11), rgb(muted, 0.85));
        }
    }

    // An overlay scrollbar over the whole history: exact, since every height is.
    private void paintScrollbar(Kit kit, ref Frame f, double canvasHeight)
    {
        trackX_ = f.x + f.width - 12;
        trackY_ = f.y;
        trackH_ = f.height;
        if (canvasHeight <= f.height)
            return;
        thumbH_ = max(28.0, f.height * f.height / canvasHeight);
        const t = scroll_.endTop > 0 ? scroll_.top / scroll_.endTop : 0;
        kit.rounded(trackX_ + 3, trackY_ + (trackH_ - thumbH_) * t, 6, thumbH_, 3,
            rgb(0xffffff, dragging_ ? 0.32 : 0.18));
    }

    private void scrollTo(double top)
    {
        scroll_.scrollTo(top);
    }

    void event(ref Frame f, in Event e)
    {
        if (!ready_)
            return; // the thread is still being built
        e.match!(
            (in PointerEvent p) {
                if (p.action == PointerAction.press)
                {
                    if (button_.contains(p.pos.x, p.pos.y))
                        mask_ = !mask_;
                    else if (p.pos.x >= trackX_ && p.pos.y >= trackY_ && trackH_ > thumbH_)
                    {
                        dragging_ = true;
                        dragFrom_ = p.pos.y;
                        // A press off the thumb jumps there first.
                        const t = scroll_.endTop > 0 ? scroll_.top / scroll_.endTop : 0;
                        const thumbY = trackY_ + (trackH_ - thumbH_) * t;
                        if (p.pos.y < thumbY || p.pos.y > thumbY + thumbH_)
                            scrollTo((p.pos.y - trackY_ - thumbH_ / 2) / (trackH_ - thumbH_) * scroll_.endTop);
                        dragScroll_ = scroll_.top;
                    }
                }
                else if (p.action == PointerAction.drag && dragging_)
                    scrollTo(dragScroll_ + (p.pos.y - dragFrom_) / (trackH_ - thumbH_) * scroll_.endTop);
                else if (p.action == PointerAction.release || p.action == PointerAction.leave)
                    dragging_ = false;
            },
            (in WheelEvent w) { scrollTo(scroll_.top + w.exactY * 40); },
            (in KeyEvent k) {
                if (k.action == KeyAction.release)
                    return;
                if (k.ch == 'w')
                {
                    if (sweeping_)
                        sweeping_ = false;
                    else
                        startSweep();
                }
                else if (k.ch == 'm')
                    mask_ = !mask_;
                else if (k.key == Key.home)
                    scrollTo(0);
                else if (k.key == Key.end)
                    scroll_.toEnd();
                else if (k.key == Key.pageDown)
                    scrollTo(scroll_.top + f.height * 0.8);
                else if (k.key == Key.pageUp)
                    scrollTo(scroll_.top - f.height * 0.8);
            },
            (in _) {},
        );
    }
}

@("pages.markdown_chat.ChatScroll.endAfterScroll")
@safe pure nothrow @nogc unittest
{
    ChatScroll s;
    s.settle(1000, double.nan);
    assert(s.top == 1000 && s.anchorEnd);
    // A wheel up, then End, before the next frame: End wins.
    s.scrollTo(600);
    s.toEnd();
    if (s.takeScrolled())
        s.anchorEnd = false;
    s.settle(1000, double.nan);
    assert(s.anchorEnd && s.top == 1000);
}

@("pages.markdown_chat.ChatScroll.scrollAfterEnd")
@safe pure nothrow @nogc unittest
{
    // A frame's scroll handling, as `MarkdownChat.paint` does it.
    static void frame(ref ChatScroll s, double endTop)
    {
        if (s.takeScrolled())
            s.anchorEnd = false;
        s.settle(endTop, double.nan);
    }

    static ChatScroll at600()
    {
        ChatScroll s;
        s.settle(1000, double.nan);
        s.scrollTo(600);
        frame(s, 1000);
        assert(s.top == 600 && !s.anchorEnd);
        return s;
    }

    // End, a frame, then a wheel up 100 px: 100 px above the end.
    auto apart = at600();
    apart.toEnd();
    frame(apart, 1000);
    apart.scrollTo(apart.top - 100);
    frame(apart, 1000);
    assert(!apart.anchorEnd && apart.top == 900);

    // The same two events in one frame land at the same place.
    auto together = at600();
    together.toEnd();
    together.scrollTo(together.top - 100);
    frame(together, 1000);
    assert(!together.anchorEnd && together.top == 900);

    // End alone, while the content grows before the frame: the new end.
    auto grown = at600();
    grown.toEnd();
    frame(grown, 1400);
    assert(grown.anchorEnd && grown.top == 1400);
}

/**
A line's pills (inline code, image chips) and decoration spans (links,
strikes), from its runs in visual order (`lineRuns`). Each covers an item's
runs that are visually adjacent. Bidi reordering can put another item's run
between two of an item's: that ends one fragment and the next run opens
another, as CSS splits an inline box, with the item's padding only where
its own part of the line starts and ends.
*/
package struct LineDecorations
{
    /// Draws a pill from `from` to `to` (`chip`: an image chip's).
    void delegate(double from, double to, bool chip) onPill;
    /// Draws `item`'s decorations from `from` to `to`.
    void delegate(size_t item, double from, double to) onSpan;
    private size_t pillItem_ = size_t.max, spanItem_ = size_t.max;
    private double pillFrom_ = 0, pillTo_ = 0, spanFrom_ = 0, spanTo_ = 0;
    private bool pillChip_;

    /**
    The run `r`, its left edge at `left`, in `style` (its item's) and
    `padded` (the style of the item whose padding it sits in: a hyphen sits
    in that of the text it follows).
    */
    void run(in LineRun r, double left, ItemStyle style, ItemStyle padded)
    {
        if (padded.kind == PieceKind.code || padded.kind == PieceKind.chip)
        {
            const chip = padded.kind == PieceKind.chip;
            const pad = chip ? imagePaddingX : inlineCodePaddingX;
            // One pill per adjacent run of the item, across the spaces inside it.
            if (r.itemStart || pillItem_ != r.paddedItem)
            {
                endPill();
                pillItem_ = r.paddedItem;
                pillFrom_ = r.itemStart ? left - pad : left;
            }
            pillTo_ = left + r.width;
            pillChip_ = chip;
            if (r.itemEnd)
            {
                pillTo_ += pad;
                endPill();
            }
        }
        else
            endPill();
        if (style.link || style.strike)
        {
            // Spaces are not runs: the gap they leave stays inside the span.
            if (spanItem_ == r.item && left <= spanTo_ + 8)
                spanTo_ = left + r.width;
            else
            {
                endSpan();
                spanItem_ = r.item;
                spanFrom_ = left;
                spanTo_ = left + r.width;
            }
        }
        else
            endSpan();
    }

    /// Ends the line: draws what is still open.
    void finish()
    {
        endPill();
        endSpan();
    }

    private void endPill()
    {
        if (pillItem_ == size_t.max)
            return;
        onPill(pillFrom_, pillTo_, pillChip_);
        pillItem_ = size_t.max;
    }

    private void endSpan()
    {
        if (spanItem_ == size_t.max)
            return;
        onSpan(spanItem_, spanFrom_, spanTo_);
        spanItem_ = size_t.max;
    }
}

@("markdownChat.LineDecorations.bidiSplitItems")
@system unittest
{
    // An RTL line ``مرحبا `عالم abc` def `ghi` `` in visual order, left to
    // right: item 1's "abc" (its start), plain "def", item 3's "ghi"
    // (whole), item 1's "عالم" (its end), the paragraph's own text.
    alias C = ItemStyle.code, T = () => ItemStyle.text(Variant.body, false, false, false, false);
    static LineRun at(size_t item, float x, float w, bool start, bool end)
        => LineRun(null, item, 0, 2, x, w, false, false, start, end, item);
    double[3][] pills;
    LineDecorations d;
    d.onPill = (double from, double to, bool chip) { pills ~= [from, to, chip]; };
    d.onSpan = (size_t, double, double) {};
    const ItemStyle[5] styles = [T(), C(), T(), C(), T()];
    foreach (r; [at(1, 0, 30, true, false), at(2, 34, 30, false, false), at(3, 68, 30, true, true),
            at(1, 102, 40, false, true), at(0, 146, 50, true, true)])
        d.run(r, r.x, styles[r.item], styles[r.paddedItem]);
    d.finish();
    // Three pills: "abc" padded at its start only, "ghi" whole, "عالم" at
    // its end only; none behind "def", and "abc"'s is not dropped.
    const pad = inlineCodePaddingX;
    assert(pills == [[-pad, 30, 0], [68 - pad, 98 + pad, 0], [102, 142 + pad, 0]]);
}

@("markdownChat.LineDecorations.spanEndsAtAnotherItem")
@system unittest
{
    // A link split around a narrow plain run (under 8 px) is two spans,
    // not one under the plain text.
    alias L = () => ItemStyle.text(Variant.body, false, false, false, true);
    alias T = () => ItemStyle.text(Variant.body, false, false, false, false);
    double[2][] spans;
    LineDecorations d;
    d.onPill = (double, double, bool) {};
    d.onSpan = (size_t item, double from, double to) { spans ~= [from, to]; };
    const ItemStyle[2] styles = [L(), T()];
    foreach (r; [LineRun(null, 0, 0, 1, 0, 20), LineRun(null, 1, 0, 1, 20, 5), LineRun(null, 0, 0, 1, 25, 20)])
        d.run(r, r.x, styles[r.item], styles[r.item]);
    d.finish();
    assert(spans == [[0, 20], [25, 45]]);
}
