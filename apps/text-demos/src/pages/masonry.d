/**
Masonry (pretext `pages/demos/masonry/index.ts`): 1904 cards of text in
shortest-column-first columns, every card's height from its prepared text.

All cards are prepared once; every frame, scroll frames included, lays all
of them out again (the immediate-mode rule pretext applies on purpose, which
shows what layout costs), then draws only the cards near the viewport.
Cards are white, rounded 8 px with a light shadow, 15 px sans on a 22 px
line inside 16 px of padding, 12 px apart, on #f0f0f0. The page scrolls
with the wheel, smoothed, and shows no scrollbar.
*/
module pages.masonry;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.json : parseJSON;
import std.math : abs, exp, floor;

import sparkles.input : Event, match, WheelEvent;
import sparkles.text_layout;

import kit;

/// pretext `masonry/index.ts:5-10`.
enum lineHeight = 22.0, cardPadding = 16.0, gap = 12.0, maxColWidth = 400.0, singleColumnMaxViewportWidth = 520.0;

/// One card, placed.
struct Placed
{
    size_t card;
    double x = 0, y = 0, h = 0;
}

/// The columns and where every card goes.
struct MasonryLayout
{
    double colWidth = 0, contentHeight = 0;
    size_t colCount;
    /// One per card, in card order.
    Placed[] cards;
}

/**
Columns for a window `windowWidth` wide, and `count` cards placed into the
shortest column each, `heightOf(i, textWidth)` giving card `i`'s text height
(pretext `masonry/index.ts:57-104`, `computeLayout`). Reuses `into`'s cards.
*/
void computeLayout(alias heightOf)(double windowWidth, size_t count, ref MasonryLayout into)
{
    size_t colCount;
    double colWidth;
    if (windowWidth <= singleColumnMaxViewportWidth)
    {
        colCount = 1;
        colWidth = min(maxColWidth, windowWidth - gap * 2);
    }
    else
    {
        const minColWidth = 100 + windowWidth * 0.1;
        colCount = max(2, cast(size_t) floor((windowWidth + gap) / (minColWidth + gap)));
        // A share of the window, rounded down to a quarter pixel.
        colWidth = min(maxColWidth, floor((windowWidth - (colCount + 1) * gap) / colCount * 4) / 4);
    }
    const textWidth = colWidth - cardPadding * 2;
    const contentWidth = colCount * colWidth + (colCount - 1) * gap;
    const offsetLeft = (windowWidth - contentWidth) / 2;

    double[64] heightsStore;
    auto colHeights = heightsStore[0 .. min(colCount, heightsStore.length)];
    colHeights[] = gap;
    into.cards.length = count;
    foreach (i; 0 .. count)
    {
        size_t shortest;
        foreach (c; 1 .. colHeights.length)
            if (colHeights[c] < colHeights[shortest])
                shortest = c;
        const totalH = heightOf(i, textWidth) + cardPadding * 2;
        into.cards[i] = Placed(i, offsetLeft + shortest * (colWidth + gap), colHeights[shortest], totalH);
        colHeights[shortest] += totalH + gap;
    }
    double contentHeight = 0;
    foreach (h; colHeights)
        contentHeight = max(contentHeight, h);
    into.colWidth = colWidth;
    into.colCount = colHeights.length;
    into.contentHeight = contentHeight;
}

/// Masonry: 1904 cards laid out every frame, drawn when near the viewport.
final class Masonry : Page
{
    private string[] texts_;
    private Paragraph[] cards_;
    private MasonryLayout layout_;
    private double prepareMillis_ = 0;
    private double scroll_ = 0, target_ = 0;

    string name() => "Masonry";
    string blurb() => "1904 cards in columns, all laid out every frame, drawn only near the viewport.";
    string credit() => "Pretext demo by Cheng Lou";

    private static Style style() => Style(Family.sans, 15);

    private void load(Kit kit)
    {
        // Shower thoughts from pretext's demo (MIT): see NOTICE.md.
        foreach (v; parseJSON(import("shower-thoughts.json")).array)
            texts_ ~= v.str;
        cards_ = new Paragraph[texts_.length];
        const t0 = MonoTime.currTime;
        foreach (i, t; texts_)
            kit.prepare(cards_[i], t, style);
        prepareMillis_ = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
    }

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (cards_ is null)
            load(kit);

        // Every card, every frame (pretext index.ts:144-145).
        const t0 = MonoTime.currTime;
        computeLayout!((i, w) => layout(cards_[i], cast(float) w, lineHeight).height)(f.width, cards_.length,
            layout_);
        const layoutMicros = (MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        f.layoutMicros += layoutMicros;

        // Smoothed wheel scrolling, towards a clamped target.
        const maxScroll = max(0.0, layout_.contentHeight - f.height);
        target_ = max(0.0, min(target_, maxScroll));
        scroll_ += (target_ - scroll_) * (1 - exp(-f.dt * 16));
        if (abs(target_ - scroll_) < 0.25)
            scroll_ = target_;
        else
            f.animating = true;

        kit.fill(f.x, f.y, f.width, f.height, rgb(0xf0f0f0));
        const viewTop = scroll_ - 200, viewBottom = scroll_ + f.height + 200;
        const w = layout_.colWidth;
        size_t drawn;
        foreach (ref c; layout_.cards)
        {
            if (c.y > viewBottom || c.y + c.h < viewTop)
                continue;
            ++drawn;
            const x = f.x + c.x, y = f.y + c.y - scroll_;
            kit.shadow(x, y, w, c.h, 8, 3, 0, rgb(0x000000, 0.08), 0, 1);
            kit.rounded(x, y, w, c.h, 8, rgb(0xffffff));
            kit.paragraph(cards_[c.card], x + cardPadding, y + cardPadding, w - cardPadding * 2, lineHeight, style,
                rgb(0x333333));
        }

        // What it cost, in a chip over the bottom left corner: the shell
        // credits the demo's author in the bottom right one.
        const label = format!"%s cards · prepare %.0f ms · layout %.0f µs · %s drawn"(cards_.length,
            prepareMillis_, layoutMicros, drawn);
        const st = Style(Family.mono, 12);
        const lw = kit.width(label, st) + 20;
        const lx = f.x + 12, ly = f.y + f.height - 28 - 12;
        kit.shadow(lx, ly, lw, 28, 14, 8, 0, rgb(0x000000, 0.12), 0, 2);
        kit.rounded(lx, ly, lw, 28, 14, rgb(0x222222, 0.86));
        kit.text(label, st, lx + 10, kit.baselineIn(ly, 28, st), rgb(0xffffff));
    }

    void event(ref Frame f, in Event e)
    {
        e.match!(
            (in WheelEvent w) { target_ += w.exactY * 40; },
            (in _) {},
        );
    }
}

@("pages.masonry.computeLayout.columns")
@safe pure nothrow unittest
{
    MasonryLayout l;
    // 1400 px: min column 240 → 5 columns of floor(1328 / 5 · 4) / 4 = 265.5 px.
    computeLayout!((i, w) => 22.0)(1400, 7, l);
    assert(l.colCount == 5 && l.colWidth == 265.5);
    const left = (1400 - (5 * 265.5 + 4 * 12)) / 2;
    assert(l.cards[0].x == left && l.cards[0].y == 12 && l.cards[0].h == 54);
    // The sixth card goes under the first (all columns equal: the leftmost wins).
    assert(l.cards[5].x == left && l.cards[5].y == 12 + 54 + 12);
    assert(l.cards[6].x == left + 265.5 + 12);
    assert(l.contentHeight == 12 + 2 * (54 + 12));

    // Narrow: one column, at most 400 px.
    computeLayout!((i, w) => 0.0)(500, 1, l);
    assert(l.colCount == 1 && l.colWidth == 400 && l.cards[0].x == 50);
    computeLayout!((i, w) => 0.0)(300, 1, l);
    assert(l.colWidth == 276);
    // Past 520 px: 600 px fits floor(612 / 172) = 3 columns.
    computeLayout!((i, w) => 0.0)(600, 1, l);
    assert(l.colCount == 3 && l.colWidth == 184);
}

@("pages.masonry.computeLayout.shortestColumn")
@safe pure nothrow unittest
{
    MasonryLayout l;
    // Three columns; card 0 is tall, so card 3 goes under card 1 (the
    // leftmost of the two shortest) and card 4 under card 2.
    computeLayout!((i, w) => i == 0 ? 200.0 : 10.0)(600, 5, l);
    assert(l.cards[3].x == l.cards[1].x && l.cards[3].y == 12 + 42 + 12);
    assert(l.cards[4].x == l.cards[2].x && l.cards[4].y == 12 + 42 + 12);
    assert(l.contentHeight == 12 + 232 + 12);
}
