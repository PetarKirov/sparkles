/**
Bubbles (pretext `pages/demos/bubbles.ts`, `bubbles.model.ts`,
`bubbles.html`): the same chat twice, side by side. On the left every
bubble is sized the way CSS `width: fit-content` under a `max-width` sizes
it: a bubble whose text wraps takes the whole max-width. On the right each
bubble is shrinkwrapped: a binary search over widths finds the narrowest one
that keeps the line count, and the bubble is as wide as its widest line
there. The dead space the first chat paints is counted in pixels.

Bubbles are 15 px sans on a 20 px line, 8 × 12 px of padding, rounded 16 px
with a 4 px tail corner; the bubble's max-width is 80% of the chat, whose
width a slider sets (220 px up to the column). Where pretext hands the text
to the browser to wrap and to order bidi runs, here the page wraps and draws
it itself, right-to-left paragraphs aligned to the right.
*/
module pages.bubbles;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.math : ceil, floor, round, sqrt;

import sparkles.input : Event, match, PointerEvent, WheelEvent;
import sparkles.shaders : vec4;
import sparkles.text_layout;
import sparkles.ui.image : ImageHandle;

import kit;

// ---------------------------------------------------------------------------
// The model (pretext `bubbles.model.ts`).

/// The bubbles' line height and padding (pretext `bubbles.html`: `bubblePage`).
enum bubbleLineHeight = 20.0, bubblePadX = 12.0, bubblePadY = 8.0;

/// A paragraph's lines at a width: their count, height and widest line.
struct WrapMetrics
{
    size_t lineCount;
    double height = 0;
    double maxLineWidth = 0;
}

/// `p`'s lines at `maxWidth` (pretext `bubbles.model.ts:59-69`, `collectWrapMetrics`).
WrapMetrics collectWrapMetrics(ref const Prepared p, double maxWidth) @safe pure nothrow @nogc
{
    const s = lineStats(p, cast(float) maxWidth);
    return WrapMetrics(s.lineCount, s.lineCount * bubbleLineHeight, s.maxLineWidth);
}

/**
The lines of `p` at the narrowest whole-pixel width that wraps it into no
more lines than `maxWidth` does (pretext `bubbles.model.ts:71-87`,
`findTightWrapMetrics`): a binary search over `[1, ceil(maxWidth)]` that
only counts lines, then the widest line at the width found.
*/
WrapMetrics findTightWrapMetrics(ref const Prepared p, double maxWidth) @safe pure nothrow @nogc
{
    const initial = collectWrapMetrics(p, maxWidth);
    int lo = 1, hi = max(1, cast(int) ceil(maxWidth));
    while (lo < hi)
    {
        const mid = (lo + hi) / 2;
        if (layout(p, mid, bubbleLineHeight).lineCount <= initial.lineCount)
            hi = mid;
        else
            lo = mid + 1;
    }
    return collectWrapMetrics(p, lo);
}

/// One bubble's width under each rule, and its lines.
struct BubbleWidths
{
    /// What CSS `fit-content` under the max-width paints, and the shrinkwrapped width.
    double cssWidth = 0, tightWidth = 0;
    /// The bubble's height (the same under both rules: the line count is kept).
    double height = 0;
}

/**
Sizes every bubble of `bubbles` both ways into `widths` and returns the
pixels CSS wastes: the area between each CSS bubble and its shrinkwrapped
width (pretext `bubbles.model.ts:89-112`, `computeBubbleRender`).
*/
double computeBubbleRender(P)(const(P)[] bubbles, double bubbleMaxWidth, BubbleWidths[] widths)
if (is(P : const Prepared))
in (widths.length >= bubbles.length)
{
    const contentMaxWidth = bubbleMaxWidth - bubblePadX * 2;
    double wasted = 0;
    foreach (i, ref p; bubbles)
    {
        const css = collectWrapMetrics(p, contentMaxWidth);
        const tight = findTightWrapMetrics(p, contentMaxWidth);
        // CSS `width: fit-content` under a `max-width`: text that fits on one
        // line gets its own width, text that wraps the whole max-width.
        const cssWidth = css.lineCount > 1 ? bubbleMaxWidth : css.maxLineWidth + bubblePadX * 2;
        const tightWidth = ceil(tight.maxLineWidth) + bubblePadX * 2;
        const cssHeight = css.height + bubblePadY * 2;
        wasted += max(0.0, cssWidth - tightWidth) * cssHeight;
        widths[i] = BubbleWidths(cssWidth, tightWidth, cssHeight);
    }
    return wasted;
}

/// A pixel count with thousands separators (pretext `formatPixelCount`).
string formatPixelCount(double value) @safe => format!"%,d"(cast(long) round(value));

/// The page's geometry at a viewport width (pretext `bubbles.html`: `getGeometry`).
struct Geometry
{
    bool narrow;
    double pageWidth = 0, columnWidth = 0;
    int minChatWidth, maxChatWidth, chatWidth, bubbleMaxWidth;

    ///
    this(double viewportWidth, int requestedChatWidth) @safe pure nothrow @nogc
    {
        narrow = viewportWidth <= 760;
        pageWidth = min(1080.0, viewportWidth - (narrow ? 20 : 32));
        columnWidth = narrow ? pageWidth : (pageWidth - gridGap) / 2;
        minChatWidth = 220;
        maxChatWidth = max(minChatWidth, cast(int) floor(columnWidth - panelPadX * 2));
        chatWidth = min(requestedChatWidth, maxChatWidth);
        bubbleMaxWidth = cast(int) floor(chatWidth * 0.8);
    }
}

private enum gridGap = 16.0, panelPadX = 18.0, panelPadY = 18.0;

// ---------------------------------------------------------------------------
// The page.

private struct Message
{
    bool sent;
    string text;
}

// pretext `bubbles.html:227-235`.
private immutable Message[7] messages = [
    Message(false, "Yo did you see the new Pretext library?"),
    Message(true, "yeah! It measures text without the DOM. Pure JavaScript arithmetic"),
    Message(false, "That shrinkwrap demo is wild it finds the exact minimum width for multiline text. "
        ~ "CSS can't do that."),
    Message(true, "성능 최적화가 정말 많이 되었더라고요 🎉"),
    Message(false, "Oh wow it handles CJK and emoji too??"),
    Message(true, "كل شيء! Mixed bidi, grapheme clusters, whatever you want. Try resizing"),
    Message(true, "the best part: zero layout reflow. You could shrinkwrap 10,000 bubbles and the browser "
        ~ "wouldn't even blink"),
];

// The prose, `code` in mono and **strong** in bold.
private enum intro = "With CSS `width: fit-content`, a bubble whose text wraps is as wide as its `max-width`, "
    ~ "which leaves dead space beside the lines. text-layout finds the tightest width that still wraps to the "
    ~ "exact same number of lines, gives its bubbles only that width, and wraps, aligns and draws their text "
    ~ "itself, bidi included.";
private enum cssBlurb = "Uses `width: fit-content` and a `max-width` of 80% of the chat. Text that fits on one "
    ~ "line gets a bubble of its own width. Text that wraps gets the whole `max-width`, however short its lines.";
private enum shrinkBlurb = "Uses `layout()` to binary-search the tightest width with the same line count, and "
    ~ "`lineStats()` for its widest line. Zero wasted pixels. No text measurement in the resize path.";
private enum whyText = "CSS picks a box's width before it breaks the lines. `fit-content` is the width of the "
    ~ "text on one line, capped at the room the box may take, here its `max-width`. If a paragraph is too long "
    ~ "for one line and wraps to 3, the box takes all of that room, and stays that wide even when all 3 lines "
    ~ "end up shorter. `text-wrap: balance` evens the lines out, but the box stays as wide. There's no CSS "
    ~ "property to say “make the box the narrowest width that still produces exactly 3 lines.” That requires "
    ~ "**measuring the text at multiple widths and comparing line counts**, which the demo does with one call "
    ~ "to text-layout's `layout()` per width, without measuring text again. Pure arithmetic, no reflows, "
    ~ "instant results.";

private enum
{
    page = 0xf4f1ea,
    panel = 0xfffdf9,
    ink = 0x201b18,
    muted = 0x6d645d,
    rule = 0xd8cec3,
    accent = 0x955f3b,
    accentSoft = 0xf0e4da,
}

/// Bubbles: CSS's width rule against a shrinkwrap, on the same chat.
final class Bubbles : Page
{
    private Paragraph[messages.length] bubbles_;
    private BubbleWidths[messages.length] widths_;
    private Paragraph intro_, cssBlurb_, shrinkBlurb_, why_;
    private bool ready_;
    private int requested_ = 340;
    private Slider slider_ = Slider("", 340, 220, 500);
    private PageScroll scroll; // one `SCV14` axis, in pixels
    private double scroll_ = 0; // where this frame is drawn from

    string name() => "Bubbles";
    string blurb() => "Shrinkwrapped chat bubbles: the narrowest width that keeps the line count.";
    string credit() => "Pretext demo by Cheng Lou";

    private static Style bubbleStyle() => Style(Family.sans, 15);
    private static Style body() => Style(Family.sans, 16);
    private static Style mono() => Style(Family.mono, 12);

    // Prepares `src` with `code` spans in mono 12 and **strong** spans bold.
    private static void prepareRich(Kit kit, ref Paragraph p, string src)
    {
        InlineItem[] items;
        bool code, strong;
        size_t from;
        void flush(size_t to)
        {
            if (to > from)
                items ~= InlineItem(text: src[from .. to],
                    font: kit.font(code ? mono : strong ? Style(Family.sans, 16, 700) : body));
        }
        for (size_t i; i < src.length; ++i)
        {
            if (src[i] == '`')
            {
                flush(i);
                code = !code;
                from = i + 1;
            }
            else if (!code && src[i] == '*' && i + 1 < src.length && src[i + 1] == '*')
            {
                flush(i);
                strong = !strong;
                from = i + 2;
                ++i;
            }
        }
        flush(src.length);
        kit.prepareInline(p, items);
    }

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (!ready_)
        {
            foreach (i, ref m; messages)
                kit.prepare(bubbles_[i], m.text, bubbleStyle);
            prepareRich(kit, intro_, intro);
            prepareRich(kit, cssBlurb_, cssBlurb);
            prepareRich(kit, shrinkBlurb_, shrinkBlurb);
            prepareRich(kit, why_, whyText);
            ready_ = true;
        }
        const g = Geometry(f.width, requested_);
        const x0 = f.x + (f.width - g.pageWidth) / 2;
        scroll_ = scroll.begin(f);
        const top = f.y - scroll_;

        // Layout: both widths of every bubble, and the prose's heights.
        const t0 = MonoTime.currTime;
        const wasted = computeBubbleRender(bubbles_[], g.bubbleMaxWidth, widths_[]);
        const introWidth = min(g.pageWidth, 64 * kit.width("0", body));
        const proseWidth = g.columnWidth - panelPadX * 2;
        const introH = layout(intro_, cast(float) introWidth, 23.2).height;
        const cssBlurbH = layout(cssBlurb_, cast(float) proseWidth, 23.2).height;
        const shrinkBlurbH = layout(shrinkBlurb_, cast(float) proseWidth, 23.2).height;
        f.layoutMicros += (MonoTime.currTime - t0).total!"nsecs" / 1000.0;

        background(kit, f, top);

        // Header.
        double y = top + (g.narrow ? 20 : 28);
        kit.text("DEMO", Style(Family.mono, 12, 400, false, 12 * 0.08), x0, kit.baselineIn(y, 14.4, mono), rgb(accent));
        y += 14.4 + 8;
        const h1 = Style(Family.serif, 32, 700);
        kit.text("Shrinkwrap showdown", h1, x0, kit.baselineIn(y, 34.56, h1), rgb(ink));
        y += 34.56 + 10;
        kit.paragraph(intro_, x0, y, introWidth, 23.2, body, rgb(muted));
        y += introH + 24;

        // Controls: the chat's width.
        const controlsH = 16 * 2 + 14.4 + 2;
        card(kit, x0, y, g.pageWidth, controlsH, 18);
        const cy = y + controlsH / 2;
        const labelW = kit.text("Container width:", mono, x0 + 18, kit.baselineIn(cy - 7.2, 14.4, mono), rgb(muted));
        const valText = format!"%spx"(g.chatWidth);
        const valW = 56.0;
        kit.textRight(valText, mono, x0 + g.pageWidth - 18, kit.baselineIn(cy - 7.2, 14.4, mono), rgb(ink));
        slider_.min = g.minChatWidth;
        slider_.max = g.maxChatWidth;
        slider_.value = g.chatWidth;
        const sx = x0 + 18 + labelW + 16;
        slider_.draw(kit, cast(int) sx, cast(int) (cy - 24), cast(int) (x0 + g.pageWidth - 18 - valW - 16 - sx),
            rgb(ink), rgb(accent), "");
        y += controlsH + 24;

        // The two panels, in one row or stacked.
        double chatH = 16 * 2 + 8 * (messages.length - 1);
        foreach (w; widths_)
            chatH += w.height;
        const chipH = 14.4 + 14;
        double panelH(double blurbH) => panelPadY * 2 + 20.4 + 10 + blurbH + 14 + chipH + 16 + chatH;
        const cssH = panelH(cssBlurbH), shrinkH = panelH(shrinkBlurbH);
        const rowH = max(cssH, shrinkH);
        const shrinkX = g.narrow ? x0 : x0 + g.columnWidth + gridGap;
        const shrinkY = g.narrow ? y + cssH + gridGap : y;
        drawPanel(kit, g, x0, y, g.narrow ? cssH : rowH, "Width-capped (CSS fit-content)", cssBlurb_, cssBlurbH,
            formatPixelCount(wasted), true);
        drawPanel(kit, g, shrinkX, shrinkY, g.narrow ? shrinkH : rowH, "Shrinkwrapped (text-layout)", shrinkBlurb_,
            shrinkBlurbH, "0", false);
        y = (g.narrow ? shrinkY + shrinkH : y + rowH) + 16;

        // Why.
        const whyH = layout(why_, cast(float) (g.pageWidth - 36), 24).height;
        const whyBoxH = 18 * 2 + 23 + 10 + whyH;
        card(kit, x0, y, g.pageWidth, whyBoxH, 20);
        const h2 = Style(Family.serif, 20, 700);
        kit.text("Why can't CSS do this?", h2, x0 + 18, kit.baselineIn(y + 18, 23, h2), rgb(ink));
        kit.paragraph(why_, x0 + 18, y + 18 + 23 + 10, g.pageWidth - 36, 24, body, rgb(muted));
        y += whyBoxH + 40;

        const contentBottom = y + scroll_;
        scroll.end(contentBottom - f.y, f.height);
    }

    /*
    The page's radial gradient (`circle at top`, #fff8f1 → page at 42% →
    #efe8de at the farthest corner of the first 1600 px), rasterized small
    on the CPU whenever the width changes and drawn scaled up.
    */
    private enum gradientW = 64, gradientH = 64, gradientHeight = 1600.0;
    private ubyte[gradientW * gradientH * 4] gradient_;
    private ImageHandle gradientImage_;
    private bool gradientRegistered_;
    private double gradientWidth_ = -1;

    private void background(Kit kit, ref Frame f, double top)
    {
        kit.fill(f.x, f.y, f.width, f.height, rgb(0xefe8de));
        if (f.width != gradientWidth_)
        {
            gradientWidth_ = f.width;
            const far = sqrt(f.width * f.width / 4 + gradientHeight * gradientHeight);
            foreach (j; 0 .. gradientH)
                foreach (i; 0 .. gradientW)
                {
                    const dx = ((i + 0.5) / gradientW - 0.5) * f.width, dy = (j + 0.5) / gradientH * gradientHeight;
                    const t = sqrt(dx * dx + dy * dy) / far;
                    const c = t < 0.42 ? mix(rgb(0xfff8f1), rgb(page), cast(float) (t / 0.42))
                        : mix(rgb(page), rgb(0xefe8de), cast(float) min(1.0, (t - 0.42) / 0.58));
                    const o = (j * gradientW + i) * 4;
                    foreach (k; 0 .. 3)
                        gradient_[o + k] = cast(ubyte) round(c.array[k] * 255);
                    gradient_[o + 3] = 255;
                }
            if (gradientRegistered_)
                kit.replaceImage(gradientImage_, gradient_[], gradientW, gradientH);
            else
            {
                gradientImage_ = kit.addImage(gradient_[], gradientW, gradientH);
                gradientRegistered_ = true;
            }
        }
        kit.image(gradientImage_, f.x, top, f.width, gradientHeight, gradientW, gradientH);
    }

    // A panel-coloured box with the 1 px ring and the soft shadow.
    private static void card(Kit kit, double x, double y, double w, double h, double r)
    {
        kit.shadow(x, y, w, h, r, 40, 0, rgb(0x362817, 0.08), 0, 18);
        kit.rounded(x, y, w, h, r, rgb(rule));
        kit.rounded(x + 1, y + 1, w - 2, h - 2, r - 1, mix(rgb(panel), rgb(0xffffff), 0.08f));
    }

    private void drawPanel(Kit kit, in Geometry g, double x, double y, double h, string title,
        ref const Paragraph blurb, double blurbH, string waste, bool css)
    {
        card(kit, x, y, g.columnWidth, h, 20);
        const ix = x + panelPadX;
        double cy = y + panelPadY;
        const h2 = Style(Family.sans, 17, 600);
        kit.text(title, h2, ix, kit.baselineIn(cy, 20.4, h2), rgb(ink));
        cy += 20.4 + 10;
        kit.paragraph(blurb, ix, cy, g.columnWidth - panelPadX * 2, 23.2, body, rgb(muted));
        cy += blurbH + 14;

        // The metric chip.
        const label = "Wasted pixels: " ~ waste;
        const chipW = kit.width(label, mono) + 20;
        kit.rounded(ix, cy, chipW, 28.4, 14.2, rgb(accentSoft));
        kit.text(label, mono, ix + 10, kit.baselineIn(cy + 7, 14.4, mono), rgb(ink));
        cy += 28.4 + 16;

        // The chat.
        double chatH = 16 * 2 + 8 * (messages.length - 1);
        foreach (w; widths_)
            chatH += w.height;
        kit.rounded(ix, cy, g.chatWidth, chatH, 14, rgb(0x1c1c1e));
        double by = cy + 16;
        foreach (i, ref m; messages)
        {
            const w = css ? widths_[i].cssWidth : widths_[i].tightWidth;
            const bh = widths_[i].height;
            const bx = m.sent ? ix + g.chatWidth - 16 - w : ix + 16;
            bubble(kit, bx, by, w, bh, m.sent);
            kit.paragraph(bubbles_[i], bx + bubblePadX, by + bubblePadY, w - bubblePadX * 2, bubbleLineHeight,
                bubbleStyle, rgb(0xffffff));
            by += bh + 8;
        }
    }

    // A bubble: radius 16, the tail corner (bottom right when sent, bottom left
    // when received) 4: a small box rounded 4 over that corner.
    private static void bubble(Kit kit, double x, double y, double w, double h, bool sent)
    {
        const c = sent ? rgb(0x0b84fe) : rgb(0x2c2c2e);
        kit.rounded(x, y, w, h, 16, c);
        enum patch = 24.0;
        kit.rounded(sent ? x + w - patch : x, y + h - patch, patch, patch, 4, c);
    }

    void event(ref Frame f, in Event e)
    {
        e.match!(
            (in PointerEvent p) {
                if (slider_.event(p))
                    requested_ = cast(int) slider_.value;
            },
            (in WheelEvent w) { scroll.wheel(w); },
            (in _) {},
        );
    }
}

version (unittest)
{
    // A paragraph in a face whose every scalar is 5 px wide.
    private void fixed(ref TextEngine e, ref Prepared p, string text) @safe nothrow @nogc
    {
        const id = e.fixedFace(500).value;
        assert(prepare(e, p, text, Font(FontStack(id), 10)).hasValue);
    }
}

@("pages.bubbles.findTightWrapMetrics")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Prepared p;
    fixed(e, p, "aa bb cc dd ee");
    // At 60 px: "aa bb cc dd" | "ee"; the narrowest 2-line width is 40: "aa bb cc" | "dd ee".
    const css = collectWrapMetrics(p, 60);
    assert(css.lineCount == 2 && css.maxLineWidth == 55 && css.height == 40);
    const tight = findTightWrapMetrics(p, 60);
    assert(tight.lineCount == 2 && tight.maxLineWidth == 40);
    // One line stays one line, at its own width.
    const one = findTightWrapMetrics(p, 200);
    assert(one.lineCount == 1 && one.maxLineWidth == 70);
}

@("pages.bubbles.computeBubbleRender")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Prepared[2] ps;
    fixed(e, ps[0], "aa bb cc dd ee"); // wraps at 60
    fixed(e, ps[1], "hi");             // fits
    BubbleWidths[2] w;
    const wasted = computeBubbleRender(ps[], 60 + bubblePadX * 2, w[]);
    assert(w[0] == BubbleWidths(84, 64, 56));
    assert(w[1] == BubbleWidths(34, 34, 36));
    assert(wasted == 20 * 56);
}

@("pages.bubbles.Geometry")
@safe pure nothrow @nogc unittest
{
    const wide = Geometry(1400, 340);
    assert(!wide.narrow && wide.pageWidth == 1080 && wide.columnWidth == 532);
    assert(wide.maxChatWidth == 496 && wide.chatWidth == 340 && wide.bubbleMaxWidth == 272);
    const narrow = Geometry(500, 340);
    assert(narrow.narrow && narrow.pageWidth == 480 && narrow.maxChatWidth == 444 && narrow.chatWidth == 340);
    assert(Geometry(300, 340).chatWidth == 244);
}

@("pages.bubbles.formatPixelCount")
@safe unittest
{
    assert(formatPixelCount(1234567.4) == "1,234,567");
    assert(formatPixelCount(0) == "0");
}
